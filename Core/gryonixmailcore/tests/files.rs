//! The list of all files, over an IMAP stand-in that gives letters' outlines.

use std::sync::{Arc, Mutex};

use gryonixmailcore::{AccountConfig, ConnectionSecurity, FileKind, MailEngine, MessageSort};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;

const TEXT: &str = r#"("TEXT" "PLAIN" ("CHARSET" "utf-8") NIL NIL "7BIT" 20 1 NIL NIL NIL NIL)"#;

/// uid, folder, subject, outline
fn letters() -> Vec<(u32, &'static str, &'static str, String)> {
    let mixed = |parts: &str| format!(r#"({TEXT}{parts} "MIXED" ("BOUNDARY" "x") NIL NIL NIL)"#);
    vec![
        (1, "INBOX", "Bill", mixed(r#"("APPLICATION" "OCTET-STREAM" ("NAME" "=?utf-8?B?0KHRh9GR0YIucGRm?=") NIL NIL "BASE64" 7800 NIL ("ATTACHMENT" ("FILENAME" "=?utf-8?B?0KHRh9GR0YIucGRm?=")) NIL NIL)"#)),
        (2, "INBOX", "Just words", TEXT.into()),
        (3, "INBOX", "Holiday", mixed(concat!(
            r#"("IMAGE" "JPEG" ("NAME" "beach.jpg") "<p1@phone>" NIL "BASE64" 900000 NIL ("INLINE" ("FILENAME" "beach.jpg")) NIL NIL)"#,
            r#"("IMAGE" "PNG" ("NAME" "logo.png") "<logo@x>" NIL "BASE64" 9000 NIL ("INLINE" ("FILENAME" "logo.png")) NIL NIL)"#,
            r#"("APPLICATION" "PKCS7-SIGNATURE" ("NAME" "smime.p7s") NIL NIL "BASE64" 5000 NIL ("ATTACHMENT" ("FILENAME" "smime.p7s")) NIL NIL)"#))),
        // An outline nobody can read.
        (4, "INBOX", "Broken", r#"("TEXT" 5 5"#.into()),
        (5, "INBOX", "Plan", mixed(r#"("APPLICATION" "ZIP" ("NAME" "plan.zip") NIL NIL "BASE64" 7800 NIL ("ATTACHMENT" ("FILENAME*" "utf-8''pl%C3%A4ne.zip")) NIL NIL)"#)),
        (9, "Trash", "Thrown away", mixed(r#"("APPLICATION" "PDF" ("NAME" "old.pdf") NIL NIL "BASE64" 7800 NIL ("ATTACHMENT" ("FILENAME" "old.pdf")) NIL NIL)"#)),
    ]
}

const RAW: &str = "Message-ID: <1@x>\r\nFrom: Ann <ann@x.org>\r\nTo: me@x.org\r\nSubject: Bill\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=x\r\n\r\n--x\r\nContent-Type: text/plain\r\n\r\nHere it is\r\n--x\r\nContent-Type: application/pdf; name=\"bill.pdf\"\r\nContent-Disposition: attachment; filename=\"bill.pdf\"\r\nContent-Transfer-Encoding: base64\r\n\r\nJVBERg==\r\n--x--\r\n";

async fn server() -> (u16, Arc<Mutex<Vec<String>>>) {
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
                    let mut line = String::new();
                    if read.read_line(&mut line).await.unwrap_or(0) == 0 { return; }
                    let line = line.trim_end().to_string();
                    log.lock().unwrap().push(line.clone());
                    let (tag, rest) = line.split_once(' ').unwrap();
                    let here: Vec<_> = letters().into_iter().filter(|l| l.1 == folder).collect();
                    let mut out = String::new();
                    if rest.starts_with("CAPABILITY") {
                        out = "* CAPABILITY IMAP4rev1\r\n".into();
                    } else if rest.starts_with("LIST") {
                        out = "* LIST () \"/\" \"INBOX\"\r\n* LIST (\\Trash) \"/\" \"Trash\"\r\n".into();
                    } else if rest.starts_with("SELECT") {
                        folder = rest[7..].trim_matches('"').to_string();
                        out = format!("* {} EXISTS\r\n* OK [UIDVALIDITY 5] ok\r\n", letters().iter().filter(|l| l.1 == folder).count());
                    } else if rest.starts_with("UID FETCH") || rest.starts_with("FETCH") {
                        let uid = rest.starts_with("UID");
                        let set = rest.trim_start_matches("UID ").split(' ').nth(1).unwrap();
                        for (i, l) in here.iter().enumerate() {
                            if uid && !set.split(',').any(|u| u == l.0.to_string()) { continue; }
                            if rest.contains("BODYSTRUCTURE") {
                                out.push_str(&format!("* {} FETCH (UID {} BODYSTRUCTURE {})\r\n", i + 1, l.0, l.3));
                                continue;
                            }
                            let head = format!("Message-ID: <{}@x>\r\nFrom: Ann <ann@x.org>\r\nTo: me@x.org\r\nSubject: {}\r\n\r\n", l.0, l.2);
                            let (name, text) = if rest.contains("HEADER") { ("BODY[HEADER]", head) } else { ("BODY[]", RAW.to_string()) };
                            out.push_str(&format!(
                                "* {} FETCH (UID {} FLAGS (\\Seen) RFC822.SIZE 100 INTERNALDATE \"{:02}-Dec-2026 10:00:00 +0000\" {name} {{{}}}\r\n{text})\r\n",
                                i + 1, l.0, l.0, text.len()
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

async fn signed_in() -> (Arc<MailEngine>, Arc<Mutex<Vec<String>>>) {
    let (port, seen) = server().await;
    let e = MailEngine::new(":memory:".into()).unwrap();
    e.store_account_for_test(AccountConfig {
        id: "a".into(), email: "me@x.org".into(), login: "me@x.org".into(), imap_host: "127.0.0.1".into(), imap_port: port,
        imap_security: ConnectionSecurity::Plain, smtp_host: "127.0.0.1".into(), smtp_port: port, smtp_security: ConnectionSecurity::Plain,
        use_mail: true, ..Default::default()
    })
    .unwrap();
    e.unlock("a".into(), "secret".into());
    e.sync_mailboxes("a".into()).await.unwrap();
    for folder in ["INBOX", "Trash"] {
        e.sync_messages("a".into(), folder.into(), 50).await.unwrap();
    }
    (e, seen)
}

fn names(e: &MailEngine, query: &str, kind: FileKind) -> Vec<String> {
    e.letter_files(vec!["a".into()], query.into(), kind, 100).unwrap().into_iter().map(|f| f.file.filename).collect()
}

#[tokio::test]
async fn files_are_listed_without_reading_the_letters() {
    let (e, seen) = signed_in().await;
    assert!(names(&e, "", FileKind::All).is_empty());
    assert_eq!(e.look_for_files("a".into(), 100).await.unwrap(), 5, "the bin is left alone");
    // Newest first; no logo, no signature, nothing out of the bin; a letter that cannot be read spoils no other.
    assert_eq!(names(&e, "", FileKind::All), ["pläne.zip", "beach.jpg", "Счёт.pdf"]);
    assert!(!seen.lock().unwrap().iter().any(|l| l.contains("BODY.PEEK[]") || l.contains("BODY[]")));
    // Everything is known now: the server is not asked again.
    seen.lock().unwrap().clear();
    assert_eq!(e.look_for_files("a".into(), 100).await.unwrap(), 0);
    assert!(seen.lock().unwrap().is_empty());

    assert_eq!(names(&e, "", FileKind::Pdf), ["Счёт.pdf"], "told by its name, whatever the letter calls it");
    assert_eq!(names(&e, "", FileKind::Picture), ["beach.jpg"]);
    assert_eq!(names(&e, "счёт ann", FileKind::All), ["Счёт.pdf"], "by name and by sender");
    assert_eq!(names(&e, "holiday", FileKind::All), ["beach.jpg"], "by the letter's subject");
    assert!(names(&e, "nothing", FileKind::All).is_empty());
    assert_eq!(e.letter_files(vec!["a".into()], "".into(), FileKind::Pdf, 9).unwrap()[0].file.size, 5700);
    assert!(e.letter_files(vec![], "".into(), FileKind::All, 9).unwrap().is_empty(), "a mailbox out of sight");

    // The paper clip in the list.
    let clips: Vec<u32> = e.cached_messages("a".into(), "INBOX".into(), 50, 0, MessageSort::DateNewest).unwrap().into_iter().filter(|h| h.has_attachments).map(|h| h.uid).collect();
    assert_eq!(clips, [5, 3, 1]);
}

#[tokio::test]
async fn a_letter_that_was_read_says_itself_what_it_carries() {
    let (e, _) = signed_in().await;
    e.look_for_files("a".into(), 100).await.unwrap();
    e.message_body("a".into(), "INBOX".into(), 1).await.unwrap();
    let found = e.letter_files(vec!["a".into()], "bill".into(), FileKind::All, 9).unwrap();
    assert_eq!((found.len(), found[0].file.filename.as_str(), found[0].file.size), (1, "bill.pdf", 4));
    assert_eq!(e.attachment_data("a".into(), "INBOX".into(), 1, found[0].file.index).await.unwrap(), b"%PDF");
}
