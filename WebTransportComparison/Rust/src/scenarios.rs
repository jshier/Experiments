//! The scenarios, over either library.
use crate::measure::{Measure, trip};
use bytes::Bytes;
use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::{Duration, Instant};

pub trait Sending: Send + 'static {
    fn write(&mut self, bytes: &[u8]) -> impl Future<Output = ()> + Send;
    /// Bytes that are shared rather than copied, if the library can.
    fn write_shared(&mut self, bytes: Bytes) -> impl Future<Output = ()> + Send;
    fn finish(&mut self) -> impl Future<Output = ()> + Send;
}
pub trait Receiving: Send + 'static {
    /// The next bytes there are, `None` at the end.
    fn next(&mut self) -> impl Future<Output = Option<usize>> + Send;
    fn exactly(&mut self, into: &mut [u8]) -> impl Future<Output = ()> + Send;
}
pub trait Session: Clone + Send + Sync + 'static {
    type S: Sending;
    type R: Receiving;
    fn open(&self) -> impl Future<Output = (Self::S, Self::R)> + Send;
    fn datagram(&self) -> impl Future<Output = Bytes> + Send;
    /// Waits for room among those to be sent rather than dropping the oldest.
    fn send(&self, bytes: Bytes) -> impl Future<Output = ()> + Send;
    fn close(&self);
}
pub trait Client: Send + Sync + 'static {
    type Session: Session;
    /// `server`: which of those at the URL's port and after it.
    fn connect(&self, server: u16, path: &str) -> impl Future<Output = Result<Self::Session, String>> + Send;
}

pub struct Options { pub name: String, pub scenario: String, pub count: Option<u64>, pub size: Option<usize>, pub parallel: Option<usize>, pub url: String, pub hash: Option<Vec<u8>>, pub multi: bool, pub own_sockets: bool, pub servers: u16 }

impl Options { pub fn resumes(&self) -> bool { self.scenario == "setup-resumed" } }

/// The URL of the server that many ports further.
pub fn at(url: &str, server: u16, path: &str) -> String {
    let (host, port) = url.rsplit_once(':').unwrap();
    format!("{host}:{}{path}", port.parse::<u16>().unwrap() + server)
}

pub fn options(library: &str) -> Options {
    let mut o = Options { name: String::new(), scenario: String::new(), count: None, size: None, parallel: None, url: String::new(), hash: None, multi: false, own_sockets: false, servers: 1 };
    let mut arguments = std::env::args().skip(1);
    while let Some(a) = arguments.next() {
        let mut value = || arguments.next().unwrap_or_else(|| panic!("{a} what?"));
        match a.as_str() {
            "--url" => o.url = value().trim_end_matches('/').into(),
            "--count" => o.count = Some(value().parse().unwrap()),
            "--size" => o.size = Some(value().parse().unwrap()),
            "--parallel" => o.parallel = Some(value().parse().unwrap()),
            "--certificate-hash" => o.hash = Some(crate::unhex(&value())),
            "--runtime" => o.multi = match value().as_str() { "multi" => true, "current" => false, other => panic!("no runtime {other}: current or multi") },
            "--sockets" => o.own_sockets = match value().as_str() { "own" => true, "shared" => false, other => panic!("no sockets {other}: own or shared") },
            "--servers" => o.servers = value().parse().unwrap(),
            _ if o.scenario.is_empty() && !a.starts_with('-') => o.scenario = a,
            _ => panic!("unknown: {a}"),
        }
    }
    if o.scenario.is_empty() || o.url.is_empty() {
        eprintln!("{library} SCENARIO --url https://127.0.0.1:PORT [--count N] [--size B] [--parallel P] [--certificate-hash HEX] [--runtime current|multi] [--sockets shared|own] [--servers N]");
        std::process::exit(2);
    }
    o.name = format!("{library} ({})", if o.multi { "multi" } else { "current" });
    o
}

/// Makes the client inside the runtime, and runs the scenario as a task of it.
pub fn main<C: Client>(library: &str, make: impl FnOnce(&Options) -> C + Send + 'static) {
    if let Ok(filter) = std::env::var("RUST_LOG") { tracing_subscriber::fmt().with_env_filter(filter).with_writer(std::io::stderr).init() }
    let options = options(library);
    // (macOS gives a shell's programs 256 descriptors.)
    let limit = libc::rlimit { rlim_cur: 10_240, rlim_max: libc::RLIM_INFINITY };
    unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &limit) };
    let runtime = if options.multi { tokio::runtime::Builder::new_multi_thread().enable_all().build() } else { tokio::runtime::Builder::new_current_thread().enable_all().build() }.unwrap();
    runtime.block_on(async move { tokio::spawn(async move { let client = Arc::new(make(&options)); run(&client, options).await }).await.unwrap() });
    // Nobody waits for connections to drain.
    std::process::exit(0);
}

