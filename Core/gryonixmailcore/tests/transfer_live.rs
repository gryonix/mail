//! Moves mail between two real JMAP mailboxes and takes a move back. Skipped
//! unless a server is named:
//!
//!     TRANSFER_TEST_URL=http://localhost:18080 \
//!     TRANSFER_TEST_A=anna@gm.test:pw-anna-123 \
//!     TRANSFER_TEST_B=boris@gm.test:pw-boris-123 \
//!     cargo test --test transfer_live -- --nocapture

use gryonixmailcore::{
    AccountConfig, MailEngine, MailProtocol, MailboxRole, MessageSort, OutgoingMessage, TransferOutcome,
};

fn env(k: &str) -> Option<String> {
    std::env::var(k).ok().filter(|v| !v.is_empty())
}

fn config(id: &str, url: &str, login: &str) -> AccountConfig {
    AccountConfig {
        id: id.into(),
        email: login.into(),
        display_name: id.into(),
        imap_host: String::new(),
        imap_port: 0,
        smtp_host: String::new(),
        smtp_port: 0,
        login: login.into(),
        protocol: MailProtocol::Jmap,
        jmap_url: url.into(),
        ..Default::default()
    }
}

async fn find(engine: &MailEngine, account: &str, mailbox: &str, subject: &str) -> Option<gryonixmailcore::MessageHeader> {
    engine.sync_messages(account.into(), mailbox.into(), 100).await.unwrap();
    engine
        .cached_messages(account.into(), mailbox.into(), 100, 0, MessageSort::DateNewest)
        .unwrap()
        .into_iter()
        .find(|h| h.subject == subject)
}

#[tokio::test(flavor = "multi_thread")]
async fn mail_moves_between_two_mailboxes_and_back() {
    let (Some(url), Some(a), Some(b)) = (env("TRANSFER_TEST_URL"), env("TRANSFER_TEST_A"), env("TRANSFER_TEST_B")) else {
        eprintln!("TRANSFER_TEST_* not set; skipping");
        return;
    };
    let (a_login, a_pw) = a.split_once(':').unwrap();
    let (b_login, b_pw) = b.split_once(':').unwrap();

    let engine = MailEngine::new(":memory:".into()).unwrap();
    engine.add_account(config("a", &url, a_login), a_pw.into()).await.expect("add a");
    engine.add_account(config("b", &url, b_login), b_pw.into()).await.expect("add b");
    engine.sync_mailboxes("a".into()).await.unwrap();
    engine.sync_mailboxes("b".into()).await.unwrap();
    let a_drafts = engine.mailbox_for_role("a".into(), MailboxRole::Drafts).unwrap().unwrap();
    let a_trash = engine.mailbox_for_role("a".into(), MailboxRole::Trash).unwrap().unwrap();
    let b_drafts = engine.mailbox_for_role("b".into(), MailboxRole::Drafts).unwrap().unwrap();
    let b_sent = engine.mailbox_for_role("b".into(), MailboxRole::Sent).unwrap().unwrap();

    // A letter in A, flagged.
    let subject = format!("gryonix transfer {}", std::process::id());
    engine
        .save_draft(
            "a".into(),
            OutgoingMessage {
                to: vec!["someone@example.org".into()],
                cc: vec![],
                bcc: vec![],
                subject: subject.clone(),
                body_text: "Привет из ящика A, перенеси меня.".into(),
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
            },
        )
        .await
        .unwrap();
    let original = find(&engine, "a", &a_drafts, &subject).await.expect("the letter in A");
    engine.set_flagged("a".into(), a_drafts.clone(), original.uid, true).await.unwrap();

    // Copy to B: it arrives with its text, flag and Message-ID; A keeps it.
    let out = engine
        .transfer_message("a".into(), a_drafts.clone(), original.uid, "b".into(), b_drafts.clone(), false)
        .await
        .unwrap();
    assert_eq!(out, TransferOutcome::Copied);
    let copy = find(&engine, "b", &b_drafts, &subject).await.expect("the copy in B");
    assert_eq!(copy.message_id, original.message_id, "the message is the same message");
    assert!(copy.flagged, "the flag went along");
    let body = engine.message_body("b".into(), b_drafts.clone(), copy.uid).await.unwrap();
    assert!(body.text.unwrap_or_default().contains("перенеси меня"));
    assert!(find(&engine, "a", &a_drafts, &subject).await.is_some(), "a copy leaves the original");

    // Again: nothing is added.
    let again = engine
        .transfer_message("a".into(), a_drafts.clone(), original.uid, "b".into(), b_drafts.clone(), false)
        .await
        .unwrap();
    assert_eq!(again, TransferOutcome::AlreadyThere);
    let n = engine
        .cached_messages("b".into(), b_drafts.clone(), 100, 0, MessageSort::DateNewest)
        .unwrap()
        .iter()
        .filter(|h| h.subject == subject)
        .count();
    assert_eq!(n, 1);

    // Move to another folder of B: the original goes to A's Trash.
    let moved = engine
        .transfer_message("a".into(), a_drafts.clone(), original.uid, "b".into(), b_sent.clone(), true)
        .await
        .unwrap();
    assert_eq!(moved, TransferOutcome::Copied);
    assert!(find(&engine, "b", &b_sent, &subject).await.is_some());
    assert!(find(&engine, "a", &a_drafts, &subject).await.is_none(), "gone from where it was");
    assert!(find(&engine, "a", &a_trash, &subject).await.is_some(), "in Trash, recoverable");

    // Undo the delete: back where it was.
    engine
        .restore_message("a".into(), a_trash.clone(), original.message_id.clone(), a_drafts.clone())
        .await
        .unwrap();
    assert!(find(&engine, "a", &a_drafts, &subject).await.is_some(), "undone");
    assert!(find(&engine, "a", &a_trash, &subject).await.is_none());

    // Undo of something that is not there says so.
    assert!(engine
        .restore_message("a".into(), a_trash.clone(), "<nothing@nowhere>".into(), a_drafts.clone())
        .await
        .is_err());

    // A folder the other mailbox does not have: made, then used.
    let folder = format!("Imported {}", std::process::id());
    let made = engine.create_mailbox("b".into(), folder.clone()).await.expect("create folder");
    assert_eq!(made.display_name, folder);
    let again = engine.create_mailbox("b".into(), folder.to_lowercase()).await.unwrap();
    assert_eq!(again.name, made.name, "a second ask finds the first");
    engine
        .transfer_message("a".into(), a_drafts.clone(), original.uid, "b".into(), made.name.clone(), false)
        .await
        .unwrap();
    assert!(find(&engine, "b", &made.name, &subject).await.is_some(), "the letter is in the new folder");
    // Slashes cannot be part of a name.
    let odd = engine.create_mailbox("b".into(), format!("a/b {}", std::process::id())).await.unwrap();
    assert!(!odd.display_name.contains('/'));
    assert!(engine.create_mailbox("b".into(), "  ".into()).await.is_err());

    // Clean up.
    for (acc, mb) in [("a", &a_drafts), ("b", &b_drafts), ("b", &b_sent), ("b", &made.name)] {
        if let Some(h) = find(&engine, acc, mb, &subject).await {
            engine.delete_message(acc.into(), mb.clone(), h.uid).await.unwrap();
        }
    }
    for acc in ["a", "b"] {
        let trash = engine.mailbox_for_role(acc.into(), MailboxRole::Trash).unwrap().unwrap();
        if let Some(h) = find(&engine, acc, &trash, &subject).await {
            engine.delete_message(acc.into(), trash.clone(), h.uid).await.unwrap();
        }
    }
}
