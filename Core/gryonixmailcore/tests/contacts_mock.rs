//! Contacts of a mailbox through the whole engine against an in-process CardDAV server: finding the address book,
//! reading only what changed, writing a card without losing what the app does not know, and versions that clash.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};

use gryonixmailcore::{AccountConfig, ContactPhoto, MailContacts, MailEngine};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

const BOOK: &str = "/dav/card/me/default/";

#[derive(Default)]
struct State {
    files: BTreeMap<String, (u64, String)>,
    counter: u64,
    log: Vec<String>,
}

fn many(inner: &str) -> (u16, String, String) {
    (207, String::new(), format!("<d:multistatus xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:carddav\">{inner}</d:multistatus>"))
}

fn one(href: &str, props: &str) -> String {
    format!("<d:response><d:href>{href}</d:href><d:propstat><d:prop>{props}</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>")
}

fn route(s: &mut State, req: &str) -> (u16, String, String) {
    let mut first = req.split_whitespace();
    let (method, path) = (first.next().unwrap_or(""), first.next().unwrap_or(""));
    let (head, body) = req.split_once("\r\n\r\n").unwrap_or((req, ""));
    let header = |name: &str| head.lines().find_map(|l| l.split_once(": ").filter(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.to_string()));
    s.log.push(format!("{method} {path} {}", body.matches("<d:href>").count()));
    // me:secret
    if header("authorization").as_deref() != Some("Basic bWU6c2VjcmV0") {
        return (401, String::new(), String::new());
    }
    match (method, path) {
        ("PROPFIND", "/.well-known/carddav") => (301, "location: /dav/\r\n".into(), String::new()),
        ("PROPFIND", "/dav/") => many(&one("/dav/", "<d:current-user-principal><d:href>/dav/pal/me/</d:href></d:current-user-principal>")),
        ("PROPFIND", "/dav/pal/me/") => many(&one("/dav/pal/me/", "<c:addressbook-home-set><d:href>/dav/card/me/</d:href></c:addressbook-home-set>")),
        ("PROPFIND", "/dav/card/me/") => many(&(one("/dav/card/me/", "<d:resourcetype><d:collection/></d:resourcetype>")
            + &one(BOOK, "<d:resourcetype><d:collection/><c:addressbook/></d:resourcetype><d:displayname>Contacts</d:displayname>"))),
        ("PROPFIND", BOOK) => {
            let mut out = one(BOOK, "<d:getetag>\"dir\"</d:getetag><d:resourcetype><d:collection/></d:resourcetype>");
            for (p, (n, _)) in &s.files {
                out += &one(p, &format!("<d:getetag>\"{n}\"</d:getetag><d:resourcetype/>"));
            }
            many(&out)
        }
        ("REPORT", BOOK) => many(&s.files.iter().filter(|(p, _)| body.contains(p.as_str()))
            .map(|(p, (n, v))| one(p, &format!("<d:getetag>\"{n}\"</d:getetag><c:address-data>{v}</c:address-data>"))).collect::<String>()),
        ("PUT", p) => {
            let now = s.files.get(p).map(|f| format!("\"{}\"", f.0));
            if (header("if-none-match").is_some() && now.is_some()) || header("if-match").is_some_and(|m| now.as_deref() != Some(m.as_str())) {
                return (412, String::new(), String::new());
            }
            s.counter += 1;
            let n = s.counter;
            s.files.insert(p.into(), (n, body.into()));
            (201, format!("etag: \"{n}\"\r\n"), String::new())
        }
        ("DELETE", p) => (if s.files.remove(p).is_some() { 204 } else { 404 }, String::new(), String::new()),
        _ => (404, String::new(), String::new()),
    }
}

async fn serve() -> (String, Arc<Mutex<State>>) {
    let state = Arc::new(Mutex::new(State::default()));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let shared = state.clone();
    tokio::spawn(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            let state = shared.clone();
            tokio::spawn(async move {
                let (mut all, mut buf) = (Vec::new(), [0u8; 8192]);
                loop {
                    let n = sock.read(&mut buf).await.unwrap_or(0);
                    all.extend_from_slice(&buf[..n]);
                    let text = String::from_utf8_lossy(&all).to_string();
                    let done = text.split_once("\r\n\r\n").is_some_and(|(h, b)| {
                        let want = h.lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length: ").and_then(|v| v.parse::<usize>().ok())).unwrap_or(0);
                        b.len() >= want
                    });
                    if n == 0 || done {
                        break;
                    }
                }
                let (status, headers, body) = route(&mut state.lock().unwrap(), &String::from_utf8_lossy(&all));
                let _ = sock.write_all(format!("HTTP/1.1 {status} X\r\n{headers}content-length: {}\r\nconnection: close\r\n\r\n{body}", body.len()).as_bytes()).await;
            });
        }
    });
    (url, state)
}

fn known(c: &MailContacts) -> HashMap<String, String> {
    c.fresh.iter().map(|f| (f.href.clone(), f.etag.clone())).collect()
}

#[tokio::test]
async fn contacts_come_change_and_go() {
    let (url, state) = serve().await;
    let card = "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:u1\r\nFN:Anna Haro\r\nN:Haro;Anna;;;\r\nNOTE:tea\r\nEND:VCARD\r\n";
    state.lock().unwrap().files.insert(format!("{BOOK}u1.vcf"), (0, card.into()));

    let engine = MailEngine::new(":memory:".into()).unwrap();
    engine.store_account_for_test(AccountConfig { id: "a".into(), email: "me@example.invalid".into(), login: "me".into(), calendar_server: url, ..Default::default() }).unwrap();
    engine.unlock("a".into(), "secret".into());

    let first = engine.mail_contacts("a".into(), HashMap::new()).await.unwrap();
    assert_eq!((first.home.as_str(), first.hrefs.len(), first.fresh.len()), (BOOK, 1, 1));
    let anna = first.fresh[0].clone();
    assert!(anna.vcard.contains("Anna Haro"));

    // Nothing new: nothing is read again.
    let again = engine.mail_contacts("a".into(), known(&first)).await.unwrap();
    assert_eq!((again.hrefs.len(), again.fresh.len()), (1, 0));
    assert_eq!(state.lock().unwrap().log.iter().filter(|l| l.starts_with("REPORT")).count(), 1);

    let edited = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Anna Bell\r\nN:Bell;Anna;;;\r\nEND:VCARD\r\n";
    let new = engine.put_mail_contact("a".into(), BOOK.into(), Some(anna.clone()), edited.into(), ContactPhoto::Keep).await.unwrap();
    let there = state.lock().unwrap().files[&anna.href].1.clone();
    assert!(there.contains("Anna Bell") && there.contains("UID:u1") && there.contains("NOTE:tea"), "{there}");
    // The version from before is refused, not written over.
    assert!(engine.put_mail_contact("a".into(), BOOK.into(), Some(anna), edited.into(), ContactPhoto::Keep).await.is_err());

    let made = engine.put_mail_contact("a".into(), BOOK.into(), None, edited.into(), ContactPhoto::Remove).await.unwrap();
    assert!(made.href.starts_with(BOOK) && made.href.ends_with(".vcf") && !made.etag.is_empty());
    assert_eq!(engine.mail_contacts("a".into(), HashMap::new()).await.unwrap().hrefs.len(), 2);

    engine.drop_mail_contact("a".into(), new.href, new.etag).await.unwrap();
    assert_eq!(engine.mail_contacts("a".into(), HashMap::new()).await.unwrap().hrefs, [made.href]);
}
