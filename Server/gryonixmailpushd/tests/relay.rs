use std::sync::{Arc, Mutex};

use axum::extract::State;
use axum::http::{HeaderMap, StatusCode};
use axum::routing::post;
use axum::Router;
use gryonixmailcore::push_client::Detail;
use gryonixmailcore::{push_client, AccountConfig, MailProtocol};
use gryonixmailpushd::apns::{Apns, ApnsConfig, Outcome};
use gryonixmailpushd::db::Db;
use gryonixmailpushd::keys;
use gryonixmailpushd::server::{router, AppState, Settings};
use gryonixmailpushd::watch::Watchers;

const TOKEN: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn account(host: &str) -> AccountConfig {
    AccountConfig {
        id: "acct-1".into(),
        email: "me@example.org".into(),
        display_name: String::new(),
        imap_host: host.into(),
        imap_port: 993,
        smtp_host: String::new(),
        smtp_port: 0,
        login: "me@example.org".into(),
        protocol: MailProtocol::Imap,
        jmap_url: String::new(),
        ..AccountConfig::default()
    }
}

async fn start(allow_private: bool) -> (String, Arc<AppState>) {
    let dir = std::env::temp_dir().join(format!("gmp-test-{}-{}", std::process::id(), rand::random::<u32>()));
    let keys = keys::load_or_create(&dir).unwrap();
    let db = Arc::new(Db::open(":memory:", keys.master).unwrap());
    let apns = Arc::new(Apns::new(None));
    let state = Arc::new(AppState {
        db: db.clone(),
        keys,
        watchers: Watchers::new(db, apns),
        settings: Settings { max_registrations: 100, max_per_device: 2, skip_verify: true, allow_private },
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app = router(state.clone());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("http://{addr}"), state)
}

#[tokio::test]
async fn a_registration_is_opened_stored_encrypted_and_removable() {
    let (url, state) = start(true).await;

    let manage = push_client::register(&url, &account("imap.example.org"), "s3cret-pass-1234", TOKEN, true, Detail::Wake, "", "")
        .await
        .expect("register");
    assert_eq!(state.db.count(), 1);

    // On disk the password is not readable...
    let id = gryonixmailpushd::db::relay_id(TOKEN, "acct-1");
    let raw = state.db.raw_secret(&id).unwrap();
    assert!(!String::from_utf8_lossy(&raw).contains("s3cret"));
    // ...and the relay can still use it.
    let all = state.db.all();
    assert_eq!(all.len(), 1);
    assert!(all[0].secret_json.contains("s3cret-pass-1234"));
    assert!(all[0].sandbox);

    // A wrong token removes nothing; the right one does.
    assert!(push_client::unregister(&url, "acct-1", TOKEN, "wrong").await.is_err());
    assert_eq!(state.db.count(), 1);
    push_client::unregister(&url, "acct-1", TOKEN, &manage).await.unwrap();
    assert_eq!(state.db.count(), 0);
}

#[tokio::test]
async fn registering_again_replaces_and_the_per_device_limit_holds() {
    let (url, state) = start(true).await;
    push_client::register(&url, &account("imap.example.org"), "pw", TOKEN, false, Detail::Wake, "", "").await.unwrap();
    push_client::register(&url, &account("imap.example.org"), "pw2", TOKEN, false, Detail::Wake, "", "").await.unwrap();
    assert_eq!(state.db.count(), 1, "same device and account is one registration");

    let mut second = account("imap.example.org");
    second.id = "acct-2".into();
    push_client::register(&url, &second, "pw", TOKEN, false, Detail::Wake, "", "").await.unwrap();
    let mut third = account("imap.example.org");
    third.id = "acct-3".into();
    assert!(push_client::register(&url, &third, "pw", TOKEN, false, Detail::Wake, "", "").await.is_err());
}

#[tokio::test]
async fn a_client_cannot_aim_the_relay_at_its_own_network() {
    let (url, state) = start(false).await;
    for host in ["127.0.0.1", "localhost", "10.0.0.5", "192.168.1.1"] {
        let r = push_client::register(&url, &account(host), "pw", TOKEN, false, Detail::Wake, "", "").await;
        assert!(r.is_err(), "{host} must be refused");
    }
    assert_eq!(state.db.count(), 0);
}

#[tokio::test]
async fn a_box_not_sealed_to_this_relay_is_refused() {
    let (url, _) = start(true).await;
    let (other_public, _) = gryonixmailcore::sealed::generate();
    let sealed = gryonixmailcore::sealed::seal(&other_public, b"{}", push_client::REGISTER_AAD).unwrap();
    let resp = reqwest::Client::new()
        .post(format!("{url}/v1/register"))
        .json(&serde_json::json!({ "sealed": hex::encode(sealed) }))
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status(), 400);
}

