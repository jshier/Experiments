//! The `h2` crate's client over a script in memory. Its futures are polled by hand, with a waker that does nothing: no runtime's work is in the numbers.

use bytes::Bytes;
use h2::client::{Connection, SendRequest};
use http::{Method, Request};
use std::cell::UnsafeCell;
use std::future::Future;
use std::io::{self, IoSlice};
use std::pin::{pin, Pin};
use std::rc::Rc;
use std::slice::from_raw_parts;
use std::task::{Context, Poll, Waker};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

#[repr(C)]
pub struct ServerFrames {
    bytes: *mut u8,
    count: usize,
    stream_offsets: *const usize,
    stream_count: usize,
}

impl ServerFrames {
    unsafe fn address(&self, stream: u32) {
        for &offset in from_raw_parts(self.stream_offsets, self.stream_count) {
            std::ptr::copy_nonoverlapping(stream.to_be_bytes().as_ptr(), self.bytes.add(offset), 4);
        }
    }
}

#[repr(C)]
pub struct Http2Script {
    settings: ServerFrames,
    response: ServerFrames,
    head: ServerFrames,
    data: ServerFrames,
    last_data: ServerFrames,
    windows: ServerFrames,
}

/// What the server sent and the client hasn't read; what the client writes is counted.
struct Wire {
    bytes: *const u8,
    count: usize,
}

struct Pipe(Rc<UnsafeCell<Wire>>);

impl AsyncRead for Pipe {
    fn poll_read(self: Pin<&mut Self>, _: &mut Context, buffer: &mut ReadBuf) -> Poll<io::Result<()>> {
        // (One thread, and nobody keeps a reference.)
        let wire = unsafe { &mut *self.0.get() };
        if wire.count == 0 { return Poll::Pending }
        let count = wire.count.min(buffer.remaining());
        buffer.put_slice(unsafe { from_raw_parts(wire.bytes, count) });
        wire.bytes = unsafe { wire.bytes.add(count) };
        wire.count -= count;
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for Pipe {
    fn poll_write(self: Pin<&mut Self>, _: &mut Context, bytes: &[u8]) -> Poll<io::Result<usize>> { Poll::Ready(Ok(bytes.len())) }
    fn poll_write_vectored(self: Pin<&mut Self>, _: &mut Context, slices: &[IoSlice]) -> Poll<io::Result<usize>> {
        Poll::Ready(Ok(slices.iter().map(|slice| slice.len()).sum()))
    }
    fn is_write_vectored(&self) -> bool { true }
    fn poll_flush(self: Pin<&mut Self>, _: &mut Context) -> Poll<io::Result<()>> { Poll::Ready(Ok(())) }
    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context) -> Poll<io::Result<()>> { Poll::Ready(Ok(())) }
}

pub struct Client {
    connection: Connection<Pipe, Bytes>,
    requests: SendRequest<Bytes>,
    wire: Rc<UnsafeCell<Wire>>,
    script: *const Http2Script,
    get: Request<()>,
    post: Request<()>,
    body: Bytes,
}

fn request(method: Method) -> Request<()> {
    Request::builder()
        .method(method)
        .uri("https://example.com/index.html")
        .header("user-agent", "benchmark/1.0")
        .header("accept", "*/*")
        .body(())
        .unwrap()
}

impl Client {
    /// Gives the connection `frames`, and lets it work until it waits. `None` if it ended.
    unsafe fn receive(&mut self, frames: &ServerFrames) -> Option<()> {
        *self.wire.get() = Wire { bytes: frames.bytes, count: frames.count };
        self.work()
    }

    fn work(&mut self) -> Option<()> {
        let mut context = Context::from_waker(Waker::noop());
        match Pin::new(&mut self.connection).poll(&mut context) {
            Poll::Pending => Some(()),
            Poll::Ready(_) => None,
        }
    }

    unsafe fn exchange(&mut self) -> Option<u64> {
        let mut context = Context::from_waker(Waker::noop());
        let (response, _) = self.requests.send_request(self.get.clone(), true).ok()?;
        self.work()?;
        let script = &*self.script;
        script.response.address(response.stream_id().as_u32());
        self.receive(&script.response)?;
        let Poll::Ready(Ok(response)) = pin!(response).poll(&mut context) else { return None };
        let mut total = response.status().as_u16() as u64;
        for value in response.headers().values() { total += value.len() as u64 }
        let mut body = response.into_body();
        while let Poll::Ready(Some(data)) = body.poll_data(&mut context) {
            let count = data.ok()?.len();
            total += count as u64;
            body.flow_control().release_capacity(count).ok()?;
        }
        body.is_end_stream().then_some(total)
    }

