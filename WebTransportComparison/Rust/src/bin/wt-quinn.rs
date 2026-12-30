//! web-transport-quinn's client.
use bytes::Bytes;
use std::sync::Arc;
use web_transport_quinn as wt;
use wt_rivals::scenarios::{self, Client, Receiving, Sending, Session};

/// An endpoint, and so a socket, for all, or a new one for each session.
struct Quinn { shared: Option<wt::Client>, make: Box<dyn Fn() -> wt::Client + Send + Sync>, url: String }

// (Types of our own: the traits are another crate's.)
#[derive(Clone)]
struct Shared(wt::Session);
struct Writer(wt::SendStream);
struct Reader(wt::RecvStream);

impl Client for Quinn {
    type Session = Shared;
    async fn connect(&self, server: u16, path: &str) -> Result<Shared, String> {
        let client = self.shared.clone().unwrap_or_else(|| (self.make)());
        client.connect(url::Url::parse(&scenarios::at(&self.url, server, path)).unwrap()).await.map(Shared).map_err(|e| format!("{e:?}"))
    }
}
impl Session for Shared {
    type S = Writer;
    type R = Reader;
    async fn open(&self) -> (Writer, Reader) { let (s, r) = self.0.open_bi().await.unwrap(); (Writer(s), Reader(r)) }
    async fn datagram(&self) -> Bytes { self.0.read_datagram().await.unwrap() }
    async fn send(&self, bytes: Bytes) { self.0.send_datagram_wait(bytes).await.unwrap() }
    fn close(&self) { self.0.close(0, b"") }
}
impl Sending for Writer {
    async fn write(&mut self, bytes: &[u8]) { self.0.write_all(bytes).await.unwrap() }
    async fn write_shared(&mut self, bytes: Bytes) { self.0.write_chunk(bytes).await.unwrap() }
    async fn finish(&mut self) { self.0.finish().unwrap() }
}
impl Receiving for Reader {
    async fn next(&mut self) -> Option<usize> { self.0.read_chunk(usize::MAX, true).await.unwrap().map(|c| c.bytes.len()) }
    async fn exactly(&mut self, into: &mut [u8]) { self.0.read_exact(into).await.unwrap() }
}

fn main() {
    scenarios::main("web-transport-quinn", |o| {
        let tls = wt_rivals::tls(wt::crypto::default_provider(), o.hash.clone(), o.resumes());
        let mut config = quinn::ClientConfig::new(Arc::new(wt::crypto::QuicClientConfig::try_from(tls).unwrap()));
        config.transport_config(Arc::new(wt_rivals::transport()));
        let make = move || {
            let endpoint = quinn::Endpoint::new(wt::crypto::endpoint_config().unwrap(), None, wt_rivals::socket("0.0.0.0:0".parse().unwrap()), quinn::default_runtime().unwrap()).unwrap();
            wt::Client::new(endpoint, config.clone())
        };
        Quinn { shared: (!o.own_sockets).then(&make), make: Box::new(make), url: o.url.clone() }
    })
}
