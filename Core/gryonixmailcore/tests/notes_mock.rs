//! Notes in an IMAP mailbox, against a small server of our own: written, read, changed and taken away.

use std::sync::{Arc, Mutex};

use gryonixmailcore::{AccountConfig, ConnectionSecurity, MailEngine, MailNote, MailProtocol};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};

#[derive(Default)]
struct Box_ {
    made: bool,
    next: u32,
    letters: Vec<(u32, bool, Vec<u8>)>,
}

async fn serve(stream: TcpStream, state: Arc<Mutex<Box_>>) {
    let mut io = BufReader::new(stream);
    io.write_all(b"* OK ready\r\n").await.unwrap();
    loop {
        let mut line = String::new();
        if io.read_line(&mut line).await.unwrap_or(0) == 0 {
            return;
        }
        let (tag, rest) = line.trim_end().split_once(' ').unwrap();
        let upper = rest.to_uppercase();
        let mut out: Vec<u8> = vec![];
        if upper.starts_with("LIST") {
            if rest.ends_with("\"\"") {
                out.extend(b"* LIST (\\Noselect) \"/\" \"\"\r\n");
            } else {
                out.extend(b"* LIST () \"/\" INBOX\r\n");
                if state.lock().unwrap().made {
                    out.extend(b"* LIST () \"/\" Notes\r\n");
                }
            }
        } else if upper.starts_with("CREATE") {
            state.lock().unwrap().made = true;
        } else if upper.starts_with("SELECT") {
            let s = state.lock().unwrap();
            out.extend(format!("* FLAGS (\\Seen \\Deleted)\r\n* {} EXISTS\r\n* 0 RECENT\r\n* OK [UIDVALIDITY 77] ok\r\n* OK [UIDNEXT {}] ok\r\n", s.letters.len(), s.next + 1).bytes());
        } else if upper.starts_with("APPEND") {
            let size: usize = rest.rsplit_once('{').unwrap().1.trim_end_matches(['}', '+']).parse().unwrap();
            io.write_all(b"+ go\r\n").await.unwrap();
            let mut raw = vec![0; size];
            io.read_exact(&mut raw).await.unwrap();
            let mut end = String::new();
            io.read_line(&mut end).await.unwrap();
            let mut s = state.lock().unwrap();
            s.next += 1;
            let uid = s.next;
            s.letters.push((uid, false, raw));
        } else if upper.starts_with("UID FETCH") {
            let wanted = rest.split(' ').nth(2).unwrap();
            for (i, (uid, gone, raw)) in state.lock().unwrap().letters.iter().enumerate() {
                if wanted != "1:*" && !wanted.split(',').any(|w| w == uid.to_string()) {
                    continue;
                }
                if upper.contains("BODY.PEEK") {
                    out.extend(format!("* {} FETCH (UID {uid} BODY[] {{{}}}\r\n", i + 1, raw.len()).bytes());
                    out.extend(raw);
                    out.extend(b")\r\n");
                } else {
                    out.extend(format!("* {} FETCH (UID {uid} FLAGS ({}))\r\n", i + 1, if *gone { "\\Deleted" } else { "\\Seen" }).bytes());
                }
            }
        } else if upper.starts_with("UID STORE") {
            let uid: u32 = rest.split(' ').nth(2).unwrap().parse().unwrap();
            state.lock().unwrap().letters.iter_mut().filter(|l| l.0 == uid).for_each(|l| l.1 = true);
        } else if upper.starts_with("UID EXPUNGE") {
            state.lock().unwrap().letters.retain(|l| !l.1);
        }
        out.extend(format!("{tag} OK done\r\n").bytes());
        if io.write_all(&out).await.is_err() {
            return;
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_note_lives_in_an_imap_mailbox() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let state = Arc::new(Mutex::new(Box_::default()));
    let kept = state.clone();
    tokio::spawn(async move {
        while let Ok((s, _)) = listener.accept().await {
            tokio::spawn(serve(s, kept.clone()));
        }
    });
    let engine = MailEngine::new(":memory:".into()).unwrap();
    let config = AccountConfig {
        id: "a".into(),
        email: "ann@gm.test".into(),
        display_name: "Ann".into(),
        imap_host: "127.0.0.1".into(),
        imap_port: port,
        login: "ann".into(),
        protocol: MailProtocol::Imap,
        imap_security: ConnectionSecurity::Plain,
        ..Default::default()
    };
    engine.add_account(config, "made-up".into()).await.unwrap();

    // Nothing there, and reading makes no folder.
    let none = engine.mail_notes("a".into(), vec![]).await.unwrap();
    assert!(none.places.is_empty() && !state.lock().unwrap().made);

    let mut note = MailNote {
        place: String::new(),
        note_id: "AB-1".into(),
        subject: "Список".into(),
        html: "<h1>Список</h1>".into(),
        created_unix_ms: 1_700_000_000_000,
        modified_unix_ms: 1_700_000_100_123,
    };
    engine.put_mail_note("a".into(), note.clone()).await.unwrap();
    let first = engine.mail_notes("a".into(), vec![]).await.unwrap();
    assert_eq!(first.places, ["77:1"]);
    assert_eq!(first.fresh, [MailNote { place: "77:1".into(), ..note.clone() }]);

    // Changed: a new letter, the old one goes; what is known is not read again.
    note.html = "<h1>Список 2</h1>".into();
    note.modified_unix_ms += 5000;
    engine.put_mail_note("a".into(), note.clone()).await.unwrap();
    engine.drop_mail_note("a".into(), "77:1".into()).await.unwrap();
    let second = engine.mail_notes("a".into(), first.places).await.unwrap();
    assert_eq!(second.places, ["77:2"]);
    assert_eq!(second.fresh, [MailNote { place: "77:2".into(), ..note }]);

    // A number from before the server counted anew is not touched.
    engine.drop_mail_note("a".into(), "76:2".into()).await.unwrap();
    assert_eq!(engine.mail_notes("a".into(), second.places.clone()).await.unwrap().places, second.places);
}
