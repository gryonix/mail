//! Runs against a real JMAP server; skipped unless `JMAP_TEST_URL` is set.
//!
//!     JMAP_TEST_URL=http://localhost:8080 JMAP_TEST_LOGIN=admin \
//!     JMAP_TEST_PASSWORD=... cargo test --test jmap_live -- --nocapture

use gryonixmailcore::{AccountConfig, MailEngine, MailProtocol, MailboxRole, OutgoingMessage};

fn env(k: &str) -> Option<String> {
    std::env::var(k).ok().filter(|v| !v.is_empty())
}

#[tokio::test(flavor = "multi_thread")]
async fn a_jmap_account_reads_writes_and_cleans_up() {
    let Some(url) = env("JMAP_TEST_URL") else {
        eprintln!("JMAP_TEST_URL not set; skipping");
        return;
    };
    let login = env("JMAP_TEST_LOGIN").unwrap_or_default();
    let password = env("JMAP_TEST_PASSWORD").unwrap();
    let email = env("JMAP_TEST_EMAIL").unwrap_or_else(|| "admin@example.org".into());

    let engine = MailEngine::new(":memory:".into()).unwrap();
    let config = AccountConfig {
        id: "j".into(),
        email: email.clone(),
        display_name: "Live".into(),
        imap_host: String::new(),
        imap_port: 0,
        smtp_host: String::new(),
        smtp_port: 0,
        login,
        protocol: MailProtocol::Jmap,
        jmap_url: url,
        ..Default::default()
    };
    engine.add_account(config, password).await.expect("add_account");

    let boxes = engine.sync_mailboxes("j".into()).await.expect("mailboxes");
    for b in &boxes {
        eprintln!("folder {:?} role {:?} total {}", b.name, b.role, b.total);
    }
    let drafts = engine
        .mailbox_for_role("j".into(), MailboxRole::Drafts)
        .unwrap()
        .expect("a Drafts folder");

    // File a draft: Email/import through the blob upload.
    let subject = format!("gryonix live test {}", std::process::id());
    let msg = OutgoingMessage {
        to: vec!["someone@example.org".into()],
        cc: vec![],
        bcc: vec![],
        subject: subject.clone(),
        body_text: "Привет, это проверка JMAP.".into(),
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
    };
    engine.save_draft("j".into(), msg).await.expect("save_draft");

    let n = engine.sync_messages("j".into(), drafts.clone(), 50).await.expect("sync");
    assert!(n >= 1);
    let list = engine.cached_messages("j".into(), drafts.clone(), 50, 0, gryonixmailcore::MessageSort::DateNewest).unwrap();
    let ours = list.iter().find(|h| h.subject == subject).expect("our draft in the list");
    eprintln!("header: {:?}", ours);

    let body = engine.message_body("j".into(), drafts.clone(), ours.uid).await.expect("body");
    assert!(body.text.unwrap_or_default().contains("Привет"));

    engine.set_flagged("j".into(), drafts.clone(), ours.uid, true).await.expect("flag");
    engine.set_seen("j".into(), drafts.clone(), ours.uid, false).await.expect("unseen");
    engine.sync_messages("j".into(), drafts.clone(), 50).await.unwrap();
    let again = engine.cached_messages("j".into(), drafts.clone(), 50, 0, gryonixmailcore::MessageSort::DateNewest).unwrap();
    let ours = again.iter().find(|h| h.subject == subject).unwrap();
    assert!(ours.flagged && !ours.seen, "flags came back from the server");

    // Backfill past the end answers zero.
    assert_eq!(engine.load_older_messages("j".into(), drafts.clone(), 50).await.unwrap(), 0);

    // Delete: Trash if there is one, else gone. Either way it leaves Drafts.
    engine.delete_message("j".into(), drafts.clone(), ours.uid).await.expect("delete");
    engine.sync_messages("j".into(), drafts.clone(), 50).await.unwrap();
    let after = engine.cached_messages("j".into(), drafts.clone(), 50, 0, gryonixmailcore::MessageSort::DateNewest).unwrap();
    assert!(after.iter().all(|h| h.subject != subject));

    // Clean up the Trash copy, if any.
    if let Some(trash) = engine.mailbox_for_role("j".into(), MailboxRole::Trash).unwrap() {
        engine.sync_messages("j".into(), trash.clone(), 50).await.unwrap();
        for h in engine.cached_messages("j".into(), trash.clone(), 50, 0, gryonixmailcore::MessageSort::DateNewest).unwrap() {
            if h.subject == subject {
                engine.delete_message("j".into(), trash.clone(), h.uid).await.unwrap();
            }
        }
    }

    if std::env::var("JMAP_TEST_SEND").is_err() {
        incremental_changes(&engine, &drafts_name()).await;
        return;
    }
    // Send: submission through the same connection, copy lands in Sent.
    let sent_subject = format!("gryonix live send {}", std::process::id());
    let out = OutgoingMessage {
        to: vec![email.clone()],
        cc: vec![],
        bcc: vec![],
        subject: sent_subject.clone(),
        body_text: "sent over JMAP".into(),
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
    };
    engine.send("j".into(), out).await.expect("send");
    let sent = engine.mailbox_for_role("j".into(), MailboxRole::Sent).unwrap().unwrap();
    engine.sync_messages("j".into(), sent.clone(), 50).await.unwrap();
    let in_sent = engine.cached_messages("j".into(), sent.clone(), 50, 0, gryonixmailcore::MessageSort::DateNewest).unwrap();
    let copy = in_sent.iter().find(|h| h.subject == sent_subject).expect("copy in Sent");
    assert!(!copy.from_addr.is_empty());
    engine.delete_message("j".into(), sent.clone(), copy.uid).await.unwrap();

    // Push: a watch with nothing happening times out as "no change".
    let quiet = engine.watch_mailbox("j".into(), sent, 10).await.expect("watch");
    assert!(!quiet);
}

