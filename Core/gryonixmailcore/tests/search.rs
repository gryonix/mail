//! Search on the server over IMAP, against a small stand-in that knows just the commands it takes.

use std::sync::{Arc, Mutex};

use gryonixmailcore::{AccountConfig, ConnectionSecurity, MailEngine, MessageSort};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;

struct Letter { folder: &'static str, uid: u32, id: &'static str, subject: &'static str, text: &'static str, day: u32 }

const LETTERS: [Letter; 5] = [
    Letter { folder: "INBOX", uid: 7, id: "old@x", subject: "Trip", text: "Please bring the big tent.", day: 1 },
    Letter { folder: "INBOX", uid: 90, id: "new@x", subject: "News", text: "Nothing about camping.", day: 20 },
    Letter { folder: "INBOX", uid: 91, id: "ru@x", subject: "Hello", text: "Возьми палатку", day: 21 },
    Letter { folder: "Sent", uid: 3, id: "mine@x", subject: "Re: Trip", text: "The tent is packed.", day: 2 },
    // The same letter in a second folder, as Gmail's "All Mail" has it.
    Letter { folder: "All", uid: 500, id: "old@x", subject: "Trip", text: "Please bring the big tent.", day: 1 },
];

/// `literals`: whether it takes `{n+}`.
async fn imap_server(literals: bool) -> (u16, Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let seen = Arc::new(Mutex::new(vec![]));
    let log = seen.clone();
    tokio::spawn(async move {
        while let Ok((sock, _)) = listener.accept().await {
            let log = log.clone();
            tokio::spawn(async move {
                let (read, mut write) = sock.into_split();
                let mut read = BufReader::new(read);
                write.write_all(b"* OK ready\r\n").await.unwrap();
                let mut folder = String::new();
                loop {
                    // A line; a literal in it brings the bytes named and the rest of the line.
                    let mut line = String::new();
                    if read.read_line(&mut line).await.unwrap_or(0) == 0 { return; }
                    while let Some(n) = line.trim_end().strip_suffix("+}").and_then(|l| l.rsplit('{').next()).and_then(|n| n.parse::<usize>().ok()) {
                        let mut bytes = vec![0; n];
                        read.read_exact(&mut bytes).await.unwrap();
                        let cut = line.trim_end().rfind('{').unwrap();
                        line.truncate(cut);
                        line.push_str(&format!("\"{}\"", String::from_utf8(bytes).unwrap()));
                        let mut rest = String::new();
                        read.read_line(&mut rest).await.unwrap();
                        line.push_str(&rest);
                        log.lock().unwrap().push("literal".into());
                    }
                    let line = line.trim_end().to_string();
                    log.lock().unwrap().push(line.clone());
                    let (tag, rest) = line.split_once(' ').unwrap();
                    let quoted: Vec<&str> = rest.split('"').skip(1).step_by(2).collect();
                    let here = |f: &str| LETTERS.iter().filter(|l| l.folder == f).collect::<Vec<_>>();
                    let mut out = String::new();
                    if rest.starts_with("CAPABILITY") {
                        out = format!("* CAPABILITY IMAP4rev1{}\r\n", if literals { " LITERAL+" } else { "" });
                    } else if rest.starts_with("LIST") {
                        out = "* LIST () \"/\" \"INBOX\"\r\n* LIST (\\Sent) \"/\" \"Sent\"\r\n* LIST (\\All) \"/\" \"All\"\r\n".into();
                    } else if rest.starts_with("SELECT") {
                        folder = quoted.first().map_or_else(|| rest[7..].to_string(), |f| f.to_string());
                        out = format!("* {} EXISTS\r\n* OK [UIDVALIDITY 5] ok\r\n", here(&folder).len());
                    } else if rest.starts_with("UID SEARCH") {
                        let hits = here(&folder).into_iter().filter(|l| {
                            if rest.contains("HEADER Message-ID") { return l.id == quoted[0]; }
                            let all = format!("{} {}", l.subject, l.text).to_lowercase();
                            quoted.iter().all(|w| all.contains(&w.to_lowercase()))
                        });
                        out = format!("* SEARCH{}\r\n", hits.map(|l| format!(" {}", l.uid)).collect::<String>());
                    } else if rest.starts_with("UID FETCH") || rest.starts_with("FETCH") {
                        let uid = rest.starts_with("UID");
                        let set = rest.trim_start_matches("UID ").split(' ').nth(1).unwrap();
                        for (i, l) in here(&folder).into_iter().enumerate() {
                            // By number only the newest is ever given: the first sync of this test sees no more.
                            if uid && !set.split(',').any(|u| u == l.uid.to_string()) || !uid && i + 1 != here(&folder).len() { continue; }
                            let head = format!("Message-ID: <{}>\r\nFrom: Ann <ann@x.org>\r\nTo: me@x.org\r\nSubject: {}\r\n\r\n", l.id, l.subject);
                            let what = if rest.contains("HEADER") { ("BODY[HEADER]", head.clone()) } else { ("BODY[]", format!("{head}{}", l.text)) };
                            out.push_str(&format!(
                                "* {} FETCH (UID {} FLAGS (\\Seen) RFC822.SIZE 100 INTERNALDATE \"{:02}-Dec-2026 10:00:00 +0000\" {} {{{}}}\r\n{})\r\n",
                                i + 1, l.uid, l.day, what.0, what.1.len(), what.1
                            ));
                        }
                    }
                    write.write_all(format!("{out}{tag} OK done\r\n").as_bytes()).await.unwrap();
                }
            });
        }
    });
    (port, seen)
}