async fn session<C: Client>(client: &C, path: &str) -> C::Session {
    session_at(client, 0, path).await
}

async fn session_at<C: Client>(client: &C, server: u16, path: &str) -> C::Session {
    client.connect(server, path).await.unwrap_or_else(|e| { eprintln!("{path}: {e}"); std::process::exit(1) })
}

/// For `compare`, which says what everybody did.
fn tell() { eprintln!("full handshakes: {}\nsockets: {}", crate::FULL_HANDSHAKES.load(Relaxed), crate::SOCKETS.load(Relaxed)) }

async fn run<C: Client>(shared: &Arc<C>, o: Options) {
    let (name, scenario, client) = (o.name.as_str(), o.scenario.as_str(), &**shared);
    match scenario {
        "echo" => check(&session(client, "/echo").await, name).await,
        "setup" | "setup-resumed" | "setup-servers" => {
            let count = o.count.unwrap_or(200);
            for i in 0..(count / 10).clamp(1, 20) { session_at(client, i as u16 % o.servers, "/echo").await.close() }
            let mut trips = Vec::with_capacity(count as usize);
            let m = Measure::start();
            for i in 0..count {
                let since = Instant::now();
                let s = session_at(client, (i % o.servers as u64) as u16, "/echo").await;
                trips.push(trip(since));
                s.close();
            }
            m.end(name, scenario, count, None, &mut trips, None);
            tell();
        }
        // `parallel` at a time, each closed before that task's next.
        "setup-parallel" => {
            let (count, parallel) = (o.count.unwrap_or(400), o.parallel.unwrap_or(16));
            setups(shared, count / 10, parallel).await;
            let m = Measure::start();
            let mut trips = setups(shared, count, parallel).await;
            m.end(name, scenario, count, None, &mut trips, None);
            tell();
        }
        // All of them open in the end, each with a datagram there and back.
        "open-many" => {
            let (count, parallel) = (o.count.unwrap_or(1_000), o.parallel.unwrap_or(16));
            session(client, "/echo").await.close();
            let started = Arc::new(AtomicU64::new(0));
            let m = Measure::start();
            let tasks: Vec<_> = (0..parallel).map(|_| {
                let (client, started) = (shared.clone(), started.clone());
                tokio::spawn(async move {
                    let mut opened = Vec::new();
                    while started.fetch_add(1, Relaxed) < count {
                        let s = session(&*client, "/echo").await;
                        let (trips, _) = datagram_trips(&s, 1, 1, 32).await;
                        opened.push((s, trips[0]));
                    }
                    opened
                })
            }).collect();
            let mut opened = Vec::new();
            for t in tasks { opened.extend(t.await.unwrap()) }
            m.end(name, scenario, opened.len() as u64, None, &mut opened.iter().map(|o| o.1).collect::<Vec<_>>(), None);
            tell();
        }
        // `count` bytes in all, over a stream each of `parallel` sessions.
        "download-sessions" => {
            let (count, parallel) = (o.count.unwrap_or(256 << 20), o.parallel.unwrap_or(8));
            let mut sessions = Vec::new();
            for _ in 0..parallel { sessions.push(session(client, "/source").await) }
            let share = count / parallel as u64;
            downloads(&sessions, share / 8).await;
            let m = Measure::start();
            downloads(&sessions, share).await;
            m.end(name, scenario, share * parallel as u64, None, &mut [], None);
            tell();
        }
        // Trips on one session while another downloads.
        "trip-beside-load" => {
            let (count, size) = (o.count.unwrap_or(2_000), o.size.unwrap_or(32));
            let (s, busy) = (session(client, "/echo").await, session(client, "/source").await);
            let load = tokio::spawn(async move { loop { transfer(&busy, true, 64 << 20, 1).await } });
            datagram_trips(&s, 0, count / 10, size).await;
            let m = Measure::start();
            let (mut trips, lost) = datagram_trips(&s, count, count, size).await;
            m.end(name, scenario, count, None, &mut trips, Some(lost));
            load.abort();
            tell();
        }
        "datagram-trip" => {
            let (count, size) = (o.count.unwrap_or(10_000), o.size.unwrap_or(32));
            let s = session(client, "/echo").await;
            datagram_trips(&s, 0, count / 10, size).await;
            let m = Measure::start();
            let (mut trips, lost) = datagram_trips(&s, count, count, size).await;
            m.end(name, scenario, count, None, &mut trips, Some(lost));
        }
        "stream-trip" => {
            let (count, size) = (o.count.unwrap_or(10_000), o.size.unwrap_or(32));
            let s = session(client, "/echo").await;
            let payload = Bytes::from(vec![0x61; size]);
            for _ in 0..count / 10 { exchange(&s, &payload).await }
            let mut trips = Vec::with_capacity(count as usize);
            let m = Measure::start();
            for _ in 0..count { let since = Instant::now(); exchange(&s, &payload).await; trips.push(trip(since)) }
            m.end(name, scenario, count, None, &mut trips, None);
        }
        "message-trip" => {
            let (count, size) = (o.count.unwrap_or(10_000), o.size.unwrap_or(32));
            let s = session(client, "/echo").await;
            let (mut send, mut receive) = s.open().await;
            let (payload, mut back) = (vec![0x61; size], vec![0; size]);
            for _ in 0..count / 10 { send.write(&payload).await; receive.exactly(&mut back).await }
            let mut trips = Vec::with_capacity(count as usize);
            let m = Measure::start();
            for _ in 0..count { let since = Instant::now(); send.write(&payload).await; receive.exactly(&mut back).await; trips.push(trip(since)) }
            m.end(name, scenario, count, None, &mut trips, None);
        }
        "streams" => {
            let (count, size, parallel) = (o.count.unwrap_or(20_000), o.size.unwrap_or(1024), o.parallel.unwrap_or(100));
            let s = session(client, "/echo").await;
            streams(&s, count / 10, size, parallel).await;
            let m = Measure::start();
            streams(&s, count, size, parallel).await;
            m.end(name, scenario, count, None, &mut [], None);
        }
        // Operations are bytes: `count` in all, over `parallel` streams.
        "download" | "upload" => {
            let (count, parallel) = (o.count.unwrap_or(256 << 20), o.parallel.unwrap_or(1));
            let down = scenario == "download";
            let s = session(client, if down { "/source" } else { "/sink" }).await;
            transfer(&s, down, count / 8, parallel).await;
            let m = Measure::start();
            transfer(&s, down, count, parallel).await;
            m.end(name, &format!("{scenario}-{parallel}"), count / parallel as u64 * parallel as u64, None, &mut [], None);
        }
        "datagrams-in" => {
            let (count, size) = (o.count.unwrap_or(100_000), o.size.unwrap_or(1000));
            let s = session(client, "/datagram-source").await;
            datagrams_in(&s, count / 10, size).await;
            let m = Measure::start();
            let (delivered, last) = datagrams_in(&s, count, size).await;
            m.end(name, scenario, delivered, Some(last), &mut [], Some(count - delivered));
        }
        "datagrams-out" => {
            let (count, size) = (o.count.unwrap_or(100_000), o.size.unwrap_or(1000));
            let s = session(client, "/datagram-sink").await;
            let (before, _) = datagrams_out(&s, count / 10, size, count / 10).await;
            let m = Measure::start();
            let (after, last) = datagrams_out(&s, count, size, before + count).await;
            m.end(name, scenario, after - before, Some(last), &mut [], Some(count.saturating_sub(after - before)));
        }
        _ => { eprintln!("no scenario {scenario}"); std::process::exit(2) }
    }
}

