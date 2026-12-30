//! wtransport's client.
use bytes::{BufMut, Bytes, BytesMut};
use std::sync::Arc;
use wt_rivals::scenarios::{self, Client, Receiving, Sending, Session};
use wtransport::{ClientConfig, Connection, Endpoint, RecvStream, SendStream, VarInt, endpoint::endpoint_side};

/// An endpoint, and so a socket, for all, or a new one for each session.
struct Wtransport { shared: Option<Endpoint<endpoint_side::Client>>, make: Box<dyn Fn() -> Endpoint<endpoint_side::Client> + Send + Sync>, url: String }

/// The session's prefix of a datagram, and the connection.
#[derive(Clone)]
struct Shared(Arc<Connection>, Bytes);

/// (Types of our own: the traits are another crate's.)
struct Writer(SendStream);
struct Reader(RecvStream);

impl Client for Wtransport {
    type Session = Shared;
    async fn connect(&self, server: u16, path: &str) -> Result<Shared, String> {
        let own = if self.shared.is_none() { Some((self.make)()) } else { None };
        let c = self.shared.as_ref().or(own.as_ref()).unwrap().connect(scenarios::at(&self.url, server, path)).await.map_err(|e| format!("{e:?}"))?;
        // A quarter of the session's stream number; it's the connection's first stream, so a byte.
        let quarter = c.session_id().into_u64() / 4;
        assert!(quarter < 64);
        Ok(Shared(Arc::new(c), Bytes::from(vec![quarter as u8])))
    }
}
impl Session for Shared {
    type S = Writer;
    type R = Reader;
    async fn open(&self) -> (Writer, Reader) {
        let (s, r) = self.0.open_bi().await.unwrap().await.unwrap();
        (Writer(s), Reader(r))
    }
    async fn datagram(&self) -> Bytes { self.0.receive_datagram().await.unwrap().payload() }
    /// Its `send_datagram` drops the oldest when 1 MB waits, and nothing of its own says when: quinn's waiting one, with the prefix it would write.
    async fn send(&self, bytes: Bytes) {
        let mut framed = BytesMut::with_capacity(1 + bytes.len());
        framed.put_slice(&self.1);
        framed.put_slice(&bytes);
        self.0.quic_connection().send_datagram_wait(framed.freeze()).await.unwrap()
    }
    fn close(&self) { self.0.close(VarInt::from_u32(0), b"") }
}
impl Sending for Writer {
    async fn write(&mut self, bytes: &[u8]) { self.0.write_all(bytes).await.unwrap() }
    async fn write_shared(&mut self, bytes: Bytes) { self.0.quic_stream_mut().write_chunk(bytes).await.unwrap() }
    async fn finish(&mut self) { self.0.quic_stream_mut().finish().unwrap() }
}
impl Receiving for Reader {
    async fn next(&mut self) -> Option<usize> { self.0.quic_stream_mut().read_chunk(usize::MAX, true).await.unwrap().map(|c| c.bytes.len()) }
    async fn exactly(&mut self, into: &mut [u8]) { self.0.read_exact(into).await.unwrap() }
}

fn main() {
    // ring is its default provider (rustls calls it deprecated: no post-quantum key exchange).
    #[allow(deprecated)]
    scenarios::main("wtransport", |o| {
        let tls = wt_rivals::tls(Arc::new(rustls::crypto::ring::default_provider()), o.hash.clone(), o.resumes());
        let make = move || Endpoint::client(ClientConfig::builder().with_bind_socket(wt_rivals::socket("0.0.0.0:0".parse().unwrap())).with_custom_tls_and_transport(tls.clone(), wt_rivals::transport()).build()).unwrap();
        Wtransport { shared: (!o.own_sockets).then(&make), make: Box::new(make), url: o.url.clone() }
    })
}
