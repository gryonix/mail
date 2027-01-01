//! A small SMTP client of our own, for what the mail library does not do:
//! a mailbox set to a particular kind of encryption (STARTTLS required, or
//! none), a server whose certificate the person chose to trust, and
//! servers that sign in with NTLM (a Windows domain's Exchange). The usual way
//! is `mail-send` (see `smtp.rs`); this runs when the mailbox asks for
//! something it cannot do, or after it was refused.
//!
//! Connect, secure the connection (TLS from the start, or STARTTLS — a password
//! never crosses a connection the mailbox wanted encrypted before it is), sign
//! in with the best mechanism the server offers (`PLAIN`, `LOGIN`, `NTLM`),
//! the envelope, the message.

use std::time::Duration;

use base64::Engine as _;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
#[cfg(test)]
use tokio::net::TcpStream;

use crate::model::ConnectionSecurity;
use crate::tls::MailStream;

use crate::error::MailError;
use crate::model::AccountConfig;

const B64: base64::engine::GeneralPurpose = base64::engine::general_purpose::STANDARD;
const WAIT: Duration = Duration::from_secs(60);

struct Dialogue<S> {
    io: BufReader<S>,
}

impl<S: AsyncRead + AsyncWrite + Unpin> Dialogue<S> {
    fn new(stream: S) -> Self {
        Self { io: BufReader::new(stream) }
    }

    /// One reply, which may run over several lines (`250-…` until `250 …`).
    async fn reply(&mut self) -> Result<(u16, String), MailError> {
        let mut text = String::new();
        loop {
            let mut line = String::new();
            let n = tokio::time::timeout(WAIT, self.io.read_line(&mut line))
                .await
                .map_err(|_| MailError::Network { message: "the SMTP server did not answer".into() })?
                .map_err(MailError::network)?;
            if n == 0 {
                return Err(MailError::Network { message: "the SMTP server closed the connection".into() });
            }
            let line = line.trim_end();
            let code: u16 = line
                .get(..3)
                .and_then(|c| c.parse().ok())
                .ok_or_else(|| MailError::Protocol { message: format!("unexpected SMTP reply: {line}") })?;
            text.push_str(line.get(4..).unwrap_or(""));
            text.push('\n');
            if line.as_bytes().get(3) != Some(&b'-') {
                return Ok((code, text));
            }
        }
    }

    async fn send_line(&mut self, line: &str) -> Result<(), MailError> {
        let out = self.io.get_mut();
        out.write_all(format!("{line}\r\n").as_bytes()).await.map_err(MailError::network)?;
        out.flush().await.map_err(MailError::network)
    }

    async fn command(&mut self, line: &str) -> Result<(u16, String), MailError> {
        self.send_line(line).await?;
        self.reply().await
    }
}

fn expect(reply: &(u16, String), ok: &[u16], what: &str) -> Result<(), MailError> {
    if ok.contains(&reply.0) {
        return Ok(());
    }
    let text = reply.1.trim();
    Err(MailError::Protocol { message: format!("SMTP {what}: {} {text}", reply.0) })
}

/// The message as DATA wants it: CRLF line ends, a leading dot doubled, and
/// the closing `.` line.
fn data_block(raw: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(raw.len() + 16);
    let mut lines: Vec<&[u8]> = raw.split(|b| *b == b'\n').collect();
    if lines.last().is_some_and(|l| l.is_empty()) {
        lines.pop();
    }
    for line in lines {
        let line = line.strip_suffix(b"\r").unwrap_or(line);
        if line.first() == Some(&b'.') {
            out.push(b'.');
        }
        out.extend_from_slice(line);
        out.extend_from_slice(b"\r\n");
    }
    out.extend_from_slice(b".\r\n");
    out
}

/// How the sign-in is chosen.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Mechanism {
    /// `PLAIN`, else `LOGIN`, else `NTLM`: the first one the server offers.
    Best,
    /// NTLM only (after the usual ways were refused).
    Ntlm,
}

/// The mechanisms named in the server's `EHLO` answer (`AUTH PLAIN LOGIN`, or
/// the older `AUTH=PLAIN`), upper-cased.
fn offered(ehlo: &str) -> Vec<String> {
    let mut out = Vec::new();
    for line in ehlo.lines() {
        let upper = line.trim().to_ascii_uppercase();
        if let Some(rest) = upper.strip_prefix("AUTH") {
            out.extend(rest.trim_start_matches(['=', ' ']).split([' ', '=']).filter(|m| !m.is_empty()).map(str::to_string));
        }
    }
    out
}

