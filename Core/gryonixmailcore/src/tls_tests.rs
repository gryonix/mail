//! The encryption modes against stand-in servers with a self-signed
//! certificate: TLS from the first byte, STARTTLS, nothing; a certificate the
//! person trusted by its fingerprint, a wrong one, none.

use std::sync::Arc;

use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio_rustls::rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use tokio_rustls::rustls::ServerConfig;
use tokio_rustls::TlsAcceptor;

use crate::model::{AccountConfig, ConnectionSecurity};
use crate::tls::{fingerprint, CertificateService};
use crate::MailEngine;

struct Cert {
    der: Vec<u8>,
    key: Vec<u8>,
}

fn self_signed() -> Cert {
    let made = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
    Cert { der: made.cert.der().to_vec(), key: made.key_pair.serialize_der() }
}

fn acceptor(cert: &Cert) -> TlsAcceptor {
    let config = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(
            vec![CertificateDer::from(cert.der.clone())],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(cert.key.clone())),
        )
        .unwrap();
    TlsAcceptor::from(Arc::new(config))
}

/// Answers an IMAP client until it logs out: LOGIN, LIST, LOGOUT.
async fn imap_dialogue<S: AsyncRead + AsyncWrite + Unpin>(io: S, greet: bool) {
    let mut io = BufReader::new(io);
    if greet {
        io.get_mut().write_all(b"* OK ready\r\n").await.unwrap();
    }
    loop {
        let mut line = String::new();
        if io.read_line(&mut line).await.unwrap_or(0) == 0 {
            return;
        }
        let mut parts = line.trim_end().splitn(3, ' ');
        let tag = parts.next().unwrap_or("").to_string();
        let verb = parts.next().unwrap_or("").to_ascii_uppercase();
        let reply = match verb.as_str() {
            "LOGIN" => format!("{tag} OK logged in\r\n"),
            "LIST" => format!("* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n{tag} OK done\r\n"),
            "LOGOUT" => format!("* BYE\r\n{tag} OK bye\r\n"),
            _ => format!("{tag} BAD\r\n"),
        };
        io.get_mut().write_all(reply.as_bytes()).await.unwrap();
        if verb == "LOGOUT" {
            return;
        }
    }
}

/// An IMAP server on TLS from the first byte.
async fn imap_tls_server(cert: &Cert) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let acceptor = acceptor(cert);
    tokio::spawn(async move {
        loop {
            let Ok((sock, _)) = listener.accept().await else { return };
            let acceptor = acceptor.clone();
            tokio::spawn(async move {
                if let Ok(tls) = acceptor.accept(sock).await {
                    imap_dialogue(tls, true).await;
                }
            });
        }
    });
    port
}

/// An IMAP server that starts plain and upgrades on STARTTLS; with no
/// certificate it never upgrades and stays plain (a server with no encryption).
async fn imap_starttls_server(cert: Option<&Cert>) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let acceptor = cert.map(acceptor);
    tokio::spawn(async move {
        loop {
            let Ok((sock, _)) = listener.accept().await else { return };
            let acceptor = acceptor.clone();
            tokio::spawn(async move {
                let mut io = BufReader::new(sock);
                io.get_mut().write_all(b"* OK ready\r\n").await.unwrap();
                let Some(acceptor) = acceptor else {
                    imap_dialogue(io, false).await;
                    return;
                };
                let mut line = String::new();
                if io.read_line(&mut line).await.unwrap_or(0) == 0 {
                    return;
                }
                if !line.to_ascii_uppercase().contains("STARTTLS") {
                    return;
                }
                io.get_mut().write_all(b"s1 OK begin TLS\r\n").await.unwrap();
                if let Ok(tls) = acceptor.accept(io.into_inner()).await {
                    imap_dialogue(tls, false).await;
                }
            });
        }
    });
    port
}

fn account(port: u16, security: ConnectionSecurity, pin: &str) -> AccountConfig {
    AccountConfig {
        id: "t".into(),
        email: "anna@home.example".into(),
        imap_host: "localhost".into(),
        imap_port: port,
        smtp_host: "localhost".into(),
        smtp_port: 0,
        login: "anna".into(),
        imap_security: security,
        trusted_cert: pin.into(),
        ..Default::default()
    }
}

