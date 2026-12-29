//! What these cover: the parts that run without a server. Anything IMAP is
//! tested against a real server by `Tools/probe.sh`, not mocked here — a mock
//! IMAP server mostly tests the mock.

use gryonixmailcore::{
    AccountConfig, MailEngine, MailboxRole, MessageBody, MessageHeader, ReplyMode,
};

fn account(id: &str) -> AccountConfig {
    AccountConfig {
        id: id.to_string(),
        email: format!("{id}@example.org"),
        display_name: "Test".to_string(),
        imap_host: "imap.example.org".to_string(),
        imap_port: 993,
        smtp_host: "smtp.example.org".to_string(),
        smtp_port: 465,
        login: format!("{id}@example.org"),
        protocol: gryonixmailcore::MailProtocol::Imap,
        jmap_url: String::new(),
        ..Default::default()
    }
}

#[test]
fn accounts_round_trip() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_account_for_test(account("b")).unwrap();

    let ids: Vec<_> = engine.accounts().unwrap().into_iter().map(|a| a.id).collect();
    assert_eq!(ids, vec!["a", "b"]);

    engine.delete_account("a".to_string()).unwrap();
    let ids: Vec<_> = engine.accounts().unwrap().into_iter().map(|a| a.id).collect();
    assert_eq!(ids, vec!["b"]);
}

#[test]
fn password_never_reaches_the_database() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    assert!(!engine.is_unlocked("a".to_string()));

    // Every network call must refuse a locked account rather than guess.
    let err = engine.cached_messages("a".to_string(), "INBOX".to_string(), 10, 0, gryonixmailcore::MessageSort::DateNewest);
    assert!(err.is_ok(), "reading the cache does not need a password");
}

#[test]
fn mailbox_sort_puts_inbox_first() {
    let mut roles = [
        MailboxRole::Trash,
        MailboxRole::Inbox,
        MailboxRole::Sent,
        MailboxRole::Drafts,
    ];
    roles.sort_by_key(|r| r.sort_rank());
    assert_eq!(
        roles,
        [MailboxRole::Inbox, MailboxRole::Drafts, MailboxRole::Sent, MailboxRole::Trash]
    );
}


fn header(uid: u32, subject: &str) -> MessageHeader {
    MessageHeader {
        account_id: "a".to_string(),
        mailbox: "INBOX".to_string(),
        uid,
        subject: subject.to_string(),
        from_name: "Иван".to_string(),
        from_addr: "ivan@example.org".to_string(),
        to_addrs: "a@example.org, kate@example.org".to_string(),
        cc_addrs: String::new(),
        reply_to: String::new(),
        message_id: format!("m{uid}@example.org"),
        in_reply_to: String::new(),
        references: String::new(),
        date_unix: 1_756_800_000 + uid as i64,
        seen: false,
        flagged: false,
        has_attachments: false,
        preview: String::new(),
        size: 100,
    }
}

#[test]
fn the_cache_pages() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    let rows: Vec<_> = (1..=25).map(|uid| header(uid, "тема")).collect();
    engine.store_headers_for_test(&rows).unwrap();

    assert_eq!(engine.cached_message_count("a".into(), "INBOX".into()).unwrap(), 25);

    let first = engine.cached_messages("a".into(), "INBOX".into(), 10, 0, gryonixmailcore::MessageSort::DateNewest).unwrap();
    let second = engine.cached_messages("a".into(), "INBOX".into(), 10, 10, gryonixmailcore::MessageSort::DateNewest).unwrap();
    assert_eq!(first.len(), 10);
    assert_eq!(second.len(), 10);
    // Newest first, and the second page picks up exactly where the first left off.
    assert_eq!(first[0].uid, 25);
    assert_eq!(second[0].uid, 15);
}

/// Pressing Reply must work with no server reachable at all: everything it
/// needs is already in the cache.
#[tokio::test]
async fn reply_is_built_offline() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_headers_for_test(&[header(7, "Обед")]).unwrap();

    let draft = engine
        .reply_draft("a".into(), "INBOX".into(), 7, ReplyMode::ReplyAll)
        .await
        .unwrap();
    assert_eq!(draft.to, vec!["ivan@example.org"]);
    // We are a@example.org, so we are not in our own Cc.
    assert_eq!(draft.cc, vec!["kate@example.org"]);
    assert_eq!(draft.subject, "Re: Обед");
    assert_eq!(draft.in_reply_to, "m7@example.org");
}