fn drafts_name() -> String {
    "Drafts".into()
}

/// A second sync of an already-synced folder must be answered by
/// `Email/changes`: one new draft arrives as exactly one new row, and a
/// deleted one leaves.
async fn incremental_changes(engine: &MailEngine, drafts: &str) {
    // Two drafts first, synced in full, so the next sync has a state to start
    // from and something already cached to not re-report.
    for n in 0..2 {
        let seed = OutgoingMessage {
            to: vec!["x@example.org".into()],
            cc: vec![],
            bcc: vec![],
            subject: format!("seed {n} {}", std::process::id()),
            body_text: "seed".into(),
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
        };
        engine.save_draft("j".into(), seed).await.unwrap();
    }
    engine.sync_messages("j".into(), drafts.into(), 50).await.unwrap();
    let before = engine.cached_message_count("j".into(), drafts.into()).unwrap();
    assert!(before >= 2);
    let subject = format!("incremental {}", std::process::id());
    let msg = OutgoingMessage {
        to: vec!["x@example.org".into()],
        cc: vec![],
        bcc: vec![],
        subject: subject.clone(),
        body_text: "second".into(),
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
    };
    engine.save_draft("j".into(), msg).await.unwrap();
    let gained = engine.sync_messages("j".into(), drafts.into(), 50).await.unwrap();
    assert_eq!(gained, 1, "only the new message is reported");
    assert_eq!(engine.cached_message_count("j".into(), drafts.into()).unwrap(), before + 1);

    let rows = engine
        .cached_messages("j".into(), drafts.into(), 50, 0, gryonixmailcore::MessageSort::DateNewest)
        .unwrap();
    let ours = rows.iter().find(|h| h.subject == subject).expect("new draft cached");
    engine.delete_message("j".into(), drafts.into(), ours.uid).await.unwrap();
    // The delete moved it to Trash locally; the next sync must agree.
    engine.sync_messages("j".into(), drafts.into(), 50).await.unwrap();
    assert_eq!(engine.cached_message_count("j".into(), drafts.into()).unwrap(), before);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_signature_is_kept_on_the_servers_identity() {
    let Some(url) = env("JMAP_TEST_URL") else {
        eprintln!("JMAP_TEST_URL not set; skipping");
        return;
    };
    let login = env("JMAP_TEST_LOGIN").unwrap_or_default();
    let password = env("JMAP_TEST_PASSWORD").unwrap();
    let email = env("JMAP_TEST_EMAIL").unwrap_or_else(|| "admin@example.org".into());
    let engine = MailEngine::new(":memory:".into()).unwrap();
    let config = AccountConfig {
        id: "sig".into(), email, display_name: "Live".into(), login, protocol: MailProtocol::Jmap, jmap_url: url,
        ..Default::default()
    };
    engine.add_account(config, password).await.expect("add_account");
    let before = engine.server_signature("sig".into()).await.expect("read");
    let text = format!("Best regards,\ngryonix test {}", std::process::id());
    engine.set_server_signature("sig".into(), text.clone()).await.expect("write");
    assert_eq!(engine.server_signature("sig".into()).await.unwrap().as_deref(), Some(text.as_str()));
    // Put back what was there.
    engine.set_server_signature("sig".into(), before.unwrap_or_default()).await.expect("restore");
}
