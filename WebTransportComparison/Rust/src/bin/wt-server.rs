//! wt-server PORT CERTIFICATE [SERVERS]: every path of README.md on 127.0.0.1:PORT, and on as many ports after it as there are to be SERVERS (1), by web-transport-quinn. CERTIFICATE is written: a line with its SHA-256, then the PEM.
//! RUST_LOG=web_transport_quinn=debug tells each client's SETTINGS.
use bytes::Bytes;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::Duration;
use web_transport_quinn::{RecvStream, Request, SendStream, Session, SessionError, crypto};
use wt_rivals as shared;

type Failure = Box<dyn std::error::Error + Send + Sync>;

fn main() {
    if let Ok(filter) = std::env::var("RUST_LOG") { tracing_subscriber::fmt().with_env_filter(filter).with_writer(std::io::stderr).init() }
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let [port, file, more @ ..] = &arguments[..] else { eprintln!("wt-server PORT CERTIFICATE [SERVERS]"); std::process::exit(2) };
    let (port, servers): (u16, u16) = (port.parse().unwrap(), more.first().map_or(1, |n| n.parse().unwrap()));

    // Chrome's rule for `serverCertificateHashes`: ECDSA P-256, valid for less than 14 days.
    let key = rcgen::KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256).unwrap();
    let mut parameters = rcgen::CertificateParams::new(vec!["localhost".into(), "127.0.0.1".into()]).unwrap();
    parameters.distinguished_name.push(rcgen::DnType::CommonName, "webtransport comparison");
    parameters.not_before = time::OffsetDateTime::now_utc() - time::Duration::hours(1);
    parameters.not_after = time::OffsetDateTime::now_utc() + time::Duration::days(10);
    let certificate = parameters.self_signed(&key).unwrap();

    tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap().block_on(async {
        // The builder makes its own socket with the system's buffers, so quinn's endpoint is made here as it does.
        // One cipher and one key exchange, which every client has: by themselves rustls' clients ask for AES-256-GCM first, the others for AES-128-GCM.
        let mut provider = (*crypto::default_provider()).clone();
        provider.cipher_suites.retain(|suite| suite.suite() == rustls::CipherSuite::TLS13_AES_128_GCM_SHA256);
        provider.kx_groups.retain(|group| group.name() == rustls::NamedGroup::X25519);
        assert!(provider.cipher_suites.len() == 1 && provider.kx_groups.len() == 1);
        let provider = Arc::new(provider);
        let mut tls = rustls::ServerConfig::builder_with_provider(provider.clone()).with_protocol_versions(&[&rustls::version::TLS13]).unwrap()
            .with_no_client_auth().with_single_cert(vec![certificate.der().clone()], rustls::pki_types::PrivateKeyDer::Pkcs8(key.serialize_der().into())).unwrap();
        tls.alpn_protocols = vec![b"h3".to_vec()];
        let mut config = crypto::server_config(Arc::new(crypto::QuicServerConfig::try_from(tls).unwrap())).unwrap();
        config.transport_config(Arc::new(shared::transport()));
        for port in port..port + servers {
            let address = std::net::SocketAddr::from(([127, 0, 0, 1], port));
            let endpoint = quinn::Endpoint::new(crypto::endpoint_config().unwrap(), Some(config.clone()), shared::socket(address), quinn::default_runtime().unwrap()).unwrap();
            let mut server = web_transport_quinn::Server::new(endpoint);
            tokio::spawn(async move {
                while let Some(request) = server.accept().await {
                    tokio::spawn(async move { if let Err(e) = serve(request).await && std::env::var("RUST_LOG").is_ok() { eprintln!("session: {e:?}") } });
                }
            });
        }

        let temporary = format!("{file}.new");
        std::fs::write(&temporary, format!("{}\n{}", shared::hex(&shared::sha256(&provider, certificate.der())), certificate.pem())).unwrap();
        std::fs::rename(&temporary, file).unwrap();
        println!("ready");
        std::future::pending::<()>().await
    });
}