fn engine() -> Arc<MailEngine> {
    MailEngine::new(":memory:".into()).unwrap()
}

#[tokio::test]
async fn a_self_signed_server_is_refused_until_its_certificate_is_trusted() {
    let cert = self_signed();
    let port = imap_tls_server(&cert).await;
    let e = engine();

    let refused = e.verify_account(account(port, ConnectionSecurity::Tls, ""), "pw".into()).await.unwrap_err();
    assert!(refused.to_string().contains("certificate"), "{refused}");

    // The wrong certificate trusted: still refused.
    let wrong = self_signed();
    assert!(e.verify_account(account(port, ConnectionSecurity::Tls, &fingerprint(&wrong.der)), "pw".into()).await.is_err());

    // This one trusted: in. Colons and capitals, as a person would paste it, are fine.
    let pin = fingerprint(&cert.der);
    e.verify_account(account(port, ConnectionSecurity::Tls, &pin), "pw".into()).await.unwrap();
    let pasted: String = pin.as_bytes().chunks(2).map(|c| String::from_utf8_lossy(c).to_uppercase()).collect::<Vec<_>>().join(":");
    e.verify_account(account(port, ConnectionSecurity::Auto, &pasted), "pw".into()).await.unwrap();
}

#[tokio::test]
async fn the_certificate_a_server_shows_can_be_looked_at() {
    let cert = self_signed();
    let port = imap_tls_server(&cert).await;
    let shown = engine()
        .server_certificate(account(port, ConnectionSecurity::Tls, ""), CertificateService::Imap)
        .await
        .unwrap();
    let want: String = fingerprint(&cert.der).as_bytes().chunks(2).map(|c| String::from_utf8_lossy(c).to_uppercase()).collect::<Vec<_>>().join(":");
    assert_eq!(shown.sha256, want);
    assert!(!shown.trusted_by_system);
}

#[tokio::test]
async fn starttls_upgrades_before_the_password_and_plain_needs_no_certificate() {
    let cert = self_signed();
    let e = engine();

    let port = imap_starttls_server(Some(&cert)).await;
    e.verify_account(account(port, ConnectionSecurity::StartTls, &fingerprint(&cert.der)), "pw".into()).await.unwrap();
    // The same server, certificate not trusted: refused, and no password was sent.
    assert!(e.verify_account(account(port, ConnectionSecurity::StartTls, ""), "pw".into()).await.is_err());
    // The certificate can be looked at through STARTTLS too.
    let shown = e.server_certificate(account(port, ConnectionSecurity::StartTls, ""), CertificateService::Imap).await.unwrap();
    assert_eq!(shown.sha256.replace(':', "").to_lowercase(), fingerprint(&cert.der));

    // A server that offers no upgrade is refused when STARTTLS is required…
    let plain = imap_starttls_server(None).await;
    assert!(e.verify_account(account(plain, ConnectionSecurity::StartTls, ""), "pw".into()).await.is_err());
    // …and used as it is when the person chose no encryption.
    e.verify_account(account(plain, ConnectionSecurity::Plain, ""), "pw".into()).await.unwrap();
    // TLS asked of a plain server is not silently downgraded.
    assert!(e.verify_account(account(plain, ConnectionSecurity::Tls, ""), "pw".into()).await.is_err());
}

// MARK: - SMTP