#[tokio::test]
async fn a_microsoft_sign_in_registers_with_its_refresh_token_and_nothing_else_is_stored_in_the_clear() {
    let (url, state) = start(false).await;
    let mut cfg = account("");
    cfg.id = "ms-1".into();
    let guid = "12345678-1234-1234-1234-123456789abc";
    let oauth = serde_json::json!({ "provider": "microsoftGraph", "client_id": guid, "refresh_token": "refresh-SECRET-xyz" }).to_string();
    cfg.protocol = MailProtocol::Graph;
    let manage = push_client::register_oauth(&url, &cfg, TOKEN, false, Detail::Wake, "", &oauth, "").await.expect("register");
    assert_eq!(state.db.count(), 1);
    let id = gryonixmailpushd::db::relay_id(TOKEN, "ms-1");
    let raw = state.db.raw_secret(&id).unwrap();
    assert!(!String::from_utf8_lossy(&raw).contains("SECRET"), "the refresh token is encrypted on disk");
    assert!(state.db.all()[0].secret_json.contains("refresh-SECRET-xyz"));
    push_client::unregister(&url, "ms-1", TOKEN, &manage).await.unwrap();
    assert_eq!(state.db.count(), 0);

    // Only Microsoft, and a client id that is a GUID.
    for bad in [
        serde_json::json!({ "provider": "google", "client_id": guid, "refresh_token": "r" }),
        serde_json::json!({ "provider": "microsoft", "client_id": "nope", "refresh_token": "r" }),
    ] {
        let r = push_client::register_oauth(&url, &cfg, TOKEN, false, Detail::Wake, "", &bad.to_string(), "").await;
        assert!(r.is_err(), "{bad} must be refused");
    }
    assert_eq!(state.db.count(), 0);
}

// ---- APNs, against a local stand-in

type Seen = Arc<Mutex<Vec<(HeaderMap, String, String)>>>;

async fn fake_apns(status: u16) -> (String, Seen) {
    let seen: Seen = Arc::new(Mutex::new(vec![]));
    async fn handler(
        State((seen, status)): State<(Seen, u16)>,
        axum::extract::OriginalUri(uri): axum::extract::OriginalUri,
        headers: HeaderMap,
        body: String,
    ) -> (StatusCode, String) {
        seen.lock().unwrap().push((headers, uri.path().to_string(), body));
        (StatusCode::from_u16(status).unwrap(), String::new())
    }
    let app = Router::new().route("/3/device/{token}", post(handler)).with_state((seen.clone(), status));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("http://{addr}"), seen)
}

fn apns_for(url: String) -> Apns {
    let key = p256::ecdsa::SigningKey::from_slice(&rand::random::<[u8; 32]>()).unwrap();
    Apns::new(Some(ApnsConfig {
        key,
        key_id: "KEY123".into(),
        team_id: "TEAM456".into(),
        topic: "com.skaymer.gryonixmail".into(),
        url_override: Some(url),
    }))
}

