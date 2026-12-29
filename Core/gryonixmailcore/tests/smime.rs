//! A letter that came encrypted, once the app has opened it, and one that is to go out encrypted.
use gryonixmailcore::*;

fn header() -> MessageHeader {
    MessageHeader {
        account_id: "a".into(), mailbox: "INBOX".into(), uid: 7, subject: "Plans".into(), from_name: "Ben".into(), from_addr: "ben@demo.test".into(),
        to_addrs: "anna@demo.test".into(), cc_addrs: String::new(), reply_to: String::new(), message_id: "<1@demo.test>".into(), in_reply_to: String::new(),
        references: String::new(), date_unix: 1_780_000_000, seen: false, flagged: false, has_attachments: false, preview: String::new(), size: 10,
    }
}

fn account() -> AccountConfig {
    AccountConfig {
        id: "a".into(), email: "anna@demo.test".into(), display_name: "Anna".into(), imap_host: "127.0.0.1".into(), imap_port: 1, smtp_host: "127.0.0.1".into(), smtp_port: 1,
        login: String::new(), protocol: MailProtocol::Imap, jmap_url: String::new(), imap_security: ConnectionSecurity::Tls, smtp_security: ConnectionSecurity::Tls, smtp_login: String::new(),
        trusted_cert: String::new(), use_calendar: false, calendar_server: String::new(), calendar_login: String::new(), aliases: vec![], use_reminders: false, use_mail: true,
    }
}

#[tokio::test]
async fn what_came_encrypted_stays_in_memory_and_is_answered_encrypted() {
    let e = MailEngine::new(":memory:".into()).unwrap();
    e.store_account_for_test(account()).unwrap();
    e.store_headers_for_test(&[header()]).unwrap();
    let shut = MessageBody { uid: 7, html: None, text: Some(String::new()), attachments: vec![] };
    e.store_body_for_test("a", "INBOX", &shut, "").unwrap();
    let key = || ("a".to_string(), "INBOX".to_string(), 7);

    let (a, m, u) = key();
    assert!(!e.reply_draft(a, m, u, ReplyMode::Reply).await.unwrap().encrypt);
    let (a, m, u) = key();
    let inside = b"Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nThe secret plan\r\n--b\r\nContent-Type: text/plain; name=a.txt\r\nContent-Disposition: attachment; filename=a.txt\r\n\r\nfile\r\n--b--\r\n";
    let body = e.open_letter(a, m, u, inside.to_vec(), true);
    assert_eq!(body.text.as_deref().map(str::trim), Some("The secret plan"));
    let (a, m, u) = key();
    assert_eq!(e.attachment_data(a, m, u, 0).await.unwrap(), b"file");

    // The disk knows nothing of it, a translation neither.
    let (a, m, u) = key();
    assert_eq!(e.cached_plain_text(a, m, u, 1000).unwrap().unwrap_or_default().trim(), "");
    let (a, m, u) = key();
    e.save_translation(a, m, u, "de".into(), "x".into(), "Der geheime Plan".into()).unwrap();
    let (a, m, u) = key();
    assert!(e.cached_translation(a, m, u, "de".into()).unwrap().is_none());
    assert!(e.search("a".into(), "secret".into(), 10).unwrap().is_empty());

    let (a, m, u) = key();
    let draft = e.reply_draft(a, m, u, ReplyMode::Reply).await.unwrap();
    assert!(draft.encrypt && draft.body_text.contains("> The secret plan"));
    // Not sealed: refused before anything is spoken to.
    let refused = e.save_draft("a".into(), draft.clone()).await.unwrap_err().to_string();
    assert!(refused.contains("to be encrypted"), "{refused}");
    let part = e.part_to_seal("a".into(), draft).unwrap();
    assert!(part.starts_with(b"Content-Type:") && !String::from_utf8_lossy(&part).contains("Subject:"));

    e.close_letters();
    let (a, m, u) = key();
    assert_eq!(e.message_body(a, m, u).await.unwrap().text.as_deref(), Some(""));
}
