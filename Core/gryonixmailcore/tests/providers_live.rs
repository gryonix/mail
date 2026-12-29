//! Reaches the real public servers with a made-up login, to prove the TLS and
//! STARTTLS paths get as far as the server saying "no" to the credentials.
//! No real account is involved. Opt in: `PROVIDERS_LIVE=1 cargo test --test providers_live -- --nocapture`

use gryonixmailcore::{suggest_account, MailEngine, MailError, OutgoingMessage};

fn msg() -> OutgoingMessage {
    OutgoingMessage {
        to: vec!["nobody@example.org".into()],
        cc: vec![],
        bcc: vec![],
        subject: "x".into(),
        body_text: "x".into(),
        attachments: vec![],
        in_reply_to: String::new(),
        references: String::new(),
        quote_plain: String::new(),
        quoted_html: String::new(),
        link_cards_html: String::new(),
        from: String::new(), from_once: false, from_name: String::new(), message_id: String::new(),
        sign: false,
        encrypt: false,
        sealed: None,
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn each_provider_answers_with_a_credential_refusal() {
    if std::env::var("PROVIDERS_LIVE").is_err() {
        return;
    }
    for domain in ["gmail.com", "icloud.com", "outlook.com", "yahoo.com", "fastmail.com", "gmx.net", "aol.com"] {
        let email = format!("gryonix.nonexistent.probe@{domain}");
        let config = suggest_account(email.clone(), "p".into());
        let engine = MailEngine::new(":memory:".into()).unwrap();

        let imap = engine.verify_account(config.clone(), "not-a-password".into()).await;
        eprintln!("{domain:12} imap {}:{} -> {imap:?}", config.imap_host, config.imap_port);
        if matches!(imap, Err(MailError::Network { .. })) {
            // Not this code's fault: DNS or the network blocks the provider.
            eprintln!("{domain}: unreachable from here, skipped");
            continue;
        }
        assert!(
            matches!(imap, Err(MailError::Auth { .. }) | Err(MailError::Protocol { .. })),
            "{domain}: imap did not reach authentication: {imap:?}"
        );

        engine.store_account_for_test(config.clone()).unwrap();
        engine.unlock("p".into(), "not-a-password".into());
        let smtp = engine.send("p".into(), msg()).await;
        eprintln!("{domain:12} smtp {}:{} -> {smtp:?}", config.smtp_host, config.smtp_port);
        assert!(
            matches!(smtp, Err(MailError::Auth { .. }) | Err(MailError::Protocol { .. })),
            "{domain}: smtp did not reach authentication: {smtp:?}"
        );
    }
}
