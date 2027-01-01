//! Rust's HTTP clients behind a C interface, each as its users would have it: `client_make`, `client_run`, `client_is_asked`.
//! All verify the servers' certificates against the root they're given, with rustls and aws-lc.

mod h3_client;
mod hyper_client;
mod reqwest_client;
mod ureq_client;

use bytes::Bytes;
use std::ffi::{c_char, CStr};
use std::sync::Arc;

/// What a client is made for.
#[repr(C)]
pub struct Options {
    url: *const c_char,
    roots: *const c_char,
    /// Stays where it is as long as the client.
    body: *const u8,
    body_count: usize,
    /// 1 for HTTP/1.1, 2, 3.
    version: i32,
    decodes: bool,
    /// Whether each request has a connection of its own.
    is_fresh: bool,
    width: usize,
    /// Whether an async client has a thread for each core rather than the caller's alone.
    has_threads: bool,
}

pub struct Exchange {
    pub url: String,
    pub roots: String,
    pub body: Option<&'static [u8]>,
    pub version: i32,
    pub decodes: bool,
    pub is_fresh: bool,
    pub width: usize,
}

impl Exchange {
    pub fn uri(&self) -> http::Uri { self.url.parse().unwrap() }
    pub fn body(&self) -> Bytes { self.body.map_or(Bytes::new(), Bytes::from_static) }

    pub fn tls(&self, protocols: &[&[u8]]) -> rustls::ClientConfig {
        use rustls_pki_types::pem::PemObject;
        let mut roots = rustls::RootCertStore::empty();
        for certificate in rustls_pki_types::CertificateDer::pem_file_iter(&self.roots).unwrap() { roots.add(certificate.unwrap()).unwrap(); }
        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let mut config = rustls::ClientConfig::builder_with_provider(provider).with_safe_default_protocol_versions().unwrap()
            .with_root_certificates(roots).with_no_client_auth();
        // Each new connection is a full handshake, for every client compared. (The servers have no tickets for it either.)
        if self.is_fresh { config.resumption = rustls::client::Resumption::disabled(); }
        config.alpn_protocols = protocols.iter().map(|name| name.to_vec()).collect();
        config
    }

    pub fn runtime(&self, has_threads: bool) -> tokio::runtime::Runtime {
        let mut builder = if has_threads { tokio::runtime::Builder::new_multi_thread() } else { tokio::runtime::Builder::new_current_thread() };
        builder.enable_all().build().unwrap()
    }

    /// How many of `count` requests each of `width` tasks makes: a multiple of the width.
    pub fn share(&self, count: usize) -> usize { count / self.width }
}

pub trait Client {
    /// Makes `count` requests, the width at a time: the bodies' bytes, or -1.
    fn run(&mut self, count: usize) -> i64;
    /// Whether the last response was a 200 by the exchange's version.
    fn is_asked(&self) -> bool;
}

/// A client by its name ("hyper", "reqwest", "ureq", "h3"), or null if it can't do the exchange.
#[no_mangle]
pub unsafe extern "C" fn client_make(name: *const c_char, options: &Options) -> *mut Box<dyn Client> {
    let text = |pointer| CStr::from_ptr(pointer).to_str().unwrap();
    let exchange = Exchange {
        url: text(options.url).to_owned(),
        roots: text(options.roots).to_owned(),
        body: if options.body.is_null() { None } else { Some(std::slice::from_raw_parts(options.body, options.body_count)) },
        version: options.version,
        decodes: options.decodes,
        is_fresh: options.is_fresh,
        width: options.width,
    };
    let client: Option<Box<dyn Client>> = match text(name) {
        "hyper" if exchange.version < 3 && !exchange.decodes => Some(Box::new(hyper_client::HyperClient::new(exchange, options.has_threads))),
        "reqwest" => Some(Box::new(reqwest_client::ReqwestClient::new(exchange, options.has_threads))),
        "ureq" if exchange.version == 1 => Some(Box::new(ureq_client::UreqClient::new(exchange))),
        "h3" if exchange.version == 3 && !exchange.decodes => Some(Box::new(h3_client::H3Client::new(exchange, options.has_threads))),
        _ => None,
    };
    client.map_or(std::ptr::null_mut(), |client| Box::into_raw(Box::new(client)))
}

#[no_mangle]
pub unsafe extern "C" fn client_run(client: *mut Box<dyn Client>, count: usize) -> i64 { (*client).run(count) }

#[no_mangle]
pub unsafe extern "C" fn client_is_asked(client: *mut Box<dyn Client>) -> bool { (*client).is_asked() }