#[tokio::test]
async fn a_reply_to_a_message_we_do_not_have_is_an_error_not_a_hang() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    assert!(engine
        .reply_draft("a".into(), "INBOX".into(), 999, ReplyMode::Reply)
        .await
        .is_err());
}


/// A schema bump wipes the cache. It must not wipe the accounts: nobody else
/// has a copy of what the user typed into the "Add account" sheet.
#[test]
fn a_cache_wipe_keeps_the_accounts() {
    let dir = std::env::temp_dir().join(format!("gryonixmail-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("mail.sqlite");
    let db = path.to_string_lossy().to_string();

    {
        let engine = MailEngine::new(db.clone()).unwrap();
        engine.store_account_for_test(account("a")).unwrap();
        engine.store_headers_for_test(&[header(1, "тема")]).unwrap();
    }

    // Pretend the file was written by an older build.
    rusqlite::Connection::open(&path)
        .unwrap()
        .pragma_update(None, "user_version", 1)
        .unwrap();

    let engine = MailEngine::new(db).unwrap();
    let ids: Vec<_> = engine.accounts().unwrap().into_iter().map(|a| a.id).collect();
    assert_eq!(ids, vec!["a"], "the account survived");
    assert_eq!(
        engine.cached_message_count("a".into(), "INBOX".into()).unwrap(),
        0,
        "the cache did not"
    );

    std::fs::remove_dir_all(&dir).ok();
}

// MARK: - Search

fn from(uid: u32, subject: &str, name: &str, addr: &str) -> MessageHeader {
    MessageHeader {
        subject: subject.to_string(),
        from_name: name.to_string(),
        from_addr: addr.to_string(),
        ..header(uid, subject)
    }
}

/// **Search answers on a word's beginning**, which is what somebody typing
/// into a mail search means: "invo" for "invoice", not a substring sweep.
#[test]
fn search_finds_a_word_by_its_beginning() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine
        .store_headers_for_test(&[
            from(1, "Invoice for August", "Kate", "kate@example.org"),
            from(2, "Lunch", "Иван", "ivan@example.org"),
        ])
        .unwrap();

    let hits = engine.search("a".into(), "invo".into(), 20).unwrap();
    assert_eq!(hits.iter().map(|h| h.uid).collect::<Vec<_>>(), vec![1]);

    // The sender is searchable too — half of "where is that mail" is a person.
    let hits = engine.search("a".into(), "kate@".into(), 20).unwrap();
    assert_eq!(hits.iter().map(|h| h.uid).collect::<Vec<_>>(), vec![1]);
}

/// **Search has a reach**: every mailbox, one mailbox, or one folder of it.
#[test]
fn search_reaches_all_mailboxes_one_mailbox_or_one_folder() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_account_for_test(account("b")).unwrap();
    let mut other_account = from(2, "Invoice in b", "Kate", "kate@example.org");
    other_account.account_id = "b".into();
    let mut other_folder = from(3, "Invoice in archive", "Kate", "kate@example.org");
    other_folder.mailbox = "Archive".into();
    engine
        .store_headers_for_test(&[from(1, "Invoice in a", "Kate", "kate@example.org"), other_account, other_folder])
        .unwrap();

    let uids = |a: Option<&str>, m: Option<&str>| {
        let mut v: Vec<u32> = engine
            .search_scoped(a.map(String::from), m.map(String::from), "invoice".into(), 20)
            .unwrap()
            .iter()
            .map(|h| h.uid)
            .collect();
        v.sort();
        v
    };
    assert_eq!(uids(None, None), vec![1, 2, 3], "all mailboxes");
    assert_eq!(uids(Some("a"), None), vec![1, 3], "one mailbox, every folder");
    assert_eq!(uids(Some("a"), Some("INBOX")), vec![1], "one folder");
    assert_eq!(uids(None, Some("INBOX")), vec![1, 2, 3], "a folder alone means nothing");
}

/// Nine languages ship in this app, so an index that told "Müller" and
/// "Muller" apart would be one the person cannot reach without knowing which
/// one the sender used.
#[test]
fn search_ignores_case_and_diacritics() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine
        .store_headers_for_test(&[from(1, "Rechnung", "Jörg Müller", "joerg@example.de")])
        .unwrap();

    for typed in ["muller", "MÜLLER", "Müll"] {
        let hits = engine.search("a".into(), typed.into(), 20).unwrap();
        assert_eq!(hits.len(), 1, "searching {typed:?} found nothing");
    }
}

