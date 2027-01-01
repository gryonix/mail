use mail_send::smtp::message::Message;
use mail_send::SmtpClientBuilder;

use crate::error::MailError;
use crate::model::AccountConfig;

/// `send` for a letter from an alias (`account` names it): a server that does not take the alias on the
/// envelope is given the mailbox's own address there, as mail programs do. What the letter says in `From:` is
/// the alias either way. Only a refusal comes back as `Protocol`: nothing was handed over then, so nothing is
/// sent twice.
pub async fn send_from(account: &AccountConfig, own: &str, password: &str, raw: &[u8], recipients: &[String]) -> Result<(), MailError> {
    let refused = match send(account, password, raw, recipients).await {
        Err(e @ MailError::Protocol { .. }) if !account.email.eq_ignore_ascii_case(own) => e,
        other => return other,
    };
    let mut under_own = account.clone();
    under_own.email = own.to_string();
    send(&under_own, password, raw, recipients).await.map_err(|_| refused)
}

/// Send through the account's own SMTP server. There is no gryonix relay and
/// there will not be one: the client never sees mail that the user's own
/// server has not already seen.
///
/// The bytes come in already built, because the same bytes are what gets
/// appended to Sent — a copy assembled separately would differ in its
/// Message-ID and break threading on our own replies.
pub async fn send(
    account: &AccountConfig,
    password: &str,
    raw: &[u8],
    recipients: &[String],
) -> Result<(), MailError> {
    if recipients.is_empty() {
        return Err(MailError::NotFound { what: "recipient".to_string() });
    }
    // An address with a line break in it would be a command of its own to the server.
    if let Some(bad) = recipients.iter().chain([&account.email]).find(|a| a.contains(|c: char| c.is_control() || c == '<' || c == '>')) {
        return Err(MailError::Protocol { message: format!("not an address: {}", bad.escape_debug()) });
    }

    // A mailbox set to a particular kind of encryption, or to trust one
    // certificate, is served by our own client, which does exactly that. A
    // token (OAuth) always goes the usual way.
    let custom = account.smtp_security != crate::model::ConnectionSecurity::Auto || !account.trusted_cert.is_empty();
    if custom && crate::auth::oauth_token(password).is_none() {
        return crate::smtp_client::send(account, password, raw, recipients, crate::smtp_client::Mechanism::Best).await;
    }
    // The login SMTP signs in with: its own, when the mailbox has one.
    let user = if account.smtp_login.is_empty() { account.login.as_str() } else { account.smtp_login.as_str() };

    // The envelope is separate from the headers on purpose: Bcc must reach the
    // server as a recipient and must not appear in the message anyone reads.
    let mut envelope = Message::empty().from(account.email.as_str()).body(raw);
    for rcpt in recipients {
        envelope = envelope.to(rcpt.as_str());
    }

    // 465 is implicit TLS; 587 is STARTTLS, which mail-send negotiates itself.
    let implicit_tls = account.smtp_port == 465;
    let builder = SmtpClientBuilder::new(account.smtp_host.as_str(), account.smtp_port)
        .map_err(|e| MailError::Network { message: e })?;
    let client = builder
        .implicit_tls(implicit_tls)
        // EHLO must be a valid domain. The default is the machine's own
        // hostname, and a Mac named "MacBook Air (Anna)" has a hostname that
        // Gmail and Outlook refuse outright with 501.
        .helo_host("localhost")
        .credentials(match crate::auth::oauth_token(password) {
            Some(token) => mail_send::Credentials::new_xoauth2(user, token),
            None => mail_send::Credentials::new(user, password),
        })
        .connect()
        .await;
    let mut client = match client {
        Ok(c) => c,
        // The server wants a sign-in that mail-send has not got — NTLM, on a
        // company's Exchange. A password is tried that way before giving up.
        Err(e @ (mail_send::Error::AuthenticationFailed(_) | mail_send::Error::UnsupportedAuthMechanism))
            if crate::auth::oauth_token(password).is_none() =>
        {
            let unsupported = matches!(e, mail_send::Error::UnsupportedAuthMechanism);
            // Exchange takes a password on 587; its 465, where it is open, is for other Exchange servers and
            // offers NTLM alone. Nothing has been handed over yet, so nothing is sent twice.
            let submission = match unsupported && account.smtp_port == 465 {
                true => Some(send_by_submission(account, 587, password, raw, recipients).await),
                false => None,
            };
            if let Some(Ok(())) = submission {
                return Ok(());
            }
            return match crate::smtp_client::send(account, password, raw, recipients, crate::smtp_client::Mechanism::Ntlm).await {
                Ok(()) => Ok(()),
                // A password refused where passwords are taken says more than any NTLM answer.
                Err(_) if matches!(submission, Some(Err(MailError::Auth { .. }))) => submission.unwrap_or(Ok(())),
                // The server named no mechanism we know: its NTLM answer is the
                // better explanation. Otherwise the first refusal stands.
                Err(ntlm) if unsupported => Err(ntlm),
                Err(MailError::Auth { .. }) => Err(classify(e)),
                Err(ntlm) => Err(ntlm),
            };
        }
        Err(e) => return Err(classify(e)),
    };

    client.send(envelope).await.map_err(classify)
}

/// The same mailbox through the port mail programs hand their letters in at, with STARTTLS.
pub(crate) async fn send_by_submission(account: &AccountConfig, port: u16, password: &str, raw: &[u8], recipients: &[String]) -> Result<(), MailError> {
    let mut other = account.clone();
    other.smtp_port = port;
    other.smtp_security = crate::model::ConnectionSecurity::StartTls;
    crate::smtp_client::send(&other, password, raw, recipients, crate::smtp_client::Mechanism::Best).await
}

/// Only the server refusing the credentials is worth its own message; the rest
/// the user can do nothing about except retry.
fn classify(e: mail_send::Error) -> MailError {
    match &e {
        mail_send::Error::AuthenticationFailed(_) | mail_send::Error::MissingCredentials => {
            MailError::Auth { message: e.to_string() }
        }
        mail_send::Error::Io(_) | mail_send::Error::Timeout => MailError::network(e),
        _ => MailError::protocol(e),
    }
}
