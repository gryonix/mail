//! "Send later" on a real JMAP server (Stalwart). Skipped unless one is named:
//!
//!     LATER_JMAP=http://127.0.0.1:18080 LATER_JMAP_USER=anna@gm.test:pw-anna-123 LATER_JMAP_TO=boris@gm.test:pw-boris-123 \
//!     cargo test --test later_jmap_live -- --nocapture

use std::time::{SystemTime, UNIX_EPOCH};

use gryonixmailcore::{AccountConfig, MailEngine, MailProtocol, MailboxRole, MessageSort, OutgoingMessage};

fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64
}

#[tokio::test(flavor = "multi_thread")]
async fn the_server_keeps_a_letter_until_its_time_and_gives_it_back() {
    let var = |k: &str| std::env::var(k).ok();
    let (Some(url), Some(user), Some(to)) = (var("LATER_JMAP"), var("LATER_JMAP_USER"), var("LATER_JMAP_TO")) else {
        eprintln!("LATER_JMAP not set; skipping");
        return;
    };
    let engine = MailEngine::new(":memory:".into()).unwrap();
    for (id, who) in [("a", &user), ("b", &to)] {
        let (login, password) = who.split_once(':').unwrap();
        let config = AccountConfig {
            id: id.into(), email: login.into(), display_name: "Anna".into(), login: login.into(),
            protocol: MailProtocol::Jmap, jmap_url: url.clone(), ..Default::default()
        };
        engine.add_account(config, password.into()).await.expect("add");
        engine.sync_mailboxes(id.into()).await.unwrap();
    }
    let letter = |subject: String| OutgoingMessage {
        to: vec![to.split_once(':').unwrap().0.into()], cc: vec![], bcc: vec![], subject, body_text: "hi".into(),
        attachments: vec![], in_reply_to: String::new(), references: String::new(), quote_plain: String::new(), quoted_html: String::new(),
        link_cards_html: String::new(), from: String::new(), from_once: false, from_name: String::new(), message_id: String::new(),
        sign: false,
        encrypt: false,
        sealed: None,
    };
    let here = |account: &'static str, role: MailboxRole, subject: String| {
        let engine = engine.clone();
        async move {
            let folder = engine.mailbox_for_role(account.into(), role).unwrap().unwrap();
            engine.sync_messages(account.into(), folder.clone(), 50).await.unwrap();
            engine.cached_messages(account.into(), folder, 50, 0, MessageSort::DateNewest).unwrap().iter().any(|h| h.subject == subject)
        }
    };
    let (kept, back) = (format!("later {}", now()), format!("taken back {}", now()));
    let at = now() + 12;
    let first = engine.send_later("a".into(), letter(kept.clone()), at).await.unwrap().expect("the server holds letters");
    let second = engine.send_later("a".into(), letter(back.clone()), at).await.unwrap().expect("the server holds letters");
    assert!(engine.cancel_later("a".into(), second).await.unwrap(), "still held");
    assert!(!here("a", MailboxRole::Sent, back.clone()).await, "taken back: not in Sent");
    tokio::time::sleep(std::time::Duration::from_secs(4)).await;
    assert!(!here("b", MailboxRole::Inbox, kept.clone()).await, "too early");
    let mut came = 0;
    while now() < at + 25 {
        if here("b", MailboxRole::Inbox, kept.clone()).await { came = now(); break; }
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    }
    assert!(came >= at, "came at {came}, was to go at {at}");
    eprintln!("came {} s after its time", came - at);
    assert!(here("a", MailboxRole::Sent, kept).await);
    assert!(!here("b", MailboxRole::Inbox, back).await, "the one taken back never comes");
    assert!(!engine.cancel_later("a".into(), first).await.unwrap(), "too late to take back");
    // Longer than the server holds: the app keeps it.
    assert!(engine.send_later("a".into(), letter("x".into()), now() + 400 * 86_400).await.unwrap().is_none());
}