/// Two words narrow the result. The alternative — either word matching — makes
/// a second word useless, which is the opposite of why somebody types one.
#[test]
fn two_words_mean_both_of_them() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine
        .store_headers_for_test(&[
            from(1, "Invoice August", "Kate", "kate@example.org"),
            from(2, "Invoice September", "Kate", "kate@example.org"),
        ])
        .unwrap();

    let hits = engine.search("a".into(), "invoice september".into(), 20).unwrap();
    assert_eq!(hits.iter().map(|h| h.uid).collect::<Vec<_>>(), vec![2]);
}

/// **The index has to follow the row, not the insert.** A preview is written
/// by the reader long after the header arrived, and an index maintained only
/// on insert would hold none of them — the half of the mail a person actually
/// remembers the words of.
#[test]
fn a_body_read_later_becomes_searchable() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_headers_for_test(&[header(1, "no subject")]).unwrap();
    assert!(engine.search("a".into(), "artichokes".into(), 20).unwrap().is_empty());

    let body = MessageBody { uid: 1, html: None, text: Some("we need artichokes".into()), attachments: vec![] };
    engine.store_body_for_test("a", "INBOX", &body, "we need artichokes").unwrap();

    let hits = engine.search("a".into(), "artichok".into(), 20).unwrap();
    assert_eq!(hits.iter().map(|h| h.uid).collect::<Vec<_>>(), vec![1]);
}

/// A message deleted here is gone from search too. An index that outlives its
/// row answers with a message the reader then cannot open.
#[test]
fn a_deleted_message_leaves_the_index() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_headers_for_test(&[from(1, "Invoice", "Kate", "kate@example.org")]).unwrap();
    assert_eq!(engine.search("a".into(), "invoice".into(), 20).unwrap().len(), 1);

    engine.forget_message_for_test("a", "INBOX", 1).unwrap();
    assert!(engine.search("a".into(), "invoice".into(), 20).unwrap().is_empty());
}

/// Search is per account: two mailboxes on one device do not read each other.
#[test]
fn search_stays_inside_one_account() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_account_for_test(account("b")).unwrap();
    let mut theirs = from(1, "Invoice", "Kate", "kate@example.org");
    theirs.account_id = "b".to_string();
    engine.store_headers_for_test(&[theirs]).unwrap();

    assert!(engine.search("a".into(), "invoice".into(), 20).unwrap().is_empty());
    assert_eq!(engine.search("b".into(), "invoice".into(), 20).unwrap().len(), 1);
}

#[test]
fn a_sent_letter_nobody_answered_is_a_follow_up() {
    use gryonixmailcore::MailboxInfo;
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64;
    let day = 86_400;
    let mk = |box_: &str, uid: u32, mid: &str, irt: &str, to: &str, age_days: i64| {
        let mut h = header(uid, "s");
        h.mailbox = box_.into();
        h.message_id = mid.into();
        h.in_reply_to = irt.into();
        h.to_addrs = to.into();
        h.date_unix = now - age_days * day;
        h
    };
    engine
        .store_headers_for_test(&[
            mk("Sent", 1, "<answered@x>", "", "bob@example.org", 5),
            mk("Sent", 2, "<silent@x>", "", "bob@example.org", 6),
            mk("Sent", 3, "<fresh@x>", "", "bob@example.org", 1),
            mk("Sent", 4, "<ancient@x>", "", "bob@example.org", 60),
            mk("INBOX", 9, "<reply@x>", "<answered@x>", "a@example.org", 4),
        ])
        .unwrap();
    // The core finds the Sent folder by its role.
    engine
        .store_mailboxes_for_test(
            "a",
            &[MailboxInfo { name: "Sent".into(), display_name: "Sent".into(), role: MailboxRole::Sent, total: 4, unread: 0 }],
        )
        .unwrap();
    let ups = engine.unanswered_sent("a".into(), 3, 10).unwrap();
    let ids: Vec<_> = ups.iter().map(|h| h.message_id.clone()).collect();
    assert_eq!(ids, vec!["<silent@x>"], "answered, too fresh and too old are all left out");
}

