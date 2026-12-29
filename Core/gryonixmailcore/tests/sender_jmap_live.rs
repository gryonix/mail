//! Letters from aliases through a real JMAP server (Stalwart). Skipped unless one is named:
//!
//!     SENDER_JMAP=http://127.0.0.1:18080 SENDER_JMAP_USER=anna@gm.test:pw-anna-123 SENDER_JMAP_TO=boris@gm.test:pw-boris-123 \
//!     SENDER_JMAP_FROM=shop@gm.test,unknown@gm.test cargo test --test sender_jmap_live -- --nocapture

use gryonixmailcore::{AccountConfig, MailEngine, MailProtocol, MailboxRole, MessageSort, OutgoingMessage};

#[tokio::test(flavor = "multi_thread")]
async fn a_letter_goes_out_from_an_alias_the_server_knows_and_from_one_it_does_not() {
    let var = |k: &str| std::env::var(k).ok();
    let (Some(url), Some(user), Some(to), Some(from)) = (var("SENDER_JMAP"), var("SENDER_JMAP_USER"), var("SENDER_JMAP_TO"), var("SENDER_JMAP_FROM")) else {
        eprintln!("SENDER_JMAP not set; skipping");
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
    let sent = engine.mailbox_for_role("a".into(), MailboxRole::Sent).unwrap().unwrap();
    let inbox = engine.mailbox_for_role("b".into(), MailboxRole::Inbox).unwrap().unwrap();
    for from in from.split(',') {
        let subject = format!("from {from} {}", std::process::id());
        engine
            .send("a".into(), OutgoingMessage {
                to: vec![to.split_once(':').unwrap().0.into()], cc: vec![], bcc: vec![], subject: subject.clone(), body_text: "hi".into(),
                attachments: vec![], in_reply_to: String::new(), references: String::new(), quote_plain: String::new(), quoted_html: String::new(),
                link_cards_html: String::new(), from: from.into(), from_once: true, from_name: "Shop".into(), message_id: String::new(),
                sign: false,
                encrypt: false,
                sealed: None,
            })
            .await
            .unwrap_or_else(|e| panic!("{from}: {e}"));
        for (account, folder) in [("a", &sent), ("b", &inbox)] {
            let mut found = None;
            for _ in 0..20 {
                engine.sync_messages(account.into(), folder.clone(), 50).await.unwrap();
                found = engine.cached_messages(account.into(), folder.clone(), 50, 0, MessageSort::DateNewest).unwrap().into_iter().find(|h| h.subject == subject);
                if found.is_some() { break; }
                tokio::time::sleep(std::time::Duration::from_millis(500)).await;
            }
            assert_eq!(found.unwrap_or_else(|| panic!("{from}: not in {account}/{folder}")).from_addr, from);
        }
        eprintln!("{from}: sent, delivered, filed");
    }
}
