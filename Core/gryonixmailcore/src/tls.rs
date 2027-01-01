//! How the mail connections are encrypted: TLS from the first byte, a plain
//! connection upgraded with STARTTLS, or (only when the person chooses it) no
//! encryption at all; and which certificates are believed.
//!
//! Public authorities are believed as always (`webpki-roots`). In addition a
//! mailbox may carry the SHA-256 of ONE certificate the person chose to trust:
//! a server that vouches for itself (a self-signed certificate, a home server)
//! is then accepted when it shows exactly that certificate, and only that one;
//! a different certificate is refused as before.

use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::client::WebPkiServerVerifier;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, Error as TlsError, RootCertStore, SignatureScheme};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader, ReadBuf};
use tokio::net::TcpStream;
use tokio_rustls::TlsConnector;

use crate::error::MailError;
use crate::model::ConnectionSecurity;

pub type TlsStream = tokio_rustls::client::TlsStream<TcpStream>;

const WAIT: Duration = Duration::from_secs(30);

/// One connection to a mail server, encrypted or not.
#[derive(Debug)]
pub enum MailStream {
    Tls(Box<TlsStream>),
    Plain(TcpStream),
}

impl AsyncRead for MailStream {
    fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Tls(s) => Pin::new(s.as_mut()).poll_read(cx, buf),
            Self::Plain(s) => Pin::new(s).poll_read(cx, buf),
        }
    }
}

impl AsyncWrite for MailStream {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
        match self.get_mut() {
            Self::Tls(s) => Pin::new(s.as_mut()).poll_write(cx, buf),
            Self::Plain(s) => Pin::new(s).poll_write(cx, buf),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Tls(s) => Pin::new(s.as_mut()).poll_flush(cx),
            Self::Plain(s) => Pin::new(s).poll_flush(cx),
        }
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Tls(s) => Pin::new(s.as_mut()).poll_shutdown(cx),
            Self::Plain(s) => Pin::new(s).poll_shutdown(cx),
        }
    }
}

/// SHA-256 of a certificate, as lower-case hex.
pub fn fingerprint(der: &[u8]) -> String {
    hex::encode(Sha256::digest(der))
}

/// What a person copied (`AB:CD:…`, spaces, upper case) as the bare hex.
pub fn normalise_pin(s: &str) -> String {
    s.chars().filter(|c| c.is_ascii_hexdigit()).collect::<String>().to_ascii_lowercase()
}

fn roots() -> RootCertStore {
    let mut roots = RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    roots
}

/// The usual check, except that the one certificate named by `pin` is believed.
#[derive(Debug)]
struct Pinned {
    inner: Arc<WebPkiServerVerifier>,
    pin: String,
}

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        ocsp: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        if !self.pin.is_empty() && fingerprint(end_entity.as_ref()) == self.pin {
            return Ok(ServerCertVerified::assertion());
        }
        self.inner.verify_server_cert(end_entity, intermediates, server_name, ocsp, now)
    }

    fn verify_tls12_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, TlsError> {
        self.inner.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, TlsError> {
        self.inner.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.inner.supported_verify_schemes()
    }
}

/// The TLS settings for a mailbox: public roots, and `pin` if there is one.
pub fn client_config(pin: &str) -> ClientConfig {
    let pin = normalise_pin(pin);
    if pin.is_empty() {
        return ClientConfig::builder().with_root_certificates(roots()).with_no_client_auth();
    }
    let inner = WebPkiServerVerifier::builder(Arc::new(roots()))
        .build()
        .expect("the public roots make a verifier");
    ClientConfig::builder()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(Pinned { inner, pin }))
        .with_no_client_auth()
}

fn tls_error(e: std::io::Error) -> MailError {
    let text = e.to_string();
    // The certificate refusal is the one a person can act on.
    if text.contains("certificate") || text.contains("UnknownIssuer") || text.contains("NotValid") {
        return MailError::Network {
            message: format!("the server's certificate is not trusted ({text}); if the server is yours, trust its certificate in the mailbox settings"),
        };
    }
    MailError::network(e)
}

/// TLS over an open connection.
pub async fn handshake(host: &str, tcp: TcpStream, pin: &str) -> Result<TlsStream, MailError> {
    handshake_with(host, tcp, client_config(pin)).await
}

async fn handshake_with(host: &str, tcp: TcpStream, config: ClientConfig) -> Result<TlsStream, MailError> {
    let name = ServerName::try_from(host.to_string())
        .map_err(|_| MailError::Network { message: format!("bad host name: {host}") })?;
    tcp.set_nodelay(true).ok();
    tokio::time::timeout(WAIT, TlsConnector::from(Arc::new(config)).connect(name, tcp))
        .await
        .map_err(|_| MailError::Network { message: "the server did not answer the TLS handshake".into() })?
        .map_err(tls_error)
}

async fn tcp(host: &str, port: u16) -> Result<TcpStream, MailError> {
    tokio::time::timeout(WAIT, crate::netpolicy::connect(host, port))
        .await
        .map_err(|_| MailError::Network { message: format!("{host}:{port} did not answer") })?
        .map_err(MailError::network)
}

async fn read_line(io: &mut BufReader<&mut TcpStream>) -> Result<String, MailError> {
    let mut line = String::new();
    let n = tokio::time::timeout(WAIT, io.read_line(&mut line))
        .await
        .map_err(|_| MailError::Network { message: "the server did not answer".into() })?
        .map_err(MailError::network)?;
    if n == 0 {
        return Err(MailError::Network { message: "the server closed the connection".into() });
    }
    Ok(line.trim_end().to_string())
}

