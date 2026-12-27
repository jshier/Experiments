//! Echoes the messages of WebSockets over HTTP/3 (RFC 9220), with hyperium's `h3` and tungstenite:
//!
//!     ws-http3 PORT
//!
//! At `/refuse` the answer is a 403; at `/reset` the stream is reset after the first message; anywhere else it's an echo. The certificate is made at the start.
use bytes::{Buf, Bytes};
use futures_util::{SinkExt, StreamExt};
use http::{Method, Response, StatusCode};
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_tungstenite::{WebSocketStream, tungstenite::protocol::Role};

type Stream = h3::server::RequestStream<h3_quinn::BidiStream<Bytes>, Bytes>;

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let port: u16 = std::env::args().nth(1).and_then(|text| text.parse().ok()).expect("ws-http3 PORT");
    let made = rcgen::generate_simple_self_signed(vec!["localhost".into(), "127.0.0.1".into()]).unwrap();
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let key = rustls::pki_types::PrivateKeyDer::Pkcs8(made.signing_key.serialize_der().into());
    let mut tls = rustls::ServerConfig::builder_with_provider(provider).with_protocol_versions(&[&rustls::version::TLS13]).unwrap()
        .with_no_client_auth().with_single_cert(vec![made.cert.der().clone()], key).unwrap();
    tls.alpn_protocols = vec![b"h3".to_vec()];
    let crypto = quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap();
    let endpoint = quinn::Endpoint::server(quinn::ServerConfig::with_crypto(Arc::new(crypto)), ([127, 0, 0, 1], port).into()).unwrap();
    println!("ready {}", endpoint.local_addr().unwrap().port());
    while let Some(incoming) = endpoint.accept().await {
        tokio::spawn(async move {
            let Ok(connection) = incoming.await else { return };
            let mut builder = h3::server::builder();
            builder.enable_extended_connect(true);
            let Ok(mut connection) = builder.build::<_, Bytes>(h3_quinn::Connection::new(connection)).await else { return };
            while let Ok(Some(resolver)) = connection.accept().await {
                tokio::spawn(async move {
                    let Ok((request, stream)) = resolver.resolve_request().await else { return };
                    serve(request, stream).await;
                });
            }
        });
    }
}

async fn serve(request: http::Request<()>, mut stream: Stream) {
    let is_websocket = request.method() == Method::CONNECT && request.extensions().get::<h3::ext::Protocol>() == Some(&h3::ext::Protocol::WEBSOCKET);
    let status = if !is_websocket { StatusCode::BAD_REQUEST } else if request.uri().path() == "/refuse" { StatusCode::FORBIDDEN } else { StatusCode::OK };
    if stream.send_response(Response::builder().status(status).body(()).unwrap()).await.is_err() { return }
    if status != StatusCode::OK { let _ = stream.finish().await; return }
    let resets = request.uri().path() == "/reset";
    // The stream's DATA both ways, as what tungstenite takes: bytes to read and write.
    let (ours, theirs) = tokio::io::duplex(256 << 10);
    let (mut from_socket, mut to_socket) = tokio::io::split(ours);
    let (mut sending, mut receiving) = stream.split();
    tokio::spawn(async move {
        while let Ok(Some(mut data)) = receiving.recv_data().await {
            while data.has_remaining() {
                let count = { let chunk = data.chunk(); if to_socket.write_all(chunk).await.is_err() { return } chunk.len() };
                data.advance(count);
            }
        }
    });
    tokio::spawn(async move {
        let mut buffer = vec![0; 64 << 10];
        loop {
            match from_socket.read(&mut buffer).await {
                Ok(0) | Err(_) => break,
                Ok(count) => if sending.send_data(Bytes::copy_from_slice(&buffer[..count])).await.is_err() { return },
            }
            if resets { sending.stop_stream(h3::error::Code::H3_INTERNAL_ERROR); return }
        }
        let _ = sending.finish().await;
    });
    let mut socket = WebSocketStream::from_raw_socket(theirs, Role::Server, None).await;
    while let Some(Ok(message)) = socket.next().await {
        if (message.is_text() || message.is_binary()) && socket.send(message).await.is_err() { break }
    }
}