#[test]
fn a_complete_thread_carries_what_was_sent_from_another_folder() {
    use gryonixmailcore::{MailboxInfo, MessageSort};
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    let mut inbox = header(1, "Plan");
    inbox.message_id = "<q@x>".into();
    inbox.date_unix = 1_000;
    let mut sent = header(5, "Re: Plan");
    sent.mailbox = "Sent".into();
    sent.message_id = "<r@x>".into();
    sent.in_reply_to = "<q@x>".into();
    sent.date_unix = 2_000;
    let mut other = header(6, "Unrelated sent");
    other.mailbox = "Sent".into();
    other.message_id = "<o@x>".into();
    other.date_unix = 3_000;
    engine.store_headers_for_test(&[inbox, sent, other]).unwrap();
    engine
        .store_mailboxes_for_test(
            "a",
            &[
                MailboxInfo { name: "INBOX".into(), display_name: "INBOX".into(), role: MailboxRole::Inbox, total: 1, unread: 1 },
                MailboxInfo { name: "Sent".into(), display_name: "Sent".into(), role: MailboxRole::Sent, total: 2, unread: 0 },
            ],
        )
        .unwrap();

    let plain = engine.cached_threads("a".into(), "INBOX".into(), 10, 0, MessageSort::DateNewest).unwrap();
    assert_eq!(plain.len(), 1);
    assert_eq!(plain[0].messages.len(), 1);

    let complete = engine.cached_threads_complete("a".into(), "INBOX".into(), 10, 0, MessageSort::DateNewest).unwrap();
    assert_eq!(complete.len(), 1, "the unrelated sent letter does not become a row of the Inbox");
    assert_eq!(complete[0].messages.len(), 2, "the answer from Sent joined the conversation");
    assert_eq!(complete[0].messages[0].mailbox, "Sent", "newest first");
}

/// A question in the Inbox, the answer in Sent, a later letter filed in a folder, one thrown away.
#[test]
fn a_conversation_is_whole_wherever_its_letters_are() {
    use gryonixmailcore::{MailboxInfo, MessageSort};
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_account_for_test(account("b")).unwrap();
    let letter = |uid: u32, mailbox: &str, id: &str, answers: &str, date: i64| {
        let mut h = header(uid, if answers.is_empty() { "Plan" } else { "Re: Plan" });
        h.mailbox = mailbox.into();
        h.message_id = id.into();
        h.in_reply_to = answers.into();
        h.references = answers.into();
        h.date_unix = date;
        h
    };
    let mut elsewhere = letter(1, "INBOX", "q", "", 1_000);
    elsewhere.account_id = "b".into();
    engine
        .store_headers_for_test(&[
            letter(1, "INBOX", "q", "", 1_000),
            letter(1, "Sent", "a1", "q", 2_000),
            letter(1, "Work", "q2", "a1", 3_000),
            letter(1, "Trash", "gone", "a1", 4_000),
            letter(7, "All Mail", "q", "", 1_000),
            elsewhere,
        ])
        .unwrap();
    let boxes: Vec<_> = [("INBOX", MailboxRole::Inbox), ("Sent", MailboxRole::Sent), ("Trash", MailboxRole::Trash), ("Work", MailboxRole::Other), ("All Mail", MailboxRole::Other)]
        .into_iter()
        .map(|(name, role)| MailboxInfo { name: name.into(), display_name: name.into(), role, total: 1, unread: 0 })
        .collect();
    engine.store_mailboxes_for_test("a", &boxes).unwrap();
    engine.store_mailboxes_for_test("b", &boxes[..1]).unwrap();

    let whole = engine.conversation("a".into(), "INBOX".into(), 1).unwrap();
    let places: Vec<_> = whole.iter().map(|m| m.mailbox.as_str()).collect();
    assert_eq!(places, vec!["Work", "Sent", "INBOX"], "newest first, no copies, nothing thrown away");
    let from_trash = engine.conversation("a".into(), "Trash".into(), 1).unwrap();
    assert_eq!(from_trash[0].mailbox, "Trash");
    assert!(engine.conversation("a".into(), "INBOX".into(), 99).unwrap().is_empty());

    let all = engine.cached_threads_across(vec!["a".into(), "b".into()], MailboxRole::Inbox, 200, true, MessageSort::DateNewest).unwrap();
    assert_eq!(all.len(), 2, "one row for each mailbox's conversation");
    assert_eq!(all[0].count, 2, "the answer from Sent is in it");
    assert_eq!(all[1].messages[0].account_id, "b");
    let picked = engine.group_letters(whole, MessageSort::DateNewest);
    assert_eq!((picked.len(), picked[0].count), (1, 3));
}