#[tokio::test]
async fn a_silent_push_carries_nothing_about_the_mail() {
    let (url, seen) = fake_apns(200).await;
    let apns = apns_for(url);
    assert_eq!(apns.silent(TOKEN, true, "acct-1").await, Outcome::Sent);

    let seen = seen.lock().unwrap();
    let (headers, path, body) = &seen[0];
    assert_eq!(path, &format!("/3/device/{TOKEN}"));
    assert_eq!(headers["apns-push-type"], "background");
    assert_eq!(headers["apns-topic"], "com.skaymer.gryonixmail");
    assert_eq!(headers["apns-priority"], "5");
    assert_eq!(body, r#"{"acct":"acct-1","aps":{"content-available":1}}"#);
    // A provider token: header.claims.signature, header naming the key.
    let auth = headers["authorization"].to_str().unwrap();
    let jwt = auth.strip_prefix("bearer ").unwrap();
    assert_eq!(jwt.split('.').count(), 3);
}

#[tokio::test]
async fn a_letter_read_elsewhere_is_told_of_without_saying_which() {
    let (url, seen) = fake_apns(200).await;
    assert_eq!(apns_for(url).read_elsewhere(TOKEN, true, "acct-1").await, Outcome::Sent);
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].0["apns-push-type"], "background");
    assert_eq!(seen[0].2, r#"{"acct":"acct-1","aps":{"content-available":1},"read":1}"#);
}

#[test]
fn only_letters_told_of_and_read_since_wake_the_phone_and_once() {
    let mut told = gryonixmailpushd::watch::Told::default();
    assert!(!told.settle(|_, _| false), "nothing was told of");
    told.add("INBOX", 7);
    told.add("INBOX", 8);
    assert!(!told.settle(|_, _| true));
    assert!(told.settle(|_, uid| uid != 7), "one was read");
    assert!(!told.settle(|_, uid| uid != 7), "it is told of once");
    assert!(told.settle(|_, _| false));
}

#[test]
fn an_older_app_is_not_sent_the_push_it_does_not_know() {
    let mut doc = push_client::registration_payload(&account("h"), "p", TOKEN, true, Detail::Full, "");
    let reg = |doc: &serde_json::Value| gryonixmailpushd::db::Registration {
        id: "r".into(), account_id: "a".into(), device_token: TOKEN.into(), sandbox: true, secret_json: doc.to_string(),
    };
    assert!(gryonixmailpushd::watch::understands_reads(&reg(&doc)));
    doc.as_object_mut().unwrap().remove("reads");
    assert!(!gryonixmailpushd::watch::understands_reads(&reg(&doc)));
}

#[tokio::test]
async fn a_dead_device_token_is_reported_as_gone() {
    let (url, _) = fake_apns(410).await;
    assert_eq!(apns_for(url).silent(TOKEN, false, "a").await, Outcome::DeviceGone);
    let (url, _) = fake_apns(500).await;
    assert!(matches!(apns_for(url).silent(TOKEN, false, "a").await, Outcome::Failed(_)));
}

// ---- end to end against a real JMAP server (opt in)

