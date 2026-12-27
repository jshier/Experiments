use crate::{Io, LIMIT};
use bytes::Bytes;
use fastwebsockets::{Frame, OpCode, Payload, Role, WebSocket};
use futures_util::{FutureExt, Sink, SinkExt, Stream, StreamExt};
use rustls::pki_types::pem::PemObject;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

/// Has `in_flight` messages of `size` bytes echoed over each of `count` connections until it's killed.
pub async fn run(library: String, port: u16, size: usize, in_flight: usize, count: usize, ca: Option<String>) {
    let connector = ca.map(|ca| {
        let mut roots = rustls::RootCertStore::empty();
        for cert in rustls::pki_types::CertificateDer::pem_file_iter(ca).unwrap() { roots.add(cert.unwrap()).unwrap() }
        tokio_rustls::TlsConnector::from(Arc::new(rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::aws_lc_rs::default_provider())).with_safe_default_protocol_versions().unwrap().with_root_certificates(roots).with_no_client_auth()))
    });
    let mut tasks = Vec::new();
    for _ in 0..count {
        let stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        stream.set_nodelay(true).unwrap();
        let library = library.clone();
        match &connector {
            Some(connector) => {
                let stream = connector.connect("localhost".try_into().unwrap(), stream).await.unwrap();
                tasks.push(tokio::task::spawn_local(async move { drive(&library, stream, size, in_flight).await }));
            }
            None => tasks.push(tokio::task::spawn_local(async move { drive(&library, stream, size, in_flight).await })),
        }
    }
    for task in tasks { task.await.unwrap() }
}

async fn drive<S: Io>(library: &str, mut stream: S, size: usize, in_flight: usize) {
    let payload = Bytes::from(vec![0x61u8; size]);
    match library {
        "tokio-tungstenite" => {
            let mut config = tungstenite::protocol::WebSocketConfig::default();
            config.max_message_size = Some(LIMIT);
            config.max_frame_size = Some(LIMIT);
            let (ws, _) = tokio_tungstenite::client_async_with_config("ws://localhost/", stream, Some(config)).await.unwrap();
            exchange(ws, || tungstenite::Message::Binary(payload.clone()), |m| m.len(), size, in_flight).await
        }
        "tokio-websockets" => {
            let limits = tokio_websockets::Limits::default().max_payload_len(Some(LIMIT));
            let (ws, _) = tokio_websockets::ClientBuilder::new().uri("ws://localhost/").unwrap().limits(limits).connect_on(stream).await.unwrap();
            exchange(ws, || tokio_websockets::Message::binary(payload.clone()), |m| m.as_payload().len(), size, in_flight).await
        }
        "fastwebsockets" => {
            stream.write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n").await.unwrap();
            let (mut head, mut byte) = (Vec::new(), [0u8; 1]);
            while !head.ends_with(b"\r\n\r\n") { stream.read_exact(&mut byte).await.unwrap(); head.push(byte[0]) }
            let mut ws = WebSocket::after_handshake(stream, Role::Client);
            ws.set_writev(true);
            ws.set_max_message_size(LIMIT);
            for _ in 0..in_flight { ws.write_frame(Frame::binary(Payload::Borrowed(&payload))).await.unwrap() }
            loop {
                let frame = ws.read_frame().await.unwrap();
                if frame.opcode != OpCode::Binary { continue }
                assert_eq!(frame.payload.len(), size);
                ws.write_frame(Frame::binary(Payload::Borrowed(&payload))).await.unwrap();
            }
        }
        _ => panic!("no {library}"),
    }
}

/// One sent for each received: all that are there first, then flushed.
async fn exchange<W, M, E: std::fmt::Debug>(mut ws: W, make: impl Fn() -> M, length: impl Fn(&M) -> usize, size: usize, in_flight: usize)
where W: Stream<Item = Result<M, E>> + Sink<M, Error = E> + Unpin {
    for _ in 0..in_flight { ws.feed(make()).await.unwrap() }
    loop {
        let message = match ws.next().now_or_never() {
            Some(message) => message,
            None => { ws.flush().await.unwrap(); ws.next().await }
        }.unwrap().unwrap();
        if length(&message) != size { continue }
        ws.feed(make()).await.unwrap();
    }
}