/// An SMTP server: plain at first, STARTTLS, then `PLAIN` sign-in and a message.
async fn smtp_server(cert: &Cert, offers_starttls: bool) -> (u16, tokio::task::JoinHandle<(String, String)>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let acceptor = acceptor(cert);
    let handle = tokio::spawn(async move {
        let (sock, _) = listener.accept().await.unwrap();
        let mut io = BufReader::new(sock);
        async fn line<S: AsyncRead + Unpin>(io: &mut BufReader<S>) -> String {
            let mut l = String::new();
            io.read_line(&mut l).await.unwrap();
            l.trim_end().to_string()
        }
        io.get_mut().write_all(b"220 hi\r\n").await.unwrap();
        assert!(line(&mut io).await.starts_with("EHLO"));
        if !offers_starttls {
            io.get_mut().write_all(b"250 hi\r\n").await.unwrap();
            // The client leaves without signing in.
            let mut rest = String::new();
            let _ = io.read_line(&mut rest).await;
            return (rest, String::new());
        }
        io.get_mut().write_all(b"250-hi\r\n250 STARTTLS\r\n").await.unwrap();
        assert_eq!(line(&mut io).await, "STARTTLS");
        io.get_mut().write_all(b"220 go\r\n").await.unwrap();
        let tls = acceptor.accept(io.into_inner()).await.unwrap();
        let mut io = BufReader::new(tls);
        assert!(line(&mut io).await.starts_with("EHLO"));
        io.get_mut().write_all(b"250-hi\r\n250 AUTH PLAIN LOGIN\r\n").await.unwrap();
        let auth = line(&mut io).await;
        io.get_mut().write_all(b"235 ok\r\n").await.unwrap();
        assert!(line(&mut io).await.starts_with("MAIL FROM:<anna@home.example>"));
        io.get_mut().write_all(b"250 ok\r\n").await.unwrap();
        assert!(line(&mut io).await.starts_with("RCPT TO:<bob@home.example>"));
        io.get_mut().write_all(b"250 ok\r\n").await.unwrap();
        assert_eq!(line(&mut io).await, "DATA");
        io.get_mut().write_all(b"354 go\r\n").await.unwrap();
        let mut body = String::new();
        loop {
            let l = line(&mut io).await;
            if l == "." {
                break;
            }
            body.push_str(&l);
            body.push('\n');
        }
        io.get_mut().write_all(b"250 queued\r\n").await.unwrap();
        (auth, body)
    });
    (port, handle)
}

#[tokio::test]
async fn smtp_starttls_with_a_trusted_certificate_signs_in_with_plain_and_sends() {
    let cert = self_signed();
    let (port, server) = smtp_server(&cert, true).await;
    let mut cfg = account(0, ConnectionSecurity::Auto, &fingerprint(&cert.der));
    cfg.smtp_port = port;
    cfg.smtp_security = ConnectionSecurity::StartTls;
    cfg.smtp_login = "anna-smtp".into();
    crate::smtp::send(&cfg, "secret", b"Subject: hi\n\nbody\n", &["bob@home.example".to_string()]).await.unwrap();
    let (auth, body) = server.await.unwrap();
    use base64::Engine as _;
    let token = auth.strip_prefix("AUTH PLAIN ").unwrap();
    let decoded = String::from_utf8(base64::engine::general_purpose::STANDARD.decode(token).unwrap()).unwrap();
    assert_eq!(decoded, "\0anna-smtp\0secret", "the SMTP login is used, not the IMAP one");
    assert_eq!(body, "Subject: hi\n\nbody\n");
}

#[tokio::test]
async fn smtp_with_required_starttls_refuses_a_server_that_does_not_offer_it() {
    let cert = self_signed();
    let (port, server) = smtp_server(&cert, false).await;
    let mut cfg = account(0, ConnectionSecurity::Auto, "");
    cfg.smtp_port = port;
    cfg.smtp_security = ConnectionSecurity::StartTls;
    let e = crate::smtp::send(&cfg, "secret", b"x", &["bob@home.example".to_string()]).await.unwrap_err();
    assert!(e.to_string().contains("STARTTLS"), "{e}");
    let (rest, _) = server.await.unwrap();
    assert!(!rest.contains("AUTH"), "no sign-in was attempted: {rest}");
}