pub(crate) async fn send(
    account: &AccountConfig,
    password: &str,
    raw: &[u8],
    recipients: &[String],
    mechanism: Mechanism,
) -> Result<(), MailError> {
    let host = account.smtp_host.as_str();
    let port = account.smtp_port;
    let security = account.smtp_security.for_smtp(port);
    let tcp = tokio::time::timeout(WAIT, crate::netpolicy::connect(host, port))
        .await
        .map_err(|_| MailError::Network { message: format!("{host}:{port} did not answer") })?
        .map_err(MailError::network)?;
    tcp.set_nodelay(true).ok();
    match security {
        ConnectionSecurity::Tls => {
            let tls = crate::tls::handshake(host, tcp, &account.trusted_cert).await?;
            let mut d = Dialogue::new(MailStream::Tls(Box::new(tls)));
            expect(&d.reply().await?, &[220], "greeting")?;
            converse(d, account, password, raw, recipients, mechanism).await
        }
        ConnectionSecurity::Plain => {
            let mut d = Dialogue::new(MailStream::Plain(tcp));
            expect(&d.reply().await?, &[220], "greeting")?;
            converse(d, account, password, raw, recipients, mechanism).await
        }
        _ => {
            let mut d = Dialogue::new(tcp);
            expect(&d.reply().await?, &[220], "greeting")?;
            let ehlo = d.command("EHLO localhost").await?;
            expect(&ehlo, &[250], "EHLO")?;
            // A password never travels before the connection is encrypted.
            if !ehlo.1.to_ascii_uppercase().contains("STARTTLS") {
                return Err(MailError::Protocol { message: "the SMTP server offers no encryption (STARTTLS); the password is not sent".into() });
            }
            expect(&d.command("STARTTLS").await?, &[220], "STARTTLS")?;
            let tls = crate::tls::handshake(host, d.io.into_inner(), &account.trusted_cert).await?;
            converse(Dialogue::new(MailStream::Tls(Box::new(tls))), account, password, raw, recipients, mechanism).await
        }
    }
}

/// Whether the server takes a password (`PLAIN`, `LOGIN`) on this port, asked without signing in. None when
/// it could not be asked.
pub(crate) async fn takes_password(host: &str, port: u16) -> Option<bool> {
    async fn ask(host: &str, port: u16) -> Result<bool, MailError> {
        let tcp = crate::netpolicy::connect(host, port).await.map_err(MailError::network)?;
        let mut d = if port == 465 {
            let mut d = Dialogue::new(MailStream::Tls(Box::new(crate::tls::handshake(host, tcp, "").await?)));
            expect(&d.reply().await?, &[220], "greeting")?;
            d
        } else {
            let mut d = Dialogue::new(tcp);
            expect(&d.reply().await?, &[220], "greeting")?;
            expect(&d.command("EHLO localhost").await?, &[250], "EHLO")?;
            expect(&d.command("STARTTLS").await?, &[220], "STARTTLS")?;
            Dialogue::new(MailStream::Tls(Box::new(crate::tls::handshake(host, d.io.into_inner(), "").await?)))
        };
        let ehlo = d.command("EHLO localhost").await?;
        expect(&ehlo, &[250], "EHLO")?;
        let _ = d.send_line("QUIT").await;
        Ok(offered(&ehlo.1).iter().any(|m| m == "PLAIN" || m == "LOGIN"))
    }
    tokio::time::timeout(Duration::from_secs(6), ask(host, port)).await.ok()?.ok()
}

/// The certificate an SMTP server shows, in the mode the mailbox uses.
pub(crate) async fn certificate(account: &AccountConfig) -> Result<crate::tls::CertificateInfo, MailError> {
    let host = account.smtp_host.as_str();
    let port = account.smtp_port;
    let tcp = tokio::time::timeout(WAIT, crate::netpolicy::connect(host, port))
        .await
        .map_err(|_| MailError::Network { message: format!("{host}:{port} did not answer") })?
        .map_err(MailError::network)?;
    match account.smtp_security.for_smtp(port) {
        ConnectionSecurity::Plain => Err(MailError::Protocol { message: "an unencrypted connection has no certificate".into() }),
        ConnectionSecurity::Tls => crate::tls::look_at_certificate(host, tcp).await,
        _ => {
            let mut d = Dialogue::new(tcp);
            expect(&d.reply().await?, &[220], "greeting")?;
            let ehlo = d.command("EHLO localhost").await?;
            expect(&ehlo, &[250], "EHLO")?;
            expect(&d.command("STARTTLS").await?, &[220], "STARTTLS")?;
            crate::tls::look_at_certificate(host, d.io.into_inner()).await
        }
    }
}