/// The IMAP greeting, then `STARTTLS`; after "OK" the next bytes are TLS.
async fn imap_starttls(stream: &mut TcpStream) -> Result<(), MailError> {
    let mut io = BufReader::new(stream);
    let greeting = read_line(&mut io).await?;
    if !greeting.starts_with("* OK") && !greeting.starts_with("* PREAUTH") {
        return Err(MailError::Protocol { message: format!("unexpected IMAP greeting: {greeting}") });
    }
    io.get_mut().write_all(b"s1 STARTTLS\r\n").await.map_err(MailError::network)?;
    loop {
        let line = read_line(&mut io).await?;
        if let Some(rest) = line.strip_prefix("s1 ") {
            return if rest.starts_with("OK") {
                Ok(())
            } else {
                Err(MailError::Protocol { message: format!("the IMAP server does not offer STARTTLS ({rest})") })
            };
        }
    }
}

/// An IMAP connection as the mailbox wants it. `security` is already resolved
/// (no `Auto`).
pub async fn open_imap(host: &str, port: u16, security: ConnectionSecurity, pin: &str) -> Result<MailStream, MailError> {
    let mut stream = tcp(host, port).await?;
    match security.for_imap() {
        ConnectionSecurity::Plain => {
            stream.set_nodelay(true).ok();
            Ok(MailStream::Plain(stream))
        }
        ConnectionSecurity::StartTls => {
            imap_starttls(&mut stream).await?;
            Ok(MailStream::Tls(Box::new(handshake(host, stream, pin).await?)))
        }
        _ => Ok(MailStream::Tls(Box::new(handshake(host, stream, pin).await?))),
    }
}

// MARK: - Looking at a server's certificate

/// Which of an account's servers a certificate is asked of.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CertificateService {
    Imap,
    Smtp,
    /// The web address of a JMAP or Exchange (EWS) server.
    Https,
}

/// What a server shows, for the person to compare and decide on.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CertificateInfo {
    /// SHA-256 of the certificate, hex, in groups: `AB:CD:…`.
    pub sha256: String,
    /// Whether public authorities vouch for it already (then nothing needs trusting).
    pub trusted_by_system: bool,
}

/// Records what the server presents and believes it, so that the handshake
/// completes and the certificate can be looked at. Nothing is sent over this connection.
#[derive(Debug)]
struct Capture {
    seen: Arc<Mutex<Option<(Vec<u8>, Vec<Vec<u8>>)>>>,
    schemes: Vec<SignatureScheme>,
}

impl ServerCertVerifier for Capture {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        *self.seen.lock().unwrap() =
            Some((end_entity.as_ref().to_vec(), intermediates.iter().map(|c| c.as_ref().to_vec()).collect()));
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(&self, _m: &[u8], _c: &CertificateDer<'_>, _d: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, TlsError> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn verify_tls13_signature(&self, _m: &[u8], _c: &CertificateDer<'_>, _d: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, TlsError> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.schemes.clone()
    }
}

fn grouped(hex: &str) -> String {
    hex.as_bytes().chunks(2).map(|c| String::from_utf8_lossy(c).to_ascii_uppercase()).collect::<Vec<_>>().join(":")
}

/// Do the TLS handshake over `stream` (already upgraded, if STARTTLS is how
/// this server starts) and report the certificate.
pub(crate) async fn look_at_certificate(host: &str, stream: TcpStream) -> Result<CertificateInfo, MailError> {
    let seen = Arc::new(Mutex::new(None));
    let schemes = rustls::crypto::ring::default_provider().signature_verification_algorithms.supported_schemes();
    let config = ClientConfig::builder()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(Capture { seen: seen.clone(), schemes }))
        .with_no_client_auth();
    let _ = handshake_with(host, stream, config).await?;
    let (leaf, chain) = seen
        .lock()
        .unwrap()
        .take()
        .ok_or_else(|| MailError::Protocol { message: "the server showed no certificate".into() })?;

    let verifier = WebPkiServerVerifier::builder(Arc::new(roots())).build().map_err(MailError::protocol)?;
    let name = ServerName::try_from(host.to_string())
        .map_err(|_| MailError::Network { message: format!("bad host name: {host}") })?;
    let leaf_der = CertificateDer::from(leaf.clone());
    let chain: Vec<CertificateDer<'_>> = chain.into_iter().map(CertificateDer::from).collect();
    let trusted_by_system = verifier.verify_server_cert(&leaf_der, &chain, &name, &[], UnixTime::now()).is_ok();
    Ok(CertificateInfo { sha256: grouped(&fingerprint(&leaf)), trusted_by_system })
}

/// The certificate a web server shows on `port`.
pub(crate) async fn https_certificate(host: &str, port: u16) -> Result<CertificateInfo, MailError> {
    let stream = tcp(host, port).await?;
    look_at_certificate(host, stream).await
}

/// The certificate an IMAP server shows on `port`, in the mode the mailbox uses.
pub(crate) async fn imap_certificate(host: &str, port: u16, security: ConnectionSecurity) -> Result<CertificateInfo, MailError> {
    let mut stream = tcp(host, port).await?;
    match security.for_imap() {
        ConnectionSecurity::Plain => {
            return Err(MailError::Protocol { message: "an unencrypted connection has no certificate".into() })
        }
        ConnectionSecurity::StartTls => imap_starttls(&mut stream).await?,
        _ => {}
    }
    look_at_certificate(host, stream).await
}