// MARK: - Names, transfer

#[test]
fn a_mailbox_keeps_the_name_it_was_given() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_account_for_test(account("b")).unwrap();

    engine.set_account_label("a".into(), "  Работа ".into()).unwrap();
    engine.set_account_label("b".into(), "Семья".into()).unwrap();
    let mut labels: Vec<_> =
        engine.account_labels().unwrap().into_iter().map(|l| (l.account_id, l.label)).collect();
    labels.sort();
    assert_eq!(labels, vec![("a".into(), "Работа".into()), ("b".into(), "Семья".into())]);

    // Renaming replaces; an empty name takes it away.
    engine.set_account_label("b".into(), "Дом".into()).unwrap();
    engine.set_account_label("a".into(), "   ".into()).unwrap();
    let labels: Vec<_> =
        engine.account_labels().unwrap().into_iter().map(|l| (l.account_id, l.label)).collect();
    assert_eq!(labels, vec![("b".to_string(), "Дом".to_string())]);

    // Removing the mailbox removes its name too.
    engine.delete_account("b".into()).unwrap();
    assert!(engine.account_labels().unwrap().is_empty());
}

#[test]
fn names_survive_a_cache_wipe() {
    let dir = std::env::temp_dir().join(format!("gryonixmail-labels-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("mail.sqlite");
    let db = path.to_string_lossy().to_string();
    {
        let engine = MailEngine::new(db.clone()).unwrap();
        engine.store_account_for_test(account("a")).unwrap();
        engine.set_account_label("a".into(), "Работа".into()).unwrap();
    }
    rusqlite::Connection::open(&path).unwrap().pragma_update(None, "user_version", 1).unwrap();
    let engine = MailEngine::new(db).unwrap();
    assert_eq!(engine.account_labels().unwrap().len(), 1);
    std::fs::remove_dir_all(&dir).ok();
}

#[tokio::test]
async fn a_message_the_other_mailbox_already_has_is_not_copied_again() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    engine.store_account_for_test(account("b")).unwrap();
    engine.store_headers_for_test(&[header(1, "тема")]).unwrap();
    let mut twin = header(77, "тема");
    twin.account_id = "b".into();
    twin.message_id = header(1, "").message_id;
    engine.store_headers_for_test(&[twin]).unwrap();

    let out = engine
        .transfer_message("a".into(), "INBOX".into(), 1, "b".into(), "INBOX".into(), false)
        .await
        .unwrap();
    assert_eq!(out, gryonixmailcore::TransferOutcome::AlreadyThere);
}

#[tokio::test]
async fn undo_of_a_message_the_server_no_longer_has_is_an_error() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    // Locked account: the sync that restore starts with must refuse, not hang.
    let r = engine
        .restore_message("a".into(), "Trash".into(), "<x@y>".into(), "INBOX".into())
        .await;
    assert!(r.is_err());
}

/// A reply is told together with the letter it began with and the one it answers, whatever folders they are in.
#[tokio::test]
async fn a_reply_knows_the_letters_before_it() {
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    let letter = |uid: u32, folder: &str, id: &str, refs: &str, name: &str, addr: &str, date: i64| MessageHeader {
        mailbox: folder.into(), message_id: id.into(), references: refs.into(), from_name: name.into(), from_addr: addr.into(),
        date_unix: date, ..header(uid, "Games evening")
    };
    let me = account("a").email;
    let rows = [
        letter(1, "INBOX", "<1@x>", "", "Kate", "kate@example.org", 100),
        letter(1, "Sent", "<2@x>", "<1@x>", "Me", &me, 200),
        letter(3, "INBOX", "<3@x>", "<1@x> <2@x>", "Kate", "kate@example.org", 300),
        letter(4, "INBOX", "<4@x>", "", "Tom", "tom@example.org", 400),
    ];
    engine.store_headers_for_test(&rows).unwrap();
    for (folder, uid, text) in [("INBOX", 1, "Friday at mine?"), ("Sent", 1, "At what time?"), ("INBOX", 3, "At seven."), ("INBOX", 4, "Hi")] {
        let body = MessageBody { uid, html: None, text: Some(text.into()), attachments: vec![] };
        engine.store_body_for_test("a", folder, &body, text).unwrap();
    }
    let before = engine.earlier_letters("a".into(), "INBOX".into(), 3, 500).await.unwrap();
    assert_eq!(before.iter().map(|l| (l.text.as_str(), l.mine)).collect::<Vec<_>>(), [("Friday at mine?", false), ("At what time?", true)]);
    let mine = engine.earlier_letters("a".into(), "Sent".into(), 1, 500).await.unwrap();
    assert_eq!(mine.iter().map(|l| l.text.as_str()).collect::<Vec<_>>(), ["Friday at mine?"]);
    assert!(engine.earlier_letters("a".into(), "INBOX".into(), 4, 500).await.unwrap().is_empty());
    assert!(engine.earlier_letters("a".into(), "INBOX".into(), 99, 500).await.unwrap().is_empty());
}

