//! wt-paths --url https://127.0.0.1:PORT: whether a server's other paths do what README.md says, by web-transport-quinn's client. Exits with 1 if one doesn't.
use web_transport_quinn::{ClientBuilder, Client, SessionError, WebTransportError};

fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let [flag, url] = &arguments[..] else { eprintln!("wt-paths --url https://127.0.0.1:PORT"); std::process::exit(2) };
    assert_eq!(flag, "--url");
    let good = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(run(url.trim_end_matches('/')));
    std::process::exit(if good { 0 } else { 1 });
}

async fn run(url: &str) -> bool {
    let client: Client = ClientBuilder::new().dangerous().with_no_certificate_verification().unwrap();
    let at = |path: &str| url::Url::parse(&format!("{url}{path}")).unwrap();
    let mut good = true;
    let mut tell = |path: &str, ok: bool, what: String| { good &= ok; println!("{path}\t{}\t{what}", if ok { "ok" } else { "WRONG" }) };

    let refused = client.connect(at("/refuse")).await.err().map(|e| format!("{e:?}")).unwrap_or("a session".into());
    tell("/refuse", refused.contains("404"), refused);

    let session = client.connect(at("/close")).await.unwrap();
    let closed = session.closed().await;
    tell("/close", matches!(&closed, SessionError::WebTransportError(WebTransportError::Closed(4242, m)) if m == "goodbye"), format!("{closed:?}"));

    let session = client.connect(at("/echo")).await.unwrap();
    let mut send = session.open_uni().await.unwrap();
    send.write_all(b"one way").await.unwrap();
    send.finish().unwrap();
    let back = session.accept_uni().await.unwrap().read_to_end(100).await.unwrap();
    tell("/echo, one way", back == b"one way", String::from_utf8_lossy(&back).into());

    let session = client.connect(at("/reset")).await.unwrap();
    let (mut send, mut receive) = session.open_bi().await.unwrap();
    send.write_all(b"hello, and more").await.unwrap();
    let mut first = [0; 5];
    receive.read_exact(&mut first).await.unwrap();
    let (reset, stopped) = (receive.received_reset().await, send.stopped().await);
    tell("/reset", &first == b"hello" && matches!(reset, Ok(Some(7))) && matches!(stopped, Ok(Some(9))), format!("{:?}, reset {reset:?}, stopped {stopped:?}", String::from_utf8_lossy(&first)));

    let session = client.connect(at("/sink")).await.unwrap();
    let (mut send, mut receive) = session.open_bi().await.unwrap();
    send.write_all(&[0x61; 12_345]).await.unwrap();
    send.finish().unwrap();
    let mut count = [0; 8];
    receive.read_exact(&mut count).await.unwrap();
    tell("/sink", u64::from_be_bytes(count) == 12_345, u64::from_be_bytes(count).to_string());
    good
}
