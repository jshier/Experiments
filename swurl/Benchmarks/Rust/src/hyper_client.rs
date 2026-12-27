//! hyper's connections, without a pool: the least that can be used of it. One for each request at a time in HTTP/1.1, one in all in HTTP/2.

use crate::{Client, Exchange};
use bytes::Bytes;
use http::{Request, Version};
use http_body_util::{BodyExt, Full};
use hyper::client::conn::{http1, http2};
use hyper_util::rt::{TokioExecutor, TokioIo};
use std::sync::Arc;
use tokio::net::TcpStream;
use tokio::runtime::Runtime;
use tokio_rustls::TlsConnector;

type Failure = Box<dyn std::error::Error + Send + Sync>;

enum Sender {
    One(http1::SendRequest<Full<Bytes>>),
    Many(http2::SendRequest<Full<Bytes>>),
}

struct Shared {
    exchange: Exchange,
    tls: Option<TlsConnector>,
    host: String,
    port: u16,
    request: Request<()>,
}

pub struct HyperClient {
    runtime: Runtime,
    shared: Arc<Shared>,
    senders: Vec<Option<Sender>>,
    is_asked: bool,
}

impl HyperClient {
    pub fn new(exchange: Exchange, has_threads: bool) -> Self {
        let uri = exchange.uri();
        let (host, port) = (uri.host().unwrap().to_owned(), uri.port_u16().unwrap());
        let tls = (uri.scheme_str() == Some("https"))
            .then(|| TlsConnector::from(Arc::new(exchange.tls(if exchange.version == 2 { &[b"h2"] } else { &[b"http/1.1"] }))));
        let builder = Request::builder().method(if exchange.body.is_some() { "POST" } else { "GET" }).header("user-agent", "bench").header("accept", "*/*");
        // HTTP/1.1 takes the target as it's given; HTTP/2 the whole URL.
        let request = if exchange.version == 2 { builder.uri(uri) } else {
            builder.uri(uri.path_and_query().unwrap().as_str()).header("host", uri.authority().unwrap().as_str())
        }.body(()).unwrap();
        let senders = (0..if exchange.version == 2 { 1 } else { exchange.width }).map(|_| None).collect();
        HyperClient { runtime: exchange.runtime(has_threads), shared: Arc::new(Shared { exchange, tls, host, port, request }), senders, is_asked: false }
    }
}

impl Shared {
    async fn connect(&self) -> Result<Sender, Failure> {
        let stream = TcpStream::connect((self.host.as_str(), self.port)).await?;
        stream.set_nodelay(true)?;
        match &self.tls {
            None => self.begin(TokioIo::new(stream)).await,
            Some(tls) => self.begin(TokioIo::new(tls.connect(self.host.clone().try_into()?, stream).await?)).await,
        }
    }

    async fn begin<T: hyper::rt::Read + hyper::rt::Write + Unpin + Send + 'static>(&self, stream: T) -> Result<Sender, Failure> {
        if self.exchange.version == 2 {
            let (sender, connection) = http2::handshake(TokioExecutor::new(), stream).await?;
            tokio::spawn(connection);
            Ok(Sender::Many(sender))
        } else {
            let (sender, connection) = http1::handshake(stream).await?;
            tokio::spawn(connection);
            Ok(Sender::One(sender))
        }
    }

    fn request(&self) -> Request<Full<Bytes>> { self.request.clone().map(|_| Full::new(self.exchange.body())) }

    /// One request: its body's size, and whether it was a 200 by the version.
    async fn run(&self, sender: &mut Option<Sender>) -> Result<(usize, bool), Failure> {
        if self.exchange.is_fresh { *sender = None; }
        if sender.is_none() { *sender = Some(self.connect().await?); }
        let response = match sender.as_mut().unwrap() {
            Sender::One(sender) => { sender.ready().await?; sender.send_request(self.request()).await? }
            Sender::Many(sender) => { sender.ready().await?; sender.send_request(self.request()).await? }
        };
        let is_asked = response.status() == 200 && response.version() == if self.exchange.version == 2 { Version::HTTP_2 } else { Version::HTTP_11 };
        let (mut body, mut count) = (response.into_body(), 0);
        while let Some(frame) = body.frame().await { if let Some(data) = frame?.data_ref() { count += data.len(); } }
        Ok((count, is_asked))
    }

    async fn run_share(self: Arc<Self>, mut sender: Option<Sender>, count: usize) -> Result<(usize, bool, Option<Sender>), Failure> {
        let (mut total, mut is_asked) = (0, true);
        for _ in 0..count {
            let (bytes, asked) = self.run(&mut sender).await?;
            total += bytes;
            is_asked &= asked;
        }
        Ok((total, is_asked, sender))
    }
}

impl Client for HyperClient {
    fn run(&mut self, count: usize) -> i64 {
        let (shared, senders) = (&self.shared, &mut self.senders);
        let share = shared.exchange.share(count);
        let result: Result<(usize, bool), Failure> = self.runtime.block_on(async {
            if shared.exchange.width == 1 {
                let (total, is_asked, sender) = shared.clone().run_share(senders[0].take(), share).await?;
                senders[0] = sender;
                return Ok((total, is_asked));
            }
            if shared.exchange.version == 2 && senders[0].is_none() { senders[0] = Some(shared.connect().await?); }
            let tasks: Vec<_> = (0..shared.exchange.width).map(|index| {
                let sender = match senders.get_mut(index) {
                    _ if shared.exchange.version == 2 => match &senders[0] { Some(Sender::Many(sender)) => Some(Sender::Many(sender.clone())), _ => None },
                    Some(sender) => sender.take(),
                    None => None,
                };
                tokio::spawn(shared.clone().run_share(sender, share))
            }).collect();
            let (mut total, mut is_asked) = (0, true);
            for (index, task) in tasks.into_iter().enumerate() {
                let (bytes, asked, sender) = task.await??;
                total += bytes;
                is_asked &= asked;
                if shared.exchange.version == 1 { senders[index] = sender; }
            }
            Ok((total, is_asked))
        });
        match result {
            Ok((total, is_asked)) => { self.is_asked = is_asked; total as i64 }
            Err(error) => { eprintln!("hyper: {error}"); -1 }
        }
    }

    fn is_asked(&self) -> bool { self.is_asked }
}