    unsafe fn download(&mut self) -> Option<u64> {
        let mut context = Context::from_waker(Waker::noop());
        let (response, _) = self.requests.send_request(self.get.clone(), true).ok()?;
        self.work()?;
        let script = &*self.script;
        let stream = response.stream_id().as_u32();
        script.head.address(stream);
        script.data.address(stream);
        script.last_data.address(stream);
        self.receive(&script.head)?;
        let Poll::Ready(Ok(response)) = pin!(response).poll(&mut context) else { return None };
        let mut total = response.status().as_u16() as u64;
        let mut body = response.into_body();
        for round in 0..64 {
            self.receive(if round < 63 { &script.data } else { &script.last_data })?;
            while let Poll::Ready(Some(data)) = body.poll_data(&mut context) {
                let count = data.ok()?.len();
                total += count as u64;
                body.flow_control().release_capacity(count).ok()?;
            }
        }
        self.work()?;
        body.is_end_stream().then_some(total)
    }

    unsafe fn upload(&mut self) -> Option<u64> {
        let mut context = Context::from_waker(Waker::noop());
        let (response, mut stream) = self.requests.send_request(self.post.clone(), false).ok()?;
        self.work()?;
        let script = &*self.script;
        script.response.address(response.stream_id().as_u32());
        script.windows.address(response.stream_id().as_u32());
        let total = 63 * 16 * 16_384;
        let mut sent = 0;
        while sent < total {
            stream.reserve_capacity(self.body.len());
            // (`poll_capacity` tells of more, not of what there is.)
            let count = stream.capacity().min(self.body.len()).min(total - sent);
            if count > 0 {
                sent += count;
                stream.send_data(self.body.slice(..count), sent == total).ok()?;
                self.work()?;
            } else if let Poll::Ready(Some(Err(_)) | None) = stream.poll_capacity(&mut context) {
                return None;
            } else if stream.capacity() == 0 {
                self.receive(&script.windows)?;
            }
        }
        self.work()?;
        self.receive(&script.response)?;
        let Poll::Ready(Ok(response)) = pin!(response).poll(&mut context) else { return None };
        let mut body = response.into_body();
        while let Poll::Ready(Some(data)) = body.poll_data(&mut context) {
            body.flow_control().release_capacity(data.ok()?.len()).ok()?;
        }
        body.is_end_stream().then_some(sent as u64)
    }
}

/// A client past its opening, with HTTPBytes' windows, or null.
#[no_mangle]
pub unsafe extern "C" fn h2_client_new(script: *const Http2Script) -> *mut Client {
    let wire = Rc::new(UnsafeCell::new(Wire { bytes: std::ptr::null(), count: 0 }));
    let mut context = Context::from_waker(Waker::noop());
    let mut builder = h2::client::Builder::new();
    builder.initial_window_size(32 << 20).initial_connection_window_size(64 << 20).header_table_size(4096).enable_push(false);
    let opening = pin!(builder.handshake::<_, Bytes>(Pipe(wire.clone())));
    let Poll::Ready(Ok((requests, connection))) = opening.poll(&mut context) else { return std::ptr::null_mut() };
    let mut client = Client { connection, requests, wire, script, get: request(Method::GET), post: request(Method::POST), body: Bytes::from(vec![0; 16_384]) };
    let mut acknowledgment = [0, 0, 0, 4, 1, 0, 0, 0, 0];
    let acknowledgment = ServerFrames { bytes: acknowledgment.as_mut_ptr(), count: 9, stream_offsets: [].as_ptr(), stream_count: 0 };
    if client.receive(&(*script).settings).is_none() || client.receive(&acknowledgment).is_none() { return std::ptr::null_mut() }
    Box::into_raw(Box::new(client))
}

#[no_mangle]
pub unsafe extern "C" fn h2_client_exchanges(client: *mut Client, count: usize) -> u64 {
    let mut total = 0;
    for _ in 0..count {
        match (*client).exchange() {
            Some(count) => total += count,
            None => return 0,
        }
    }
    total
}

#[no_mangle]
pub unsafe extern "C" fn h2_client_download(client: *mut Client) -> u64 { (*client).download().unwrap_or(0) }

#[no_mangle]
pub unsafe extern "C" fn h2_client_upload(client: *mut Client) -> u64 { (*client).upload().unwrap_or(0) }