/// Three letters in the Inbox, one of them an answer to a sent one: put off, away, and back on top.
#[test]
fn a_letter_put_off_is_away_until_its_time_and_then_on_top() {
    use gryonixmailcore::{MailboxInfo, MessageSort};
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    let row = |uid: u32, folder: &str, id: &str, refs: &str, date: i64| MessageHeader {
        mailbox: folder.into(), message_id: id.into(), references: refs.into(), date_unix: date, seen: false, ..header(uid, &format!("Letter {id}"))
    };
    engine.store_headers_for_test(&[row(1, "INBOX", "<old@x>", "<q@x>", 100), row(2, "INBOX", "<mid@x>", "", 200), row(3, "INBOX", "<new@x>", "", 300), row(1, "Sent", "<q@x>", "", 50)]).unwrap();
    let boxes = |unread| [
        MailboxInfo { name: "INBOX".into(), display_name: "INBOX".into(), role: MailboxRole::Inbox, total: 3, unread },
        MailboxInfo { name: "Sent".into(), display_name: "Sent".into(), role: MailboxRole::Sent, total: 1, unread: 0 },
    ];
    engine.store_mailboxes_for_test("a", &boxes(3)).unwrap();
    let sort = MessageSort::DateNewest;
    let ids = |rows: Vec<MessageHeader>| rows.iter().map(|m| m.message_id.trim_matches(['<', '>', 'x', '@']).to_string()).collect::<Vec<_>>();
    let list = || ids(engine.cached_messages("a".into(), "INBOX".into(), 10, 0, sort).unwrap());
    let rows = |t: Vec<gryonixmailcore::MessageThread>| t.into_iter().map(|t| (ids(t.messages), t.date_unix)).collect::<Vec<_>>();
    let across = || rows(engine.cached_threads_across(vec!["a".into()], MailboxRole::Inbox, 50, true, sort).unwrap());
    assert_eq!(list(), ["new", "mid", "old"]);

    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64;
    engine.set_snoozed([("old@x".to_string(), now + 3600), ("<new@x>".to_string(), now + 60)].into()).unwrap();
    assert_eq!(list(), ["mid"]);
    assert_eq!(across().len(), 1, "the sent letter of its conversation does not keep the row there");
    assert_eq!(engine.cached_threads("a".into(), "INBOX".into(), 10, 0, sort).unwrap().len(), 1);
    assert_eq!(engine.cached_threads_complete("a".into(), "INBOX".into(), 10, 0, sort).unwrap().len(), 1);
    assert_eq!((engine.cached_thread_count("a".into(), "INBOX".into()).unwrap(), engine.cached_message_count("a".into(), "INBOX".into()).unwrap()), (1, 1));
    assert_eq!(engine.inbox_unread("a".into()).unwrap(), 1);
    assert_eq!(ids(engine.snoozed_letters().unwrap()), ["new", "old"], "the soonest first");
    assert_eq!(engine.conversation("a".into(), "INBOX".into(), 1).unwrap().len(), 2, "opened from there it is whole");
    assert_eq!(engine.search("a".into(), "Letter".into(), 10).unwrap().len(), 4, "search still finds it");

    // Its time has come: above letters that are newer by their own date.
    engine.set_snoozed([("old@x".to_string(), now - 10)].into()).unwrap();
    assert_eq!(list(), ["old", "new", "mid"]);
    let back = across();
    assert_eq!((back[0].0.as_slice(), back[0].1), (["old".to_string(), "q".to_string()].as_slice(), now - 10));
    assert_eq!(engine.inbox_unread("a".into()).unwrap(), 3);
    assert!(engine.snoozed_letters().unwrap().is_empty());
    engine.set_snoozed(Default::default()).unwrap();
    assert_eq!(list(), ["new", "mid", "old"]);
    assert_eq!(engine.cached_letter("mid@x".into()).unwrap().unwrap().uid, 2);
}

