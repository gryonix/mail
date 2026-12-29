//! A letter from another address, and its copy in a mailbox that has no Sent folder yet. Skipped unless a
//! plain test server is named (GreenMail in a container):
//!
//!     SENDER_TEST=127.0.0.1:3143:3025 SENDER_TEST_USER=clara@example.org:test-clara cargo test --test sender_live -- --nocapture
//!
//! `SENDER_TEST_TLS=1`: a real server with its own certificate and TLS ports (Stalwart). `SENDER_TEST_FROM`: the
//! address to send from; one the server does not know shows that the envelope falls back to the mailbox's own.

use gryonixmailcore::{AccountConfig, CertificateService, ConnectionSecurity, MailEngine, MailboxRole, MessageSort, OutgoingMessage};

#[tokio::test(flavor = "multi_thread")]
async fn a_letter_from_another_address_leaves_its_copy_in_sent() {
    let (Ok(server), Ok(user)) = (std::env::var("SENDER_TEST"), std::env::var("SENDER_TEST_USER")) else {
        eprintln!("SENDER_TEST not set; skipping");
        return;
    };
    let server: Vec<&str> = server.split(':').collect();
    let (login, password) = user.split_once(':').unwrap();
    let engine = MailEngine::new(":memory:".into()).unwrap();
    let port = |i: usize| server[i].parse::<u16>().unwrap();
    let tls = std::env::var("SENDER_TEST_TLS").is_ok();
    let security = if tls { ConnectionSecurity::Tls } else { ConnectionSecurity::Plain };
    let from = std::env::var("SENDER_TEST_FROM").unwrap_or("live@example.org".into());
    let mut config = AccountConfig {
        id: "a".into(), email: login.into(), display_name: "Test".into(), login: login.into(),
        imap_host: server[0].into(), imap_port: port(1), imap_security: security,
        smtp_host: server[0].into(), smtp_port: port(2), smtp_security: security,
        ..Default::default()
    };
    if tls {
        config.trusted_cert = engine.server_certificate(config.clone(), CertificateService::Imap).await.unwrap().sha256;
    }
    engine.add_account(config, password.into()).await.expect("add");
    // Empty as a new mailbox is: nothing may depend on a letter being there.
    let to = std::env::var("SENDER_TEST_TO").unwrap_or(login.into());
    let subject = format!("sender {}", std::process::id());
    engine
        .send("a".into(), OutgoingMessage {
            to: vec![to.clone()], cc: vec![], bcc: vec![], subject: subject.clone(), body_text: "hi".into(), attachments: vec![],
            in_reply_to: String::new(), references: String::new(), quote_plain: String::new(), quoted_html: String::new(),
            link_cards_html: String::new(), from: from.clone(), from_once: true, from_name: "Live".into(), message_id: String::new(),
            sign: false,
            encrypt: false,
            sealed: None,
        })
        .await
        .expect("send");
    let sent = engine.mailbox_for_role("a".into(), MailboxRole::Sent).unwrap().expect("a Sent folder");
    let folders = if to == login { vec!["INBOX".to_string(), sent] } else { vec![sent] };
    for folder in folders {
        engine.sync_messages("a".into(), folder.clone(), 50).await.unwrap();
        let all = engine.cached_messages("a".into(), folder.clone(), 50, 0, MessageSort::DateNewest).unwrap();
        let letter = all.iter().find(|h| h.subject == subject).unwrap_or_else(|| panic!("not in {folder}"));
        assert_eq!(letter.from_addr, from, "{folder}");
    }
}