/// Whether it works at all: a stream and a datagram, back as they were.
async fn check<S: Session>(s: &S, name: &str) {
    let (mut send, mut receive) = s.open().await;
    let mut back = [0; 5];
    send.write(b"hello").await;
    send.finish().await;
    receive.exactly(&mut back).await;
    let ended = receive.next().await.is_none();
    let datagram = tokio::time::timeout(Duration::from_secs(1), async { s.send(Bytes::from_static(b"datagram")).await; s.datagram().await }).await;
    println!("{name}\techo\tstream {}\tdatagram {}", if &back == b"hello" && ended { "ok" } else { "WRONG" }, if datagram.is_ok_and(|d| &d[..] == b"datagram") { "ok" } else { "LOST" });
}

async fn setups<C: Client>(client: &Arc<C>, count: u64, parallel: usize) -> Vec<u32> {
    let started = Arc::new(AtomicU64::new(0));
    let tasks: Vec<_> = (0..parallel).map(|_| {
        let (client, started) = (client.clone(), started.clone());
        tokio::spawn(async move {
            let mut trips = Vec::new();
            while started.fetch_add(1, Relaxed) < count {
                let since = Instant::now();
                let s = session(&*client, "/echo").await;
                trips.push(trip(since));
                s.close();
            }
            trips
        })
    }).collect();
    let mut trips = Vec::new();
    for t in tasks { trips.extend(t.await.unwrap()) }
    trips
}