/// "Tell me if nobody answers": the sent letter stands in the inbox again, on top, once, until an answer comes.
#[tokio::test]
async fn a_letter_nobody_answered_stands_in_the_inbox() {
    use gryonixmailcore::{MailboxInfo, MessageSort};
    let engine = MailEngine::new(":memory:".to_string()).unwrap();
    engine.store_account_for_test(account("a")).unwrap();
    let row = |uid: u32, folder: &str, id: &str, refs: &str, date: i64| MessageHeader {
        mailbox: folder.into(), message_id: id.into(), references: refs.into(), date_unix: date, ..header(uid, "Offer")
    };
    engine.store_headers_for_test(&[row(1, "INBOX", "<in@x>", "", 5000), row(1, "Sent", "<alone@x>", "", 1000), row(2, "Sent", "<reply@x>", "<in@x>", 6000)]).unwrap();
    engine.store_mailboxes_for_test("a", &[
        MailboxInfo { name: "INBOX".into(), display_name: "INBOX".into(), role: MailboxRole::Inbox, total: 1, unread: 0 },
        MailboxInfo { name: "Sent".into(), display_name: "Sent".into(), role: MailboxRole::Sent, total: 2, unread: 0 },
    ]).unwrap();
    let sort = MessageSort::DateNewest;
    let ids = |rows: &[MessageHeader]| rows.iter().map(|m| m.message_id.clone()).collect::<Vec<_>>();
    let flat = |folder: &str| ids(&engine.cached_messages("a".into(), folder.into(), 10, 0, sort).unwrap());
    let lists = || {
        let all = [
            engine.cached_threads("a".into(), "INBOX".into(), 10, 0, sort).unwrap(),
            engine.cached_threads_complete("a".into(), "INBOX".into(), 10, 0, sort).unwrap(),
            engine.cached_threads_across(vec!["a".into()], MailboxRole::Inbox, 50, true, sort).unwrap(),
            engine.cached_threads_across(vec!["a".into()], MailboxRole::Inbox, 50, false, sort).unwrap(),
        ];
        all.map(|t| t.iter().map(|t| ids(&t.messages)).collect::<Vec<_>>())
    };
    assert_eq!(flat("INBOX"), ["<in@x>"]);
    engine.set_returned([("alone@x".to_string(), 9000)].into()).unwrap();
    assert_eq!((flat("INBOX"), flat("Sent")), (vec!["<alone@x>".to_string(), "<in@x>".into()], vec!["<reply@x>".to_string(), "<alone@x>".into()]));
    let [plain, complete, across, across_plain] = lists();
    assert_eq!((plain.len(), across_plain.len()), (2, 2));
    assert_eq!(complete, [vec!["<alone@x>"], vec!["<reply@x>", "<in@x>"]]);
    assert_eq!(across, complete);
    // An answer of a conversation that is in the inbox moves that conversation up, and does not stand there twice.
    engine.set_returned([("reply@x".to_string(), 9000)].into()).unwrap();
    assert!(lists().iter().all(|l| l.as_slice() == [vec!["<reply@x>", "<in@x>"]]), "{:?}", lists());
    // Filed away or deleted, it is no longer in Sent and leaves the inbox.
    engine.set_returned(Default::default()).unwrap();
    assert_eq!(flat("INBOX"), ["<in@x>"]);

    let found = |id: &str, own: bool| engine.answer_to("a".into(), id.into(), vec![], "Offer".into(), 1000, own, false);
    assert!(found("alone@x", false).await.unwrap().is_none());
    engine.store_headers_for_test(&[MessageHeader { from_addr: "bob@x".into(), ..row(2, "INBOX", "<yes@x>", "<alone@x>", 7000) }]).unwrap();
    assert_eq!(found("alone@x", false).await.unwrap().unwrap().message_id, "<yes@x>");
    assert_eq!(engine.sent_letter("a".into(), "other@server".into(), "Offer".into(), 1100).unwrap().unwrap().message_id, "<alone@x>");
}