/// Everything after the connection is secured: EHLO, the sign-in, the
/// envelope, the message.
async fn converse<S: AsyncRead + AsyncWrite + Unpin>(
    mut d: Dialogue<S>,
    account: &AccountConfig,
    password: &str,
    raw: &[u8],
    recipients: &[String],
    mechanism: Mechanism,
) -> Result<(), MailError> {
    let ehlo = d.command("EHLO localhost").await?;
    expect(&ehlo, &[250], "EHLO")?;
    let mechanisms = offered(&ehlo.1);

    let login = if !account.smtp_login.is_empty() {
        account.smtp_login.as_str()
    } else if !account.login.is_empty() {
        account.login.as_str()
    } else {
        account.email.as_str()
    };
    let refused = |what: &str, r: &(u16, String)| MailError::Auth {
        message: format!("SMTP sign-in refused at {what}: {} {}", r.0, r.1.trim()),
    };
    let has = |m: &str| mechanisms.iter().any(|x| x == m);
    if mechanism == Mechanism::Best && has("PLAIN") {
        let token = B64.encode(format!("\0{login}\0{password}"));
        let reply = d.command(&format!("AUTH PLAIN {token}")).await?;
        if reply.0 != 235 {
            return Err(refused("PLAIN", &reply));
        }
    } else if mechanism == Mechanism::Best && has("LOGIN") {
        let start = d.command("AUTH LOGIN").await?;
        if start.0 != 334 {
            return Err(refused("the start", &start));
        }
        let user = d.command(&B64.encode(login)).await?;
        if user.0 != 334 {
            return Err(refused("the user name", &user));
        }
        let done = d.command(&B64.encode(password)).await?;
        if done.0 != 235 {
            return Err(refused("the password", &done));
        }
    } else if mechanism == Mechanism::Ntlm || has("NTLM") {
        let mut sasl = crate::ntlm::Sasl::new(crate::ntlm::Creds::parse(login, password));
        let start = d.command("AUTH NTLM").await?;
        if start.0 != 334 {
            return Err(refused("the start", &start));
        }
        d.send_line(&B64.encode(sasl.step(&[]))).await?;
        let challenge = d.reply().await?;
        if challenge.0 != 334 {
            return Err(refused("the opening", &challenge));
        }
        let challenge = B64
            .decode(challenge.1.trim())
            .map_err(|_| MailError::Protocol { message: "the SMTP server's NTLM challenge is not base64".into() })?;
        d.send_line(&B64.encode(sasl.step(&challenge))).await?;
        let done = d.reply().await?;
        if done.0 != 235 {
            return Err(refused("the answer", &done));
        }
    } else {
        return Err(MailError::Auth {
            message: format!("the SMTP server offers no sign-in this app can use (it offered: {})", mechanisms.join(", ")),
        });
    }

    expect(&d.command(&format!("MAIL FROM:<{}>", account.email)).await?, &[250], "MAIL FROM")?;
    for rcpt in recipients {
        expect(&d.command(&format!("RCPT TO:<{rcpt}>")).await?, &[250, 251], &format!("recipient {rcpt}"))?;
    }
    expect(&d.command("DATA").await?, &[354], "DATA")?;
    {
        let out = d.io.get_mut();
        out.write_all(&data_block(raw)).await.map_err(MailError::network)?;
        out.flush().await.map_err(MailError::network)?;
    }
    expect(&d.reply().await?, &[250], "message")?;
    let _ = d.send_line("QUIT").await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncReadExt;
    use tokio::net::TcpListener;

    #[test]
    fn a_message_is_dot_stuffed_and_closed() {
        assert_eq!(data_block(b"a\n.b\r\nc"), b"a\r\n..b\r\nc\r\n.\r\n");
        assert_eq!(data_block(b"x\r\n"), b"x\r\n.\r\n");
    }

    /// A server of a Windows domain: NTLM only, a challenge, then the message.
    #[tokio::test]
    async fn a_message_goes_out_after_an_ntlm_sign_in() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (sock, _) = listener.accept().await.unwrap();
            let mut io = BufReader::new(sock);
            let mut seen: Vec<String> = Vec::new();
            async fn line(io: &mut BufReader<TcpStream>) -> String {
                let mut l = String::new();
                io.read_line(&mut l).await.unwrap();
                l.trim_end().to_string()
            }
            async fn say(io: &mut BufReader<TcpStream>, s: &str) {
                io.get_mut().write_all(format!("{s}\r\n").as_bytes()).await.unwrap();
            }
            assert_eq!(line(&mut io).await, "EHLO localhost");
            say(&mut io, "250-mx.corp.example").await;
            say(&mut io, "250 AUTH GSSAPI NTLM").await;
            assert_eq!(line(&mut io).await, "AUTH NTLM");
            say(&mut io, "334 ").await;
            let opening = B64.decode(line(&mut io).await).unwrap();
            assert_eq!(&opening[8..12], &1u32.to_le_bytes());
            say(&mut io, &format!("334 {}", B64.encode(crate::ntlm::test_challenge()))).await;
            let answer = B64.decode(line(&mut io).await).unwrap();
            assert_eq!(&answer[8..12], &3u32.to_le_bytes());
            seen.push(String::from_utf8_lossy(&answer).replace('\0', ""));
            say(&mut io, "235 2.7.0 Authentication successful").await;
            assert_eq!(line(&mut io).await, "MAIL FROM:<anna@corp.example>");
            say(&mut io, "250 ok").await;
            assert_eq!(line(&mut io).await, "RCPT TO:<bob@corp.example>");
            say(&mut io, "250 ok").await;
            assert_eq!(line(&mut io).await, "DATA");
            say(&mut io, "354 go").await;
            let mut body = String::new();
            loop {
                let l = line(&mut io).await;
                if l == "." {
                    break;
                }
                body.push_str(&l);
                body.push('\n');
            }
            say(&mut io, "250 queued").await;
            let mut rest = Vec::new();
            let _ = io.read_to_end(&mut rest).await;
            (seen, body)
        });

        let tcp = TcpStream::connect(addr).await.unwrap();
        let account = AccountConfig {
            id: "t".into(),
            email: "anna@corp.example".into(),
            display_name: String::new(),
            imap_host: String::new(),
            imap_port: 0,
            smtp_host: String::new(),
            smtp_port: 0,
            login: "CORP\\anna".into(),
            protocol: crate::model::MailProtocol::Imap,
            jmap_url: String::new(),
            ..Default::default()
        };
        converse(Dialogue::new(tcp), &account, "secret", b"Subject: hi\n\n.dot\nbye\n", &["bob@corp.example".to_string()], Mechanism::Ntlm)
            .await
            .unwrap();
        let (seen, body) = server.await.unwrap();
        assert!(seen[0].contains("CORP") && seen[0].contains("anna"), "the answer names the user");
        assert_eq!(body, "Subject: hi\n\n..dot\nbye\n");
    }

    #[tokio::test]
    async fn a_refused_ntlm_sign_in_is_an_auth_error() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 256];
            let _ = sock.read(&mut buf).await; // EHLO
            sock.write_all(b"250 ok\r\n").await.unwrap();
            let _ = sock.read(&mut buf).await; // AUTH NTLM
            sock.write_all(b"504 5.7.4 Unrecognized authentication type\r\n").await.unwrap();
            let _ = sock.read(&mut buf).await;
        });
        let tcp = TcpStream::connect(addr).await.unwrap();
        let account = AccountConfig {
            id: "t".into(),
            email: "a@b.c".into(),
            display_name: String::new(),
            imap_host: String::new(),
            imap_port: 0,
            smtp_host: String::new(),
            smtp_port: 0,
            login: String::new(),
            protocol: crate::model::MailProtocol::Imap,
            jmap_url: String::new(),
            ..Default::default()
        };
        let e = converse(Dialogue::new(tcp), &account, "x", b"x", &["d@e.f".into()], Mechanism::Ntlm).await.unwrap_err();
        assert!(matches!(e, MailError::Auth { .. }), "{e:?}");
    }
}