async fn downloads<S: Session>(sessions: &[S], share: u64) {
    let tasks: Vec<_> = sessions.iter().map(|s| { let s = s.clone(); tokio::spawn(async move { transfer(&s, true, share, 1).await }) }).collect();
    for t in tasks { t.await.unwrap() }
}

async fn exchange<S: Session>(s: &S, payload: &Bytes) {
    let (mut send, mut receive) = s.open().await;
    send.write_shared(payload.clone()).await;
    send.finish().await;
    let mut total = 0;
    while let Some(n) = receive.next().await { total += n }
    assert_eq!(total, payload.len());
}

async fn datagram_trips<S: Session>(s: &S, first: u64, count: u64, size: usize) -> (Vec<u32>, u64) {
    let (mut trips, mut lost) = (Vec::with_capacity(count as usize), 0);
    for i in first..first + count {
        let mut bytes = vec![0x61; size];
        bytes[..8].copy_from_slice(&i.to_be_bytes());
        let bytes = Bytes::from(bytes);
        let since = Instant::now();
        loop {
            s.send(bytes.clone()).await;
            // One that was believed lost may come after all.
            if tokio::time::timeout(Duration::from_millis(100), async { while s.datagram().await[..8] != i.to_be_bytes() {} }).await.is_ok() { break }
            lost += 1;
        }
        trips.push(trip(since));
    }
    (trips, lost)
}

async fn streams<S: Session>(s: &S, count: u64, size: usize, parallel: usize) {
    let (left, payload) = (Arc::new(AtomicU64::new(0)), Bytes::from(vec![0x61; size]));
    let tasks: Vec<_> = (0..parallel).map(|_| {
        let (s, left, payload) = (s.clone(), left.clone(), payload.clone());
        tokio::spawn(async move { while left.fetch_add(1, Relaxed) < count { exchange(&s, &payload).await } })
    }).collect();
    for t in tasks { t.await.unwrap() }
}

async fn transfer<S: Session>(s: &S, down: bool, count: u64, parallel: usize) {
    let (share, chunk) = (count / parallel as u64, Bytes::from(vec![0x61; 64 << 10]));
    let tasks: Vec<_> = (0..parallel).map(|_| {
        let (s, chunk) = (s.clone(), chunk.clone());
        tokio::spawn(async move {
            let (mut send, mut receive) = s.open().await;
            if down {
                send.write(&share.to_be_bytes()).await;
                send.finish().await;
                let mut total = 0;
                while let Some(n) = receive.next().await { total += n as u64 }
                assert_eq!(total, share);
            } else {
                let mut left = share;
                while left > 0 { let n = left.min(chunk.len() as u64); send.write_shared(chunk.slice(..n as usize)).await; left -= n }
                send.finish().await;
                let mut told = [0; 8];
                receive.exactly(&mut told).await;
                assert_eq!(u64::from_be_bytes(told), share);
            }
        })
    }).collect();
    for t in tasks { t.await.unwrap() }
}

/// Those that came, and when the last did: over when the server has ended its stream and none came for 50 ms.
async fn datagrams_in<S: Session>(s: &S, count: u64, size: usize) -> (u64, Instant) {
    let (mut send, mut receive) = s.open().await;
    let mut ask = [0; 16];
    ask[..8].copy_from_slice(&count.to_be_bytes());
    ask[8..].copy_from_slice(&(size as u64).to_be_bytes());
    send.write(&ask).await;
    send.finish().await;
    let end = tokio::spawn(async move { while receive.next().await.is_some() {} });
    let (mut got, mut last) = (0, Instant::now());
    while got < count {
        match tokio::time::timeout(Duration::from_millis(50), async { loop { let d = s.datagram().await; if d.len() == size { break } } }).await {
            Ok(()) => { got += 1; if got % 64 == 0 || got == count { last = Instant::now() } }
            Err(_) if end.is_finished() => break,
            Err(_) => {}
        }
    }
    (got, last)
}

/// The server's count once all are there (`whole`) or it hasn't grown for 100 ms, and when it was first told.
async fn datagrams_out<S: Session>(s: &S, count: u64, size: usize, whole: u64) -> (u64, Instant) {
    let bytes = Bytes::from(vec![0x61; size]);
    for _ in 0..count { s.send(bytes.clone()).await }
    let (mut told, mut at) = (0, Instant::now());
    while told < whole && at.elapsed() < Duration::from_millis(100) {
        let (mut send, mut receive) = s.open().await;
        send.finish().await;
        let mut answer = [0; 8];
        receive.exactly(&mut answer).await;
        let n = u64::from_be_bytes(answer);
        if n != told { (told, at) = (n, Instant::now()) }
        if told < whole { tokio::time::sleep(Duration::from_millis(5)).await }
    }
    (told, at)
}