/// `JMAP_TEST_URL=http://localhost:8080 JMAP_TEST_LOGIN=admin JMAP_TEST_PASSWORD=... cargo test live_watch`
#[tokio::test(flavor = "multi_thread")]
async fn live_watch_sends_a_push_when_mail_arrives() {
    let Ok(url) = std::env::var("JMAP_TEST_URL") else { return };
    let login = std::env::var("JMAP_TEST_LOGIN").unwrap_or_default();
    let password = std::env::var("JMAP_TEST_PASSWORD").unwrap();

    let (apns_url, seen) = fake_apns(200).await;
    let dir = std::env::temp_dir().join(format!("gmp-live-{}", std::process::id()));
    let keys = keys::load_or_create(&dir).unwrap();
    let db = Arc::new(Db::open(":memory:", keys.master).unwrap());
    let watchers = Watchers::new(db.clone(), Arc::new(apns_for(apns_url)));

    let mut cfg = account("");
    cfg.protocol = MailProtocol::Jmap;
    cfg.jmap_url = url.clone();
    cfg.login = login.clone();
    let payload = push_client::registration_payload(&cfg, &password, TOKEN, true, Detail::Wake, "");
    let reg = gryonixmailpushd::db::Registration {
        id: "live".into(),
        account_id: "acct-1".into(),
        device_token: TOKEN.into(),
        sandbox: true,
        secret_json: payload.to_string(),
    };
    watchers.start(reg);
    tokio::time::sleep(std::time::Duration::from_secs(3)).await;

    // New mail arrives by another route: a second client files a draft.
    let engine = gryonixmailcore::MailEngine::new(":memory:".into()).unwrap();
    engine.add_account(cfg, password).await.unwrap();
    engine.sync_mailboxes("acct-1".into()).await.unwrap();
    engine
        .save_draft(
            "acct-1".into(),
            gryonixmailcore::OutgoingMessage {
                to: vec!["x@example.org".into()],
                cc: vec![],
                bcc: vec![],
                subject: "wake up".into(),
                body_text: "x".into(),
                attachments: vec![],
                in_reply_to: String::new(),
                references: String::new(),
                quote_plain: String::new(),
                quoted_html: String::new(),
                link_cards_html: String::new(),
                from: String::new(), from_once: false, from_name: String::new(), message_id: String::new(), sign: false, encrypt: false, sealed: None,
            },
        )
        .await
        .unwrap();

    for _ in 0..30 {
        if !seen.lock().unwrap().is_empty() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    }
    assert!(!seen.lock().unwrap().is_empty(), "the relay sent a push after the mailbox changed");
}

// ---- read on another device, end to end against a small JMAP server

#[derive(Default)]
struct Box1 {
    letters: Mutex<Vec<(u32, bool)>>,
    changed: tokio::sync::Notify,
    state: std::sync::atomic::AtomicU32,
}

impl Box1 {
    fn change(&self, how: impl FnOnce(&mut Vec<(u32, bool)>)) {
        how(&mut self.letters.lock().unwrap());
        self.state.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        self.changed.notify_waiters();
    }
    fn state(&self) -> String {
        self.state.load(std::sync::atomic::Ordering::SeqCst).to_string()
    }
}

async fn small_jmap() -> (String, Arc<Box1>) {
    use axum::routing::get;
    use axum::Json;
    use serde_json::{json, Value};
    async fn session() -> Json<Value> {
        let mail = json!({ "urn:ietf:params:jmap:mail": {} });
        Json(json!({
            "capabilities": mail, "accounts": { "u": { "name": "u", "accountCapabilities": mail } },
            "primaryAccounts": { "urn:ietf:params:jmap:mail": "u" },
            "apiUrl": "/api", "downloadUrl": "/blob/{blobId}", "uploadUrl": "/upload", "eventSourceUrl": "/events", "state": "s",
        }))
    }
    async fn events(State(b): State<Arc<Box1>>) -> String {
        b.changed.notified().await;
        format!("event: state\ndata: {{\"changed\":{{\"u\":{{\"Email\":\"{}\"}}}}}}\n\n", b.state())
    }
    async fn api(State(b): State<Arc<Box1>>, Json(doc): Json<Value>) -> Json<Value> {
        let letters = b.letters.lock().unwrap().clone();
        let answers: Vec<Value> = doc["methodCalls"].as_array().unwrap().iter().map(|call| {
            let ids: Vec<String> = letters.iter().rev().map(|(n, _)| format!("e{n}")).collect();
            let result = match call[0].as_str().unwrap() {
                "Mailbox/get" => json!({ "state": b.state(), "list": [{ "id": "inbox", "name": "Inbox", "role": "inbox", "parentId": null,
                    "totalEmails": letters.len(), "unreadEmails": letters.iter().filter(|l| !l.1).count() }] }),
                "Email/query" => json!({ "ids": ids, "queryState": b.state(), "position": 0 }),
                "Email/get" => json!({ "state": b.state(), "list": letters.iter().rev().map(|(n, seen)| json!({
                    "id": format!("e{n}"), "blobId": format!("e{n}"), "mailboxIds": { "inbox": true },
                    "keywords": if *seen { json!({ "$seen": true }) } else { json!({}) },
                    "receivedAt": format!("2026-12-25T10:00:{n:02}Z"), "size": 300, "subject": format!("Letter {n}"),
                    "from": [{ "name": "Anna", "email": "anna@example.org" }], "to": [{ "name": "", "email": "me@example.org" }],
                    "messageId": [format!("e{n}@example.org")], "inReplyTo": [], "references": [], "attachments": [], "hasAttachment": false, "preview": "Hello",
                })).collect::<Vec<_>>() }),
                _ => return json!(["error", { "type": "cannotCalculateChanges" }, call[2]]),
            };
            json!([call[0], result, call[2]])
        }).collect();
        Json(json!({ "methodResponses": answers, "sessionState": "s" }))
    }
    let state = Arc::new(Box1::default());
    let app = Router::new().route("/.well-known/jmap", get(session)).route("/events", get(events)).route("/api", post(api)).with_state(state.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("http://{addr}"), state)
}

