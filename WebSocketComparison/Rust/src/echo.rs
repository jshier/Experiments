use crate::{Io, LIMIT};
use fastwebsockets::{FragmentCollector, OpCode, Role, WebSocket};
use futures_util::StreamExt;
use rustls::pki_types::pem::PemObject;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

pub async fn run(library: String, port: u16, tls: Option<(String, String)>) {
    let listener = TcpListener::bind(("127.0.0.1", port)).await.unwrap();
    let acceptor = tls.map(|(cert, key)| {
        let certs = rustls::pki_types::CertificateDer::pem_file_iter(cert).unwrap().map(|c| c.unwrap()).collect();
        let key = rustls::pki_types::PrivateKeyDer::from_pem_file(key).unwrap();
        tokio_rustls::TlsAcceptor::from(Arc::new(rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider())).with_safe_default_protocol_versions().unwrap().with_no_client_auth().with_single_cert(certs, key).unwrap()))
    });
    println!("ready");
    loop {
        let (stream, _) = listener.accept().await.unwrap();
        stream.set_nodelay(true).unwrap();
        let (library, acceptor) = (library.clone(), acceptor.clone());
        tokio::spawn(async move {
            match acceptor {
                Some(acceptor) => { if let Ok(stream) = acceptor.accept(stream).await { serve(&library, stream).await } }
                None => serve(&library, stream).await,
            }
        });
    }
}

/// The handshake of the libraries that leave it to others (fastwebsockets to hyper).
async fn accept<S: Io>(stream: &mut S) {
    let (mut head, mut byte) = (Vec::new(), [0u8; 1024]);
    while !head.ends_with(b"\r\n\r\n") {
        let count = stream.read(&mut byte).await.unwrap();
        if count == 0 { return }
        head.extend(&byte[..count]);
    }
    let text = String::from_utf8(head).unwrap();
    let key = text.lines().find_map(|l| l.split_once(':').filter(|(n, _)| n.eq_ignore_ascii_case("sec-websocket-key")).map(|(_, v)| v.trim())).unwrap();
    let accept = sockudo_ws::handshake::generate_accept_key(key);
    let answer = format!("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n");
    stream.write_all(answer.as_bytes()).await.unwrap();
    stream.flush().await.unwrap();
}

async fn serve<S: Io>(library: &str, mut stream: S) {
    match library {
        "fastwebsockets" => {
            accept(&mut stream).await;
            let mut ws = WebSocket::after_handshake(stream, Role::Server);
            ws.set_writev(true);
            ws.set_max_message_size(LIMIT);
            let mut ws = FragmentCollector::new(ws);
            while let Ok(frame) = ws.read_frame().await {
                match frame.opcode {
                    OpCode::Close => break,
                    OpCode::Text | OpCode::Binary => { if ws.write_frame(frame).await.is_err() { break } }
                    _ => {}
                }
            }
        }
        "sockudo-ws" => {
            accept(&mut stream).await;
            let config = sockudo_ws::Config::builder().validate_text_utf8(true).max_message_size(LIMIT).max_frame_size(LIMIT).build();
            let (write, read) = StreamExt::split(sockudo_ws::WebSocketStream::server(stream, config));
            let _ = read.filter(|m| std::future::ready(!matches!(m, Ok(sockudo_ws::Message::Ping(_) | sockudo_ws::Message::Pong(_))))).forward(write).await;
        }
        "tokio-tungstenite" => {
            let mut config = tungstenite::protocol::WebSocketConfig::default();
            config.max_message_size = Some(LIMIT);
            config.max_frame_size = Some(LIMIT);
            let Ok(ws) = tokio_tungstenite::accept_async_with_config(stream, Some(config)).await else { return };
            let (write, read) = ws.split();
            let _ = read.filter(|m| std::future::ready(!matches!(m, Ok(m) if m.is_ping() || m.is_pong()))).forward(write).await;
        }
        "tokio-websockets" => {
            let limits = tokio_websockets::Limits::default().max_payload_len(Some(LIMIT));
            let Ok((_, ws)) = tokio_websockets::ServerBuilder::new().limits(limits).accept(stream).await else { return };
            let (write, read) = ws.split();
            let _ = read.filter(|m| std::future::ready(!matches!(m, Ok(m) if m.is_ping() || m.is_pong()))).forward(write).await;
        }
        _ => panic!("no {library}"),
    }
}
