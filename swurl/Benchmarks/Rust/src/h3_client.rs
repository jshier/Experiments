//! h3 over quinn: one connection, a task for each request at a time.

use crate::{Client, Exchange};
use bytes::{Buf, Bytes};
use h3_quinn::OpenStreams;
use http::Request;
use std::net::ToSocketAddrs;
use std::sync::Arc;
use tokio::runtime::Runtime;

type Failure = Box<dyn std::error::Error + Send + Sync>;
type Sender = h3::client::SendRequest<OpenStreams, Bytes>;

pub struct H3Client {
    runtime: Runtime,
    exchange: Arc<Exchange>,
    endpoint: quinn::Endpoint,
    request: Request<()>,
    sender: Option<Sender>,
    is_asked: bool,
}

impl H3Client {
    pub fn new(exchange: Exchange, has_threads: bool) -> Self {
        let runtime = exchange.runtime(has_threads);
        let guard = runtime.enter();
        // A receive buffer and windows as large as swurl's: with quinn's defaults most of a large body's packets are lost or waited for.
        let socket = socket2::Socket::new(socket2::Domain::IPV4, socket2::Type::DGRAM, None).unwrap();
        socket.set_recv_buffer_size(4 << 20).unwrap();
        socket.bind(&"127.0.0.1:0".parse::<std::net::SocketAddr>().unwrap().into()).unwrap();
        // Datagrams as large as the loopback interface takes, which swurl offers too.
        let mut endpoint_config = quinn::EndpointConfig::default();
        endpoint_config.max_udp_payload_size(9_216).unwrap();
        let mut endpoint = quinn::Endpoint::new(endpoint_config, None, socket.into(), Arc::new(quinn::TokioRuntime)).unwrap();
        let tls = quinn::crypto::rustls::QuicClientConfig::try_from(exchange.tls(&[b"h3"])).unwrap();
        let mut config = quinn::ClientConfig::new(Arc::new(tls));
        let mut transport = quinn::TransportConfig::default();
        transport.stream_receive_window((32u32 << 20).into()).receive_window((64u32 << 20).into()).send_window(16 << 20);
        // (It sends no more than 1,452 bytes. With `MtuDiscoveryConfig::upper_bound` at 9,216 its transfers from nginx stall until they time out, 2026-12-30.)
        config.transport_config(Arc::new(transport));
        endpoint.set_default_client_config(config);
        drop(guard);
        let request = Request::builder().method(if exchange.body.is_some() { "POST" } else { "GET" }).uri(exchange.uri())
            .header("user-agent", "bench").header("accept", "*/*").body(()).unwrap();
        H3Client { runtime, exchange: Arc::new(exchange), endpoint, request, sender: None, is_asked: false }
    }
}

async fn connect(endpoint: &quinn::Endpoint, exchange: &Exchange) -> Result<Sender, Failure> {
    let uri = exchange.uri();
    let address = (uri.host().unwrap(), uri.port_u16().unwrap()).to_socket_addrs()?.find(|address| address.is_ipv4()).ok_or("no address")?;
    let connection = endpoint.connect(address, uri.host().unwrap())?.await?;
    let (mut driver, sender) = h3::client::new(h3_quinn::Connection::new(connection)).await?;
    tokio::spawn(async move { std::future::poll_fn(|context| driver.poll_close(context)).await });
    Ok(sender)
}

async fn run_share(mut sender: Sender, exchange: Arc<Exchange>, request: Request<()>, count: usize) -> Result<(usize, bool), Failure> {
    let (mut total, mut is_asked) = (0, true);
    for _ in 0..count {
        let mut stream = sender.send_request(request.clone()).await?;
        if exchange.body.is_some() { stream.send_data(exchange.body()).await?; }
        stream.finish().await?;
        let response = stream.recv_response().await?;
        is_asked &= response.status() == 200;
        while let Some(data) = stream.recv_data().await? { total += data.remaining(); }
    }
    Ok((total, is_asked))
}

impl Client for H3Client {
    fn run(&mut self, count: usize) -> i64 {
        let (exchange, endpoint, request, sender) = (&self.exchange, &self.endpoint, &self.request, &mut self.sender);
        let share = exchange.share(count);
        let result: Result<(usize, bool), Failure> = self.runtime.block_on(async {
            if exchange.is_fresh {
                let (mut total, mut is_asked) = (0, true);
                for _ in 0..count {
                    let (bytes, asked) = run_share(connect(endpoint, exchange).await?, exchange.clone(), request.clone(), 1).await?;
                    total += bytes;
                    is_asked &= asked;
                }
                return Ok((total, is_asked));
            }
            if sender.is_none() { *sender = Some(connect(endpoint, exchange).await?); }
            let sender = sender.as_ref().unwrap();
            if exchange.width == 1 { return run_share(sender.clone(), exchange.clone(), request.clone(), share).await; }
            let tasks: Vec<_> = (0..exchange.width).map(|_| tokio::spawn(run_share(sender.clone(), exchange.clone(), request.clone(), share))).collect();
            let (mut total, mut is_asked) = (0, true);
            for task in tasks {
                let (bytes, asked) = task.await??;
                total += bytes;
                is_asked &= asked;
            }
            Ok((total, is_asked))
        });
        match result {
            Ok((total, is_asked)) => { self.is_asked = is_asked; total as i64 }
            Err(error) => { eprintln!("h3: {error}"); -1 }
        }
    }

    fn is_asked(&self) -> bool { self.is_asked }
}