#[tokio::test(flavor = "multi_thread")]
async fn a_letter_told_of_and_then_read_elsewhere_wakes_the_phone_once() {
    let (url, mailbox) = small_jmap().await;
    let (apns_url, seen) = fake_apns(200).await;
    let dir = std::env::temp_dir().join(format!("gmp-read-{}", std::process::id()));
    let db = Arc::new(Db::open(":memory:", keys::load_or_create(&dir).unwrap().master).unwrap());
    let watchers = Watchers::new(db, Arc::new(apns_for(apns_url)));
    let mut cfg = account("");
    cfg.protocol = MailProtocol::Jmap;
    cfg.jmap_url = url;
    mailbox.change(|l| l.push((1, false)));
    watchers.start(gryonixmailpushd::db::Registration {
        id: "read".into(), account_id: "acct-1".into(), device_token: TOKEN.into(), sandbox: true,
        secret_json: push_client::registration_payload(&cfg, "pw", TOKEN, true, Detail::Sender, KEY).to_string(),
    });
    let sent = || seen.lock().unwrap().iter().map(|(h, _, _)| h["apns-push-type"].to_str().unwrap().to_string()).collect::<Vec<_>>();
    let until = |n: usize| async move {
        for _ in 0..100 {
            if sent().len() >= n { break; }
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
        sent()
    };
    tokio::time::sleep(std::time::Duration::from_secs(1)).await;
    // One that was there before is history: nobody was told of it, so reading it wakes nobody.
    mailbox.change(|l| l[0].1 = true);
    tokio::time::sleep(std::time::Duration::from_secs(1)).await;
    mailbox.change(|l| l.push((2, false)));
    assert_eq!(until(1).await, ["alert"]);
    tokio::time::sleep(std::time::Duration::from_secs(1)).await;
    mailbox.change(|l| l[1].1 = true);
    assert_eq!(until(2).await, ["alert", "background"]);
    assert!(seen.lock().unwrap()[1].2.contains(r#""read":1"#));
    tokio::time::sleep(std::time::Duration::from_secs(1)).await;
    mailbox.change(|_| {});
    tokio::time::sleep(std::time::Duration::from_secs(6)).await;
    assert_eq!(sent().len(), 2, "told of once");
}

// ---- how much a push may say

const KEY: &str = "0f0e0d0c0b0a09080706050403020100ffeeddccbbaa99887766554433221100";

#[tokio::test]
async fn the_detail_levels_need_a_key_and_the_server_checks_it() {
    let (url, _) = start(true).await;
    // A level above the silent wake without a usable key is refused.
    for bad in ["", "abcd", "zz0f0e0d0c0b0a09080706050403020100ffeeddccbbaa99887766554433221100"] {
        let r = push_client::register(&url, &account("imap.example.org"), "pw", TOKEN, false, Detail::Fact, bad, "").await;
        assert!(r.is_err(), "key {bad:?} must be refused");
    }
    for detail in [Detail::Fact, Detail::Sender, Detail::Full] {
        push_client::register(&url, &account("imap.example.org"), "pw", TOKEN, false, detail, KEY, "").await.unwrap();
    }
}

#[tokio::test]
async fn an_alert_push_carries_only_ciphertext_and_the_generic_title() {
    let (url, seen) = fake_apns(200).await;
    let apns = apns_for(url);
    let key = gryonixmailpushd::notice::parse_key(KEY).unwrap();
    let plain = r#"{"k":"sender","acct":"me@example.org","from":"Anna","subj":"Secret plans"}"#;
    let sealed = gryonixmailpushd::notice::seal(&key, "acct-1", plain);
    assert_eq!(apns.alert(TOKEN, true, "acct-1", &sealed).await, Outcome::Sent);

    let seen = seen.lock().unwrap();
    let (headers, _, body) = &seen[0];
    assert_eq!(headers["apns-push-type"], "alert");
    assert_eq!(headers["apns-priority"], "10");
    for secret in ["Anna", "Secret", "plans", "me@example.org"] {
        assert!(!body.contains(secret), "{secret} must not be readable by Apple");
    }
    assert!(body.contains("mutable-content"));
    assert!(body.len() < 4096);
    let doc: serde_json::Value = serde_json::from_str(body).unwrap();
    let opened = gryonixmailpushd::notice::open(&key, "acct-1", doc["gm"].as_str().unwrap()).unwrap();
    assert_eq!(opened, plain);
}

/// An app whose Apple key this relay does not hold is reached through its maker's bell, which hears no more
/// than Apple would: ciphertext, or nothing at all.
#[tokio::test]
async fn a_bell_is_rung_instead_of_apple_and_told_nothing_readable() {
    let seen: Arc<Mutex<Vec<String>>> = Arc::default();
    let app = Router::new().route("/bell/v1/send/{id}", post({
        let seen = seen.clone();
        move |axum::extract::OriginalUri(uri): axum::extract::OriginalUri, body: String| async move {
            seen.lock().unwrap().push(body);
            if uri.path().ends_with('0') { StatusCode::GONE } else { StatusCode::ACCEPTED }
        }
    }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/bell/v1/send/", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

    let apns = Apns::new(None);
    let bell = format!("{url}a1");
    assert_eq!(apns.alert(&bell, true, "acct-1", "c2VhbGVk").await, Outcome::Sent);
    assert_eq!(apns.silent(&bell, true, "acct-1").await, Outcome::Sent);
    assert_eq!(apns.read_elsewhere(&bell, true, "acct-1").await, Outcome::Sent);
    assert_eq!(apns.silent(&format!("{url}a0"), true, "acct-1").await, Outcome::DeviceGone);
    assert_eq!(*seen.lock().unwrap(), [r#"{"gm":"c2VhbGVk"}"#, "{}", r#"{"read":1}"#, "{}"]);
}

#[tokio::test]
async fn only_a_real_bell_is_taken() {
    let good = format!("https://push.example.org/bell/v1/send/{}", "ab".repeat(32));
    let named = |bell: &str| gryonixmailpushd::watch::bell_of(&serde_json::json!({ "bell": bell })).is_some();
    assert!(named(&good));
    for bad in [good.replace("https", "http"), good.replace("/send/", "/ring/"), good.replace("push.", "me@push."), format!("{good}/x"), String::new()] {
        assert!(!named(&bad), "{bad}");
    }
    let (url, state) = start(true).await;
    assert!(push_client::register(&url, &account("imap.example.org"), "pw", TOKEN, false, Detail::Wake, "", "https://example.org/x").await.is_err());
    push_client::register(&url, &account("imap.example.org"), "pw", TOKEN, false, Detail::Wake, "", &good).await.unwrap();
    assert_eq!(gryonixmailpushd::watch::address(&state.db.all()[0]), good);
}