async fn signed_in(literals: bool) -> (Arc<MailEngine>, Arc<Mutex<Vec<String>>>) {
    let (port, seen) = imap_server(literals).await;
    let e = MailEngine::new(":memory:".into()).unwrap();
    let config = AccountConfig {
        id: "a".into(), email: "me@x.org".into(), login: "me@x.org".into(), imap_host: "127.0.0.1".into(), imap_port: port,
        imap_security: ConnectionSecurity::Plain, smtp_host: "127.0.0.1".into(), smtp_port: port, smtp_security: ConnectionSecurity::Plain,
        use_mail: true, ..Default::default()
    };
    e.store_account_for_test(config).unwrap();
    e.unlock("a".into(), "secret".into());
    e.sync_mailboxes("a".into()).await.unwrap();
    (e, seen)
}

fn ids(rows: &[gryonixmailcore::MessageHeader]) -> Vec<&str> { rows.iter().map(|h| h.message_id.trim_matches(['<', '>'])).collect() }

#[tokio::test]
async fn a_word_deep_in_an_old_letter_is_found_in_every_folder_once() {
    let (e, _) = signed_in(true).await;
    let found = e.search_server("a".into(), None, "tent".into(), 50).await.unwrap();
    assert_eq!(ids(&found), ["mine@x", "old@x"], "newest first; the copy in the second folder is not shown");
    assert_eq!((found[1].mailbox.as_str(), found[1].uid), ("INBOX", 7));
    assert_eq!(ids(&e.search_server("a".into(), None, "tent big".into(), 50).await.unwrap()), ["old@x"], "every word counts");
    assert_eq!(ids(&e.search_server("a".into(), Some("Sent".into()), "tent".into(), 50).await.unwrap()), ["mine@x"], "one folder alone");
    // It opens like any other letter.
    let body = e.message_body("a".into(), "INBOX".into(), 7).await.unwrap();
    assert!(body.text.unwrap().contains("big tent"));
}

/// Kept in the cache it would end the unbroken run "load older" goes on from.
#[tokio::test]
async fn what_the_server_finds_does_not_go_into_the_folders_list() {
    let (e, seen) = signed_in(true).await;
    e.sync_messages("a".into(), "INBOX".into(), 1).await.unwrap();
    let before = e.cached_messages("a".into(), "INBOX".into(), 50, 0, MessageSort::DateNewest).unwrap();
    assert_eq!(ids(&before), ["ru@x"]);
    e.search_server("a".into(), None, "tent".into(), 50).await.unwrap();
    assert_eq!(ids(&e.cached_messages("a".into(), "INBOX".into(), 50, 0, MessageSort::DateNewest).unwrap()), ["ru@x"]);
    // A letter that is cached is taken from there, not fetched again.
    seen.lock().unwrap().clear();
    assert_eq!(ids(&e.search_server("a".into(), Some("INBOX".into()), "hello".into(), 50).await.unwrap()), ["ru@x"]);
    assert!(!seen.lock().unwrap().iter().any(|l| l.contains("FETCH")));
}

#[tokio::test]
async fn cyrillic_words_are_searched_with_and_without_literals() {
    for literals in [true, false] {
        let (e, seen) = signed_in(literals).await;
        assert_eq!(ids(&e.search_server("a".into(), None, "палатку".into(), 50).await.unwrap()), ["ru@x"], "literals: {literals}");
        assert_eq!(seen.lock().unwrap().iter().any(|l| l == "literal"), literals);
        assert!(seen.lock().unwrap().iter().any(|l| l.contains("CHARSET UTF-8")));
    }
}

#[tokio::test]
async fn a_letter_is_found_by_its_id_from_the_cache_or_the_server() {
    let (e, _) = signed_in(true).await;
    let found = e.find_letter("<old@x>".into()).await.unwrap().unwrap();
    assert_eq!((found.mailbox.as_str(), found.uid), ("INBOX", 7));
    assert!(e.find_letter("nowhere@x".into()).await.unwrap().is_none());
    e.sync_messages("a".into(), "INBOX".into(), 1).await.unwrap();
    // Cached: no server needed.
    e.unlock("a".into(), String::new());
    assert_eq!(e.find_letter("ru@x".into()).await.unwrap().unwrap().uid, 91);
}
