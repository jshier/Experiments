//! Receiving and sending in memory, beside `ws-ours memory`: the same bytes, a line for each `library, job, role, kind, size, ns, instructions` a message.
use crate::LIMIT;
use bytes::{Bytes, BytesMut};
use fastwebsockets::{Frame, OpCode, Payload, Role as FRole, WebSocket};
use futures_util::{FutureExt, SinkExt, StreamExt};
use sockudo_ws::protocol::Protocol;
use std::hint::black_box;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::Instant;

fn instructions() -> u64 {
    unsafe {
        let mut info: libc::rusage_info_v4 = std::mem::zeroed();
        libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V4, &mut info as *mut _ as *mut _);
        info.ri_instructions
    }
}

const KEY: [u8; 4] = [0x37, 0xFA, 0x21, 0x3D];

fn payload(size: usize, kind: &str) -> Vec<u8> {
    if kind == "text" { return (0..size).map(|i| b"the quick brown fox jumps over it; "[i % 35]).collect() }
    let mut x: u64 = 0x9E3779B97F4A7C15;
    (0..size).map(|_| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x as u8 }).collect()
}

fn stream(p: &[u8], kind: &str, masked: bool, count: usize) -> Vec<u8> {
    let mut out = Vec::new();
    for _ in 0..count {
        out.push(if kind == "binary" { 0x82 } else { 0x81 });
        let m = if masked { 0x80 } else { 0 };
        if p.len() < 126 { out.push(m | p.len() as u8) }
        else if p.len() < 65536 { out.push(m | 126); out.extend((p.len() as u16).to_be_bytes()) }
        else { out.push(m | 127); out.extend((p.len() as u64).to_be_bytes()) }
        if masked { out.extend(KEY); out.extend(p.iter().enumerate().map(|(i, b)| b ^ KEY[i & 3])) } else { out.extend(p) }
    }
    out
}

/// A connection whose reads are copies from memory, and whose writes are counted and dropped.
struct Memory { input: Vec<u8>, start: usize }
impl Memory { fn empty() -> Self { Memory { input: Vec::new(), start: 0 } } }
impl std::io::Read for Memory {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        let count = buffer.len().min(self.input.len() - self.start);
        buffer[..count].copy_from_slice(&self.input[self.start..self.start + count]);
        self.start += count;
        Ok(count)
    }
}
impl std::io::Write for Memory {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> { black_box(bytes); Ok(bytes.len()) }
    fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
}
impl tokio::io::AsyncRead for Memory {
    fn poll_read(mut self: Pin<&mut Self>, _: &mut Context<'_>, buffer: &mut tokio::io::ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        let count = buffer.remaining().min(self.input.len() - self.start);
        buffer.put_slice(&self.input[self.start..self.start + count]);
        self.start += count;
        Poll::Ready(Ok(()))
    }
}
impl tokio::io::AsyncWrite for Memory {
    fn poll_write(self: Pin<&mut Self>, _: &mut Context<'_>, bytes: &[u8]) -> Poll<std::io::Result<usize>> { black_box(bytes); Poll::Ready(Ok(bytes.len())) }
    // As a socket: whoever sends a header and a payload in one call needn't copy the payload.
    fn poll_write_vectored(self: Pin<&mut Self>, _: &mut Context<'_>, slices: &[std::io::IoSlice<'_>]) -> Poll<std::io::Result<usize>> {
        black_box(slices);
        Poll::Ready(Ok(slices.iter().map(|slice| slice.len()).sum()))
    }
    fn is_write_vectored(&self) -> bool { true }
    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> { Poll::Ready(Ok(())) }
    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> { Poll::Ready(Ok(())) }
}

/// The least of the rounds. `setup` isn't measured.
fn measure<T>(name: &str, messages: usize, mut setup: impl FnMut() -> T, mut work: impl FnMut(&mut T)) {
    let (mut ns, mut count) = (f64::MAX, f64::MAX);
    for _ in 0..4 {
        let mut state = setup();
        let (i, t) = (instructions(), Instant::now());
        work(&mut state);
        let elapsed = t.elapsed().as_nanos() as f64;
        count = count.min((instructions() - i) as f64 / messages as f64);
        ns = ns.min(elapsed / messages as f64);
    }
    println!("{name}\t{ns:.1}\t{count:.0}");
}

