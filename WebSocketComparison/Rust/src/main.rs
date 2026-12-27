//! Rust's WebSocket libraries, one of them at a time:
//!
//!     ws-rivals memory
//!     ws-rivals LIBRARY echo PORT [CERT KEY]
//!     ws-rivals LIBRARY client PORT SIZE IN-FLIGHT CONNECTIONS [CA]
//!
//! Each as its own examples do it, on one thread. Where a library separates `feed` from `flush`, what's there is answered before anything is flushed.
mod client;
mod echo;
mod memory;

/// What a socket and a TLS stream have in common.
pub trait Io: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static {}
impl<T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static> Io for T {}

pub const LIMIT: usize = 64 << 20;

fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let text = |index: usize| arguments.get(index).cloned().unwrap_or_default();
    let number = |index: usize| -> usize { text(index).parse().expect("a number") };
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    match text(1).as_str() {
        _ if text(0) == "memory" => memory::run(&runtime, arguments.get(1).cloned()),
        "echo" => runtime.block_on(echo::run(text(0), number(2) as u16, arguments.get(3).map(|cert| (cert.clone(), text(4))))),
        "client" => {
            let local = tokio::task::LocalSet::new();
            local.block_on(&runtime, client::run(text(0), number(2) as u16, number(3), number(4), number(5), arguments.get(6).cloned()))
        }
        _ => panic!("see main.rs for the arguments"),
    }
}