async fn serve(request: Request) -> Result<(), Failure> {
    let path = request.url.path().to_string();
    if !["/echo", "/source", "/sink", "/datagram-source", "/datagram-sink", "/close", "/reset"].contains(&path.as_str()) {
        return Ok(request.reject(http::StatusCode::NOT_FOUND).await?);
    }
    let session = request.ok().await?;
    match path.as_str() {
        "/echo" => {
            let datagrams = session.clone();
            tokio::spawn(async move { while let Ok(d) = datagrams.read_datagram().await { if datagrams.send_datagram(d).is_err() { break } } });
            let singles = session.clone();
            tokio::spawn(async move {
                while let Ok(receive) = singles.accept_uni().await {
                    let session = singles.clone();
                    tokio::spawn(async move { if let Ok(send) = session.open_uni().await { let _ = echo(send, receive).await; } });
                }
            });
            each(&session, |_, send, receive| echo(send, receive)).await?;
        }
        "/source" => each(&session, |_, mut send, mut receive| async move {
            let mut left = number(&mut receive).await?;
            end(&mut receive).await?;
            let chunk = Bytes::from(vec![0x61; 64 << 10]);
            while left > 0 { let n = left.min(chunk.len() as u64); send.write_chunk(chunk.slice(..n as usize)).await?; left -= n }
            Ok(send.finish()?)
        }).await?,
        "/sink" => {
            let singles = session.clone();
            tokio::spawn(async move { while let Ok(mut receive) = singles.accept_uni().await { tokio::spawn(async move { while let Ok(Some(_)) = receive.read_chunk(usize::MAX, true).await {} }); } });
            each(&session, |_, mut send, mut receive| async move {
                let mut total = 0u64;
                while let Some(c) = receive.read_chunk(usize::MAX, true).await? { total += c.bytes.len() as u64 }
                send.write_all(&total.to_be_bytes()).await?;
                Ok(send.finish()?)
            }).await?
        }
        "/datagram-source" => each(&session, |session, mut send, mut receive| async move {
            let (count, size) = (number(&mut receive).await?, number(&mut receive).await?);
            end(&mut receive).await?;
            let bytes = Bytes::from(vec![0x61; size as usize]);
            for _ in 0..count { session.send_datagram_wait(bytes.clone()).await? }
            Ok(send.finish()?)
        }).await?,
        "/datagram-sink" => {
            let (count, datagrams) = (Arc::new(AtomicU64::new(0)), session.clone());
            let counter = count.clone();
            tokio::spawn(async move { while datagrams.read_datagram().await.is_ok() { counter.fetch_add(1, Relaxed); } });
            each(&session, move |_, mut send, mut receive| { let count = count.clone(); async move {
                end(&mut receive).await?;
                send.write_all(&count.load(Relaxed).to_be_bytes()).await?;
                Ok(send.finish()?)
            } }).await?
        }
        "/close" => { session.close(4242, b"goodbye"); session.closed().await; }
        "/reset" => each(&session, |_, mut send, mut receive| async move {
            let mut first = [0; 5];
            receive.read_exact(&mut first).await?;
            send.write_all(&first).await?;
            // Without RESET_STREAM_AT a reset takes back what hasn't been read: time for the client to.
            tokio::time::sleep(Duration::from_millis(50)).await;
            send.reset(7)?;
            Ok(receive.stop(9)?)
        }).await?,
        _ => unreachable!(),
    }
    Ok(())
}

/// A task for each two-way stream, until the session ends.
async fn each<F: Future<Output = Result<(), Failure>> + Send + 'static>(session: &Session, serve: impl Fn(Session, SendStream, RecvStream) -> F) -> Result<(), SessionError> {
    loop {
        let (send, receive) = session.accept_bi().await?;
        tokio::spawn(serve(session.clone(), send, receive));
    }
}

async fn echo(mut send: SendStream, mut receive: RecvStream) -> Result<(), Failure> {
    while let Some(c) = receive.read_chunk(usize::MAX, true).await? { send.write_chunk(c.bytes).await? }
    Ok(send.finish()?)
}

async fn number(receive: &mut RecvStream) -> Result<u64, Failure> {
    let mut bytes = [0; 8];
    receive.read_exact(&mut bytes).await?;
    Ok(u64::from_be_bytes(bytes))
}

/// Reads to the end: letting go of a stream before it tells the client to stop sending, which Chrome takes for a failure.
async fn end(receive: &mut RecvStream) -> Result<(), Failure> {
    while receive.read_chunk(usize::MAX, true).await?.is_some() {}
    Ok(())
}