pub fn run(runtime: &tokio::runtime::Runtime, only: Option<String>) {
    let wants = |library: &str| only.as_deref().is_none_or(|o| o == library);
    let mut config = tungstenite::protocol::WebSocketConfig::default();
    config.max_message_size = Some(LIMIT);
    config.max_frame_size = Some(LIMIT);
    let limits = || tokio_websockets::Limits::default().max_payload_len(Some(LIMIT));
    for size in [16usize, 125, 1024, 16384, 1 << 20] {
        let batch = (256 * 1024 / (size + 14)).max(1);
        let repeat = ((16 << 20) / (size * batch)).clamp(4, 20);
        let messages = batch * repeat;
        for kind in ["binary", "text"] {
            let p = payload(size, kind);
            for server in [false, true] {
                let side = if server { "server" } else { "client" };
                let input = stream(&p, kind, server, batch);
                let whole = || Memory { input: input.repeat(repeat), start: 0 };
                let name = |library: &str, job: &str| format!("{library}\t{job}\t{side}\t{kind}\t{size}");
                let expected = size * messages;
                if wants("sockudo-ws") {
                    // Its core, given buffers it owns.
                    let role = if server { sockudo_ws::Role::Server } else { sockudo_ws::Role::Client };
                    measure(&name("sockudo-ws", "receive"), messages, || (0..repeat).map(|_| BytesMut::from(&input[..])).collect::<Vec<_>>(), |buffers| {
                        let (mut protocol, mut out, mut total) = (Protocol::new(role, LIMIT, LIMIT), Vec::with_capacity(batch), 0);
                        for buffer in buffers.iter_mut() {
                            protocol.process_into(buffer, &mut out).unwrap();
                            for m in &out { total += m.as_bytes().len() }
                        }
                        assert_eq!(total, expected);
                    });
                    let message = if kind == "binary" { sockudo_ws::Message::Binary(Bytes::from(p.clone())) } else { sockudo_ws::Message::Text(Bytes::from(p.clone())) };
                    let (mut protocol, mut out) = (Protocol::new(role, LIMIT, LIMIT), BytesMut::with_capacity((size + 14) * batch + 64));
                    measure(&name("sockudo-ws", "send"), messages, || (), |_| for _ in 0..repeat {
                        out.clear();
                        for _ in 0..batch { protocol.encode_message(&message, &mut out).unwrap(); }
                        black_box(&out[..]);
                    });
                }
                if wants("fastwebsockets") {
                    let role = || if server { FRole::Server } else { FRole::Client };
                    measure(&name("fastwebsockets", "receive"), messages, whole, |memory| {
                        let mut ws = WebSocket::after_handshake(std::mem::replace(memory, Memory::empty()), role());
                        ws.set_max_message_size(LIMIT);
                        let mut ws = fastwebsockets::FragmentCollector::new(ws);
                        let total: usize = runtime.block_on(async { let mut total = 0; for _ in 0..messages { total += ws.read_frame().await.unwrap().payload.len() } total });
                        assert_eq!(total, expected);
                    });
                    let mut ws = WebSocket::after_handshake(Memory::empty(), role());
                    ws.set_writev(true);
                    measure(&name("fastwebsockets", "send"), messages, || (), |_| runtime.block_on(async {
                        for _ in 0..messages { ws.write_frame(Frame::new(true, if kind == "binary" { OpCode::Binary } else { OpCode::Text }, None, Payload::Borrowed(&p))).await.unwrap() }
                    }));
                }
                if wants("tungstenite") {
                    use tungstenite::{Message, protocol::Role};
                    let role = || if server { Role::Server } else { Role::Client };
                    measure(&name("tungstenite", "receive"), messages, whole, |memory| {
                        let mut ws = tungstenite::WebSocket::from_raw_socket(std::mem::replace(memory, Memory::empty()), role(), Some(config));
                        let mut total = 0;
                        for _ in 0..messages { total += ws.read().unwrap().len() }
                        assert_eq!(total, expected);
                    });
                    let message = if kind == "binary" { Message::binary(Bytes::from(p.clone())) } else { Message::text(String::from_utf8(p.clone()).unwrap()) };
                    let mut ws = tungstenite::WebSocket::from_raw_socket(Memory::empty(), role(), Some(config));
                    measure(&name("tungstenite", "send"), messages, || (), |_| { for _ in 0..messages { ws.write(message.clone()).unwrap() } ws.flush().unwrap() });
                }
                if wants("tokio-websockets") {
                    use tokio_websockets::Message;
                    let open = |memory| if server { tokio_websockets::ServerBuilder::new().limits(limits()).serve(memory) } else { tokio_websockets::ClientBuilder::new().limits(limits()).take_over(memory) };
                    measure(&name("tokio-websockets", "receive"), messages, whole, |memory| {
                        let mut ws = open(std::mem::replace(memory, Memory::empty()));
                        let total: usize = runtime.block_on(async { let mut total = 0; for _ in 0..messages { total += ws.next().await.unwrap().unwrap().as_payload().len() } total });
                        assert_eq!(total, expected);
                    });
                    let message = if kind == "binary" { Message::binary(Bytes::from(p.clone())) } else { Message::text(String::from_utf8(p.clone()).unwrap()) };
                    let mut ws = open(Memory::empty());
                    measure(&name("tokio-websockets", "send"), messages, || (), |_| {
                        runtime.block_on(async { for _ in 0..messages { ws.feed(message.clone()).await.unwrap() } ws.flush().await.unwrap() });
                    });
                }
            }
        }
    }
    let _ = async {}.now_or_never();
}