/// A university's Exchange: 465 offers NTLM alone, 587 takes the password after STARTTLS.
#[tokio::test]
async fn a_letter_goes_through_the_submission_port() {
    let cert = self_signed();
    let tls = acceptor(&cert);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        async fn line<S: AsyncRead + AsyncWrite + Unpin>(io: &mut BufReader<S>, say: &str) -> String {
            io.get_mut().write_all(say.as_bytes()).await.unwrap();
            let mut l = String::new();
            io.read_line(&mut l).await.unwrap();
            l.trim_end().to_string()
        }
        let (sock, _) = listener.accept().await.unwrap();
        let mut io = BufReader::new(sock);
        assert_eq!(line(&mut io, "220 hi\r\n").await, "EHLO localhost");
        // No password before the connection is encrypted.
        assert_eq!(line(&mut io, "250-mx\r\n250 STARTTLS\r\n").await, "STARTTLS");
        io.get_mut().write_all(b"220 go\r\n").await.unwrap();
        let mut io = BufReader::new(tls.accept(io.into_inner()).await.unwrap());
        assert_eq!(line(&mut io, "").await, "EHLO localhost");
        assert_eq!(line(&mut io, "250-mx\r\n250 AUTH GSSAPI NTLM LOGIN\r\n").await, "AUTH LOGIN");
        assert_eq!(line(&mut io, "334 VXNlcm5hbWU6\r\n").await, "YW5uYQ==");
        assert_eq!(line(&mut io, "334 UGFzc3dvcmQ6\r\n").await, "c2VjcmV0");
        assert!(line(&mut io, "235 ok\r\n").await.starts_with("MAIL FROM:"));
        assert_eq!(line(&mut io, "250 ok\r\n").await, "RCPT TO:<prof@example.test>");
        assert_eq!(line(&mut io, "250 ok\r\n").await, "DATA");
        let mut body = line(&mut io, "354 go\r\n").await;
        loop {
            let l = line(&mut io, "").await;
            if l == "." { break; }
            body.push_str(&l);
        }
        io.get_mut().write_all(b"250 queued\r\n").await.unwrap();
        body
    });
    let mut a = account(0, ConnectionSecurity::Auto, &fingerprint(&cert.der));
    a.smtp_port = 465;
    crate::smtp::send_by_submission(&a, port, "secret", b"Subject: Frage\r\n\r\nHallo\r\n", &["prof@example.test".to_string()]).await.unwrap();
    assert!(server.await.unwrap().contains("Hallo"));
}

/// A server that takes only the mailbox's own address on the envelope: a letter from an alias goes out under
/// that one and keeps the alias in what is read. A refused recipient stays a refusal.
#[tokio::test]
async fn a_letter_from_an_alias_goes_out_under_the_own_address_when_the_server_wants_it() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let log = seen.clone();
    tokio::spawn(async move {
        loop {
            let (sock, _) = listener.accept().await.unwrap();
            let mut io = BufReader::new(sock);
            io.get_mut().write_all(b"220 hi\r\n").await.unwrap();
            let mut data = false;
            loop {
                let mut l = String::new();
                if io.read_line(&mut l).await.unwrap_or(0) == 0 { break; }
                let l = l.trim_end().to_string();
                log.lock().unwrap().push(l.clone());
                let say = match l.as_str() {
                    "." => { data = false; "250 queued" }
                    _ if data => continue,
                    "DATA" => { data = true; "354 go" }
                    "EHLO localhost" => "250-mx\r\n250 AUTH PLAIN",
                    "MAIL FROM:<shop@home.example>" => "553 5.7.1 Sender address rejected: not owned by user anna",
                    "RCPT TO:<nobody@home.example>" => "550 5.1.1 no such user",
                    _ => "250 ok",
                };
                let say = if l.starts_with("AUTH") { "235 ok" } else { say };
                io.get_mut().write_all(format!("{say}\r\n").as_bytes()).await.unwrap();
            }
        }
    });
    let mut cfg = account(0, ConnectionSecurity::Auto, "");
    let own = cfg.email.clone();
    cfg.smtp_port = port;
    cfg.smtp_security = ConnectionSecurity::Plain;
    cfg.email = "shop@home.example".into();
    let raw = b"From: shop@home.example\r\nSubject: hi\r\n\r\nbody\r\n";
    crate::smtp::send_from(&cfg, &own, "secret", raw, &["bob@home.example".to_string()]).await.unwrap();
    let lines = seen.lock().unwrap().clone();
    assert!(lines.contains(&format!("MAIL FROM:<{own}>")), "{lines:?}");
    assert_eq!(lines.iter().filter(|l| *l == ".").count(), 1, "sent once");
    assert!(lines.contains(&"From: shop@home.example".to_string()));

    let e = crate::smtp::send_from(&cfg, &own, "secret", raw, &["nobody@home.example".to_string()]).await.unwrap_err();
    assert!(e.to_string().contains("not owned"), "{e}");
}
