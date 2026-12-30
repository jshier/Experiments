//! What the server and the clients share: transport settings, trust, sockets, and the measuring.
pub mod measure;
pub mod scenarios;

use quinn::{TransportConfig, VarInt};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use std::sync::{Arc, atomic::{AtomicU64, Ordering}};

pub const STREAM_WINDOW: u32 = 32 << 20;
pub const CONNECTION_WINDOW: u32 = 64 << 20;
pub const STREAMS: u32 = 10_000;
pub const DATAGRAMS: usize = 16 << 20;
pub const SOCKET: usize = 7 << 20;

/// The same for the server and the clients here; the Go programs set the same numbers where quic-go has them.
pub fn transport() -> TransportConfig {
    let mut t = TransportConfig::default();
    t.stream_receive_window(VarInt::from_u32(STREAM_WINDOW))
        .receive_window(VarInt::from_u32(CONNECTION_WINDOW))
        .send_window(CONNECTION_WINDOW as u64)
        .max_concurrent_bidi_streams(VarInt::from_u32(STREAMS))
        .max_concurrent_uni_streams(VarInt::from_u32(STREAMS))
        .datagram_receive_buffer_size(Some(DATAGRAMS))
        .datagram_send_buffer_size(1 << 20);
    t
}

/// How many were made.
pub static SOCKETS: AtomicU64 = AtomicU64::new(0);

/// A UDP socket with 7 MB of buffers (`kern.ipc.maxsockbuf` is 8 MB with its overhead).
pub fn socket(address: std::net::SocketAddr) -> std::net::UdpSocket {
    SOCKETS.fetch_add(1, Ordering::Relaxed);
    let s = socket2::Socket::new(socket2::Domain::for_address(address), socket2::Type::DGRAM, Some(socket2::Protocol::UDP)).unwrap();
    s.set_recv_buffer_size(SOCKET).unwrap();
    s.set_send_buffer_size(SOCKET).unwrap();
    s.set_nonblocking(true).unwrap();
    s.bind(&address.into()).unwrap();
    s.into()
}

/// Handshakes in full: a session that's resumed has no certificate to verify.
pub static FULL_HANDSHAKES: AtomicU64 = AtomicU64::new(0);

/// TLS 1.3 for HTTP/3 with the library's own provider. `resumes`: with the tickets of earlier sessions, kept as rustls does by default; else each shakes hands in full.
pub fn tls(provider: Arc<CryptoProvider>, hash: Option<Vec<u8>>, resumes: bool) -> rustls::ClientConfig {
    let mut config = rustls::ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .unwrap()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(Trust { provider, hash }))
        .with_no_client_auth();
    config.alpn_protocols = vec![b"h3".to_vec()];
    if !resumes { config.resumption = rustls::client::Resumption::disabled() }
    config
}

/// Trusts the certificate with this SHA-256, or any without one; the handshake's signature is checked either way.
#[derive(Debug)]
struct Trust {
    provider: Arc<CryptoProvider>,
    hash: Option<Vec<u8>>,
}

impl ServerCertVerifier for Trust {
    fn verify_server_cert(&self, end: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, rustls::Error> {
        FULL_HANDSHAKES.fetch_add(1, Ordering::Relaxed);
        match &self.hash {
            Some(hash) if sha256(&self.provider, end) != *hash => Err(rustls::Error::InvalidCertificate(rustls::CertificateError::UnknownIssuer)),
            _ => Ok(ServerCertVerified::assertion()),
        }
    }
    fn verify_tls12_signature(&self, m: &[u8], c: &CertificateDer<'_>, d: &rustls::DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(m, c, d, &self.provider.signature_verification_algorithms)
    }
    fn verify_tls13_signature(&self, m: &[u8], c: &CertificateDer<'_>, d: &rustls::DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(m, c, d, &self.provider.signature_verification_algorithms)
    }
    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> { self.provider.signature_verification_algorithms.supported_schemes() }
}

pub fn sha256(provider: &Arc<CryptoProvider>, certificate: &[u8]) -> Vec<u8> {
    let der = CertificateDer::from(certificate);
    web_transport_quinn::crypto::sha256(provider, &der).unwrap().as_ref().to_vec()
}
pub fn hex(bytes: &[u8]) -> String { bytes.iter().map(|b| format!("{b:02x}")).collect() }
pub fn unhex(text: &str) -> Vec<u8> { (0..text.len() / 2).map(|i| u8::from_str_radix(&text[2 * i..2 * i + 2], 16).expect("hexadecimal")).collect() }
