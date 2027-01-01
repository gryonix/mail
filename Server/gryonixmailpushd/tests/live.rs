//! Events on the Dynamic Island: what the relay stores, when it starts and ends an activity, and
//! what it says to Apple.

use std::sync::{Arc, Mutex};

use axum::extract::State;
use axum::http::{HeaderMap, StatusCode};
use axum::routing::post;
use axum::Router;
use gryonixmailcore::push_client::{live_post, LIVE_AAD};
use gryonixmailpushd::apns::{Apns, ApnsConfig};
use gryonixmailpushd::db::Db;
use gryonixmailpushd::keys;
use gryonixmailpushd::live;
use gryonixmailpushd::server::{router, AppState, Settings};
use gryonixmailpushd::watch::Watchers;
use serde_json::{json, Value};

const DEVICE: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const START_TOKEN: &str = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899";
const ACTIVITY: &str = "99887766554433221100ffeeddccbbaa99887766554433221100ffeeddccbbaa";

async fn start_relay() -> (String, Arc<AppState>) {
    let dir = std::env::temp_dir().join(format!("gmp-live-{}-{}", std::process::id(), rand::random::<u32>()));
    let keys = keys::load_or_create(&dir).unwrap();
    let db = Arc::new(Db::open(":memory:", keys.master).unwrap());
    let state = Arc::new(AppState {
        db: db.clone(),
        keys,
        watchers: Watchers::new(db, Arc::new(Apns::new(None))),
        settings: Settings { max_registrations: 100, max_per_device: 2, skip_verify: true, allow_private: true },
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app = router(state.clone());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("http://{addr}"), state)
}

type Seen = Arc<Mutex<Vec<(HeaderMap, String, Value)>>>;

async fn fake_apns(status: u16) -> (String, Seen) {
    let seen: Seen = Arc::new(Mutex::new(vec![]));
    async fn handler(
        State((seen, status)): State<(Seen, u16)>,
        axum::extract::OriginalUri(uri): axum::extract::OriginalUri,
        headers: HeaderMap,
        body: String,
    ) -> (StatusCode, String) {
        seen.lock().unwrap().push((headers, uri.path().to_string(), serde_json::from_str(&body).unwrap()));
        (StatusCode::from_u16(status).unwrap(), String::new())
    }
    let app = Router::new().route("/3/device/{token}", post(handler)).with_state((seen.clone(), status));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("http://{addr}"), seen)
}

fn apns_for(url: String) -> Apns {
    Apns::new(Some(ApnsConfig {
        key: p256::ecdsa::SigningKey::from_slice(&rand::random::<[u8; 32]>()).unwrap(),
        key_id: "KEY123".into(),
        team_id: "TEAM456".into(),
        topic: "com.skaymer.gryonixmail".into(),
        url_override: Some(url),
    }))
}

fn event(id: &str, title: &str, start: i64, end: i64, lead: i64) -> Value {
    json!({ "id": id, "title": title, "place": "Room 4", "calendar": "Work", "rgb": 0x3478F6, "start": start, "end": end, "lead": lead })
}

async fn sync(url: &str, start_token: &str, events: Vec<Value>) {
    let doc = json!({ "device_token": DEVICE, "sandbox": true, "start_token": start_token, "events": events });
    live_post(url, "sync", &doc.to_string()).await.expect("sync");
}

fn letter<'a>(account_id: &'a str, account_label: &'a str, sender: &'a str, subject: &'a str, preview: &'a str, uid: u32, count: usize) -> live::Arrived<'a> {
    live::Arrived { account_id, account_label, sender, subject, preview, mailbox: "INBOX", uid, count }
}

const NOW: i64 = 1_800_000_000;

#[tokio::test]
async fn events_are_stored_encrypted_and_the_list_replaces_the_old_one() {
    let (url, state) = start_relay().await;
    sync(&url, START_TOKEN, vec![event("a", "Secret dentist", NOW + 3600, NOW + 7200, 600), event("b", "Lunch", NOW + 9000, NOW + 10000, 300)]).await;
    assert_eq!(state.db.live_count(DEVICE), 2);
    let raw = state.db.live_raw(DEVICE, "a").unwrap();
    assert!(!String::from_utf8_lossy(&raw).contains("dentist"), "the title is encrypted on disk");

    // A new list drops what is not in it.
    sync(&url, START_TOKEN, vec![event("b", "Lunch", NOW + 9000, NOW + 10000, 300)]).await;
    assert_eq!(state.db.live_count(DEVICE), 1);

    live_post(&url, "clear", &json!({ "device_token": DEVICE }).to_string()).await.unwrap();
    assert_eq!(state.db.live_count(DEVICE), 0);
}

#[tokio::test]
async fn a_box_that_is_not_for_the_island_is_refused_and_bad_input_is_ignored() {
    let (url, state) = start_relay().await;
    // Sealed for another purpose (a registration's AAD): refused.
    let key: Value = reqwest::get(format!("{url}/v1/key")).await.unwrap().json().await.unwrap();
    let public = gryonixmailcore::sealed::PublicKeys::decode(key["key"].as_str().unwrap()).unwrap();
    let wrong = gryonixmailcore::sealed::seal(&public, b"{}", gryonixmailcore::push_client::REGISTER_AAD).unwrap();
    let resp = reqwest::Client::new().post(format!("{url}/v1/live/sync")).json(&json!({ "sealed": hex::encode(wrong) })).send().await.unwrap();
    assert_eq!(resp.status(), 400);
    let _ = LIVE_AAD;

    // A bad device token is refused; events with no end after their start are skipped.
    let bad = live_post(&url, "sync", &json!({ "device_token": "nothex", "events": [] }).to_string()).await;
    assert!(bad.is_err());
    sync(&url, "", vec![event("x", "Backwards", NOW + 100, NOW + 50, 60), event("", "No id", NOW, NOW + 10, 0)]).await;
    assert_eq!(state.db.live_count(DEVICE), 0);
}

#[tokio::test]
async fn the_activity_starts_lead_time_before_the_event_once_and_says_what_the_island_needs() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    // The event starts in 15 minutes; the island begins 10 minutes before.
    sync(&url, START_TOKEN, vec![event("ev-1", "Design review", NOW + 900, NOW + 4500, 600)]).await;

    // 14 minutes before the start: too early.
    assert_eq!(live::tick(&state.db, &apns, NOW + 60).await, 0);
    assert!(seen.lock().unwrap().is_empty());

    // 9 minutes before: it starts, with the push-to-start token and the activity topic.
    assert_eq!(live::tick(&state.db, &apns, NOW + 360).await, 1);
    {
        let seen = seen.lock().unwrap();
        let (headers, path, body) = &seen[0];
        assert_eq!(path, &format!("/3/device/{START_TOKEN}"));
        assert_eq!(headers["apns-push-type"], "liveactivity");
        assert_eq!(headers["apns-topic"], "com.skaymer.gryonixmail.push-type.liveactivity");
        assert_eq!(headers["apns-priority"], "10");
        let aps = &body["aps"];
        assert_eq!(aps["event"], "start");
        assert_eq!(aps["attributes-type"], "CalendarEventAttributes");
        assert_eq!(aps["attributes"]["eventID"], "ev-1");
        assert_eq!(aps["attributes"]["title"], "Design review");
        assert_eq!(aps["attributes"]["place"], "Room 4");
        assert_eq!(aps["attributes"]["rgb"], 0x3478F6);
        // Dates are seconds since 2001, what the phone decodes.
        assert_eq!(aps["attributes"]["start"], (NOW + 900 - 978_307_200) as f64);
        assert_eq!(aps["content-state"]["phase"], "soon");
        // Stale at the event's start: that is when the view turns to "now".
        assert_eq!(aps["stale-date"], NOW + 900);
        assert_eq!(aps["alert"]["title"], "Design review");
        assert!(aps["alert"]["body"].as_str().unwrap().contains("Room 4"));
    }

    // Not again.
    assert_eq!(live::tick(&state.db, &apns, NOW + 420).await, 0);
    assert_eq!(seen.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn an_event_already_under_way_starts_and_one_already_over_does_not() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    sync(&url, START_TOKEN, vec![event("on", "Under way", NOW - 600, NOW + 600, 600), event("over", "Over", NOW - 3000, NOW - 100, 600)]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW).await, 1);
    let seen = seen.lock().unwrap();
    assert_eq!(seen[0].2["aps"]["attributes"]["eventID"], "on");
    // Stale already, so the view reads "now" at once.
    assert!(seen[0].2["aps"]["stale-date"].as_i64().unwrap() > NOW);
}

#[tokio::test]
async fn nothing_starts_without_the_phones_start_token_and_it_starts_once_the_token_comes() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    sync(&url, "", vec![event("e", "Waiting", NOW + 100, NOW + 900, 600)]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW).await, 0);
    // The token arrives with the next list.
    sync(&url, START_TOKEN, vec![event("e", "Waiting", NOW + 100, NOW + 900, 600)]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW).await, 1);
    assert_eq!(seen.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn the_activity_is_ended_with_its_own_token_when_the_event_is_over() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    sync(&url, START_TOKEN, vec![event("e", "Meeting", NOW + 100, NOW + 1000, 600)]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW).await, 1); // started
    // The phone reports the token of the activity it got.
    live_post(&url, "token", &json!({ "device_token": DEVICE, "event_id": "e", "activity_token": ACTIVITY }).to_string()).await.unwrap();

    // During the event nothing is sent.
    assert_eq!(live::tick(&state.db, &apns, NOW + 500).await, 0);
    // At its end the activity ends.
    assert_eq!(live::tick(&state.db, &apns, NOW + 1001).await, 1);
    {
        let seen = seen.lock().unwrap();
        let (_, path, body) = &seen[1];
        assert_eq!(path, &format!("/3/device/{ACTIVITY}"));
        assert_eq!(body["aps"]["event"], "end");
        assert_eq!(body["aps"]["content-state"]["phase"], "over");
        assert!(body["aps"]["dismissal-date"].as_i64().unwrap() > 0);
    }
    // And once only.
    assert_eq!(live::tick(&state.db, &apns, NOW + 1100).await, 0);
}

#[tokio::test]
async fn an_activity_the_phone_started_itself_is_not_started_again_and_a_moved_event_may_start_again() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    sync(&url, START_TOKEN, vec![event("e", "Local", NOW + 100, NOW + 1000, 600)]).await;
    live_post(&url, "token", &json!({ "device_token": DEVICE, "event_id": "e", "activity_token": ACTIVITY }).to_string()).await.unwrap();
    assert_eq!(live::tick(&state.db, &apns, NOW).await, 0, "the phone began it already");
    assert!(seen.lock().unwrap().is_empty());

    // A token for an event the relay does not know is refused.
    let bad = live_post(&url, "token", &json!({ "device_token": DEVICE, "event_id": "nope", "activity_token": ACTIVITY }).to_string()).await;
    assert!(bad.is_err());

    // Moved to later: the list is the truth, and the new time starts it afresh.
    sync(&url, START_TOKEN, vec![event("e", "Local", NOW + 5000, NOW + 6000, 600)]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW + 4500).await, 1);
}

#[tokio::test]
async fn a_dead_start_token_is_forgotten_and_a_refusal_is_tried_a_few_times_then_dropped() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(410).await;
    let apns = apns_for(apns_url);
    sync(&url, START_TOKEN, vec![event("e", "Gone", NOW + 100, NOW + 1000, 600)]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW).await, 0);
    assert_eq!(seen.lock().unwrap().len(), 1);
    // The token is forgotten: no more tries until the phone sends a new one.
    assert_eq!(live::tick(&state.db, &apns, NOW + 10).await, 0);
    assert_eq!(seen.lock().unwrap().len(), 1);

    let (apns_url, seen) = fake_apns(500).await;
    let apns = apns_for(apns_url);
    sync(&url, START_TOKEN, vec![event("e", "Flaky", NOW + 100, NOW + 1000, 600)]).await;
    for i in 0..8 {
        live::tick(&state.db, &apns, NOW + i * 10).await;
    }
    assert_eq!(seen.lock().unwrap().len(), 5, "five tries, then the step is dropped");
}

#[tokio::test]
async fn an_island_only_before_the_event_ends_at_its_start() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    let mut only_before = event("b", "Before only", NOW + 600, NOW + 4200, 600);
    only_before["until"] = json!(NOW + 600);
    sync(&url, START_TOKEN, vec![only_before]).await;
    // It begins lead time before the start, as usual.
    assert_eq!(live::tick(&state.db, &apns, NOW + 100).await, 1);
    {
        let seen = seen.lock().unwrap();
        // The page still shows the event's real end.
        assert_eq!(seen[0].2["aps"]["attributes"]["end"], (NOW + 4200 - 978_307_200) as f64);
        assert_eq!(seen[0].2["aps"]["attributes"]["until"], (NOW + 600 - 978_307_200) as f64);
    }
    live_post(&url, "token", &json!({ "device_token": DEVICE, "event_id": "b", "activity_token": ACTIVITY }).to_string()).await.unwrap();
    // It ends when the event starts, not when it ends.
    assert_eq!(live::tick(&state.db, &apns, NOW + 601).await, 1);
    assert_eq!(seen.lock().unwrap()[1].2["aps"]["event"], "end");

    // An event that has already started, for a person who wants only the time before it: nothing.
    let mut late = event("l", "Late", NOW - 300, NOW + 3000, 600);
    late["until"] = json!(NOW - 300);
    sync(&url, START_TOKEN, vec![late]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW).await, 0);
}

/// A ring that was up on the phone already is told with its end as its start. It came a second time, a second before that end.
#[tokio::test]
async fn a_ring_the_phone_has_had_already_does_not_come_again_at_its_end() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    let mut ring = event("reminder|a|1", "Pills", NOW, NOW + 120, 0);
    ring["until"] = json!(NOW + 120);
    sync(&url, START_TOKEN, vec![ring]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW).await, 1);
    let mut had = event("reminder|a|1", "Pills", NOW + 120, NOW + 121, 0);
    had["until"] = json!(NOW + 120);
    sync(&url, START_TOKEN, vec![had]).await;
    for t in 1..130 {
        live::tick(&state.db, &apns, NOW + t).await;
    }
    assert_eq!(seen.lock().unwrap().iter().filter(|s| s.2["aps"]["event"] == "start").count(), 1);
}

#[tokio::test]
async fn the_notes_and_the_layout_of_the_island_reach_the_activity() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    let mut e = event("ev-n", "Material und Formgebung", NOW + 900, NOW + 4500, 600);
    e["notes"] = json!("Prof. Meier, Raum A 2.14");
    e["style"] = json!({ "fields": ["title", "place", "notes"], "tint": "calendar" });
    // Not an object: dropped, not passed on.
    let mut bad = event("ev-b", "Other", NOW + 900, NOW + 4500, 600);
    bad["style"] = json!("rm -rf");
    sync(&url, START_TOKEN, vec![e, bad]).await;
    assert_eq!(live::tick(&state.db, &apns, NOW + 360).await, 2);
    let seen = seen.lock().unwrap();
    let attributes = |id: &str| seen.iter().map(|(_, _, b)| b["aps"]["attributes"].clone()).find(|a| a["eventID"] == id).unwrap();
    let a = attributes("ev-n");
    assert_eq!(a["notes"], "Prof. Meier, Raum A 2.14");
    assert_eq!(a["style"]["fields"][2], "notes");
    let b = attributes("ev-b");
    assert!(b.get("style").is_none());
    assert!(b.get("notes").is_none());
}


#[tokio::test]
async fn new_mail_starts_the_island_for_the_phones_that_asked_and_ends_it_after_a_few_seconds() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    // The phone asks for mailbox "acct-1" and gives its start token for mail activities (not the calendar one).
    let doc = json!({ "device_token": DEVICE, "sandbox": true, "start_token": "", "mail_start_token": START_TOKEN,
                      "mail_accounts": ["acct-1", "acct-3"], "mail_only": ["acct-3"], "events": [] });
    live_post(&url, "sync", &doc.to_string()).await.expect("sync");

    // A letter for a mailbox nobody asked about: nothing.
    live::mail_arrived(&state.db, &apns, &letter("acct-2", "other@x", "Tom", "Slides", "", 7, 1), None, NOW).await;
    assert!(seen.lock().unwrap().is_empty());

    // A letter for the asked one: started at once, with who, what and where to open.
    let instead = live::mail_arrived(&state.db, &apns, &letter("acct-1", "me@x", "Anna", "Design review moved", "Could we move it to 14:00", 42, 2), None, NOW).await;
    assert!(instead.is_empty(), "this mailbox still gets its ordinary notification");
    {
        let seen = seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        let (headers, path, body) = &seen[0];
        assert_eq!(path, &format!("/3/device/{START_TOKEN}"));
        assert_eq!(headers["apns-push-type"], "liveactivity");
        let aps = &body["aps"];
        assert_eq!(aps["event"], "start");
        assert_eq!(aps["attributes-type"], "MailIslandAttributes");
        assert_eq!(aps["attributes"]["sender"], "Anna");
        assert_eq!(aps["attributes"]["subject"], "Design review moved");
        assert_eq!(aps["attributes"]["preview"], "Could we move it to 14:00");
        assert_eq!(aps["attributes"]["account"], "me@x");
        assert_eq!(aps["attributes"]["acct"], "acct-1");
        assert_eq!(aps["attributes"]["mailbox"], "INBOX");
        assert_eq!(aps["attributes"]["uid"], 42);
        assert_eq!(aps["attributes"]["count"], 2);
        // Wide from the start, with a sound, and asking the phone for the token that ends it.
        assert_eq!(aps["content-state"]["phase"], "shown");
        assert_eq!(aps["alert"]["sound"], "default");
        assert_eq!(aps["input-push-token"], 1);
        assert_eq!(aps["alert"]["title"], "Anna");
        assert_eq!(aps["alert"]["body"], "Design review moved");
    }

    // The calendar's own list does not wipe the mail activity, and the phone's token ends it later.
    sync(&url, "", vec![]).await;
    let id = format!("mail|acct-1|42|{NOW}");
    live_post(&url, "token", &json!({ "device_token": DEVICE, "event_id": id, "activity_token": ACTIVITY }).to_string()).await.unwrap();
    assert_eq!(live::tick(&state.db, &apns, NOW + 5).await, 0);
    assert_eq!(live::tick(&state.db, &apns, NOW + live::MAIL_SECONDS + 1).await, 1);
    let seen = seen.lock().unwrap();
    assert_eq!(seen[1].1, format!("/3/device/{ACTIVITY}"));
    assert_eq!(seen[1].2["aps"]["event"], "end");

    // A mailbox that wants only the island: told, so that no alert is sent beside it.
    drop(seen);
    let rows = live::mail_arrived(&state.db, &apns, &letter("acct-3", "me@x", "Tom", "Slides", "", 9, 1), None, NOW + 100).await;
    assert_eq!(rows.len(), 1);
    assert!(live::island_accepted(&state.db, &rows));
    // Until the phone confirms its island, a quiet notification is still owed.
    assert!(!live::island_confirmed(&state.db, &rows));
    let only_id = format!("mail|acct-3|9|{}", NOW + 100);
    live_post(&url, "token", &json!({ "device_token": DEVICE, "event_id": only_id, "activity_token": ACTIVITY }).to_string()).await.unwrap();
    assert!(live::island_confirmed(&state.db, &rows));

    // An empty list switches it off.
    let off = json!({ "device_token": DEVICE, "sandbox": true, "mail_accounts": [], "events": [] });
    live_post(&url, "sync", &off.to_string()).await.expect("sync");
    assert!(state.db.live_mail_devices("acct-1").is_empty());
}

#[tokio::test]
async fn a_refused_island_is_given_up_for_the_ordinary_notification() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(500).await;
    let apns = apns_for(apns_url);
    let doc = json!({ "device_token": DEVICE, "sandbox": true, "events": [], "mail_start_token": START_TOKEN,
                      "mail_accounts": ["acct-1"], "mail_only": ["acct-1"], "mail_sounds": { "acct-1": "gm-drop.caf" } });
    live_post(&url, "sync", &doc.to_string()).await.expect("sync");
    let rows = live::mail_arrived(&state.db, &apns, &letter("acct-1", "me@x", "Tom", "Slides", "", 9, 1), None, NOW).await;
    assert_eq!(rows.len(), 1);
    assert_eq!(seen.lock().unwrap()[0].2["aps"]["alert"]["sound"], "gm-drop.caf");
    assert!(!live::island_accepted(&state.db, &rows));
    // Given up: no second start after the notification went out.
    live::tick(&state.db, &apns, NOW + 5).await;
    assert_eq!(seen.lock().unwrap().iter().filter(|s| s.2["aps"]["event"] == "start").count(), 1);
}

#[tokio::test]
async fn an_ordinary_notice_rings_and_shows_a_banner() {
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    apns.alert(DEVICE, true, "acct-1", "00").await;
    let seen = seen.lock().unwrap();
    assert!(seen[0].2["aps"]["interruption-level"].is_null());
    assert_eq!(seen[0].2["aps"]["sound"], "default");
}

#[tokio::test]
async fn a_ring_is_sent_one_second_ahead_and_a_failed_try_waits_for_the_tenth_second() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(500).await;
    let apns = apns_for(apns_url);
    let at = NOW - NOW % 10 + 25;
    sync(&url, START_TOKEN, vec![event("r", "Ring", at, at + 120, 0)]).await;
    live::tick(&state.db, &apns, at - 2).await;
    assert_eq!(seen.lock().unwrap().len(), 0);
    live::tick(&state.db, &apns, at - 1).await;
    assert_eq!(seen.lock().unwrap().len(), 1);
    for s in 0..5 {
        live::tick(&state.db, &apns, at + s).await;
    }
    assert_eq!(seen.lock().unwrap().len(), 1);
    live::tick(&state.db, &apns, at + 5).await;
    assert_eq!(seen.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn a_letter_stays_for_as_long_as_the_phone_asked() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    let doc = json!({ "device_token": DEVICE, "sandbox": true, "start_token": "", "mail_start_token": START_TOKEN,
                      "mail_accounts": ["acct-1"], "mail_seconds": 120, "events": [] });
    live_post(&url, "sync", &doc.to_string()).await.expect("sync");
    live::mail_arrived(&state.db, &apns, &letter("acct-1", "me@x", "Anna", "Hi", "", 42, 1), None, NOW).await;
    assert_eq!(seen.lock().unwrap()[0].2["aps"]["stale-date"].as_i64(), Some(NOW + 120));
    let id = format!("mail|acct-1|42|{NOW}");
    live_post(&url, "token", &json!({ "device_token": DEVICE, "event_id": id, "activity_token": ACTIVITY }).to_string()).await.unwrap();
    assert_eq!(live::tick(&state.db, &apns, NOW + 110).await, 0);
    assert_eq!(live::tick(&state.db, &apns, NOW + 120).await, 1);
}

#[tokio::test]
async fn two_passes_at_once_start_an_island_once() {
    let (url, state) = start_relay().await;
    // Apple takes a moment to answer, as it does.
    let seen = Arc::new(Mutex::new(0));
    let app = Router::new().route("/3/device/{token}", post(|State(seen): State<Arc<Mutex<i32>>>| async move {
        *seen.lock().unwrap() += 1;
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        StatusCode::OK
    })).with_state(seen.clone());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let apns = apns_for(format!("http://{}", listener.local_addr().unwrap()));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    sync(&url, START_TOKEN, vec![event("e", "Once", NOW, NOW + 900, 0)]).await;
    tokio::join!(live::tick(&state.db, &apns, NOW), live::tick(&state.db, &apns, NOW));
    assert_eq!(*seen.lock().unwrap(), 1);
}

const PUSH: &str = "11112222333344445555666677778888111122223333444455556666777788aa";

#[tokio::test]
async fn an_important_senders_letter_comes_to_the_island_of_a_mailbox_that_does_not_use_it() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    let doc = json!({ "device_token": DEVICE, "sandbox": true, "start_token": "", "events": [], "mail_accounts": [], "mail_start_token": START_TOKEN,
                      "push_token": PUSH, "vip": ["Anna.Keller@Uni.example"], "vip_island": true, "quiet_newsletters": true });
    live_post(&url, "sync", &doc.to_string()).await.unwrap();
    let wishes = state.db.live_wishes(PUSH);
    assert_eq!((wishes.vip, wishes.island, wishes.quiet_news), (vec!["anna.keller@uni.example".to_string()], true, true));
    assert!(state.db.live_wishes("ff").vip.is_empty());

    let l = letter("acct-1", "me@x", "Anna", "Exam", "", 5, 1);
    assert!(live::mail_arrived(&state.db, &apns, &l, None, NOW).await.is_empty());
    assert!(seen.lock().unwrap().is_empty(), "an ordinary letter stays off the island");
    let rows = live::mail_arrived(&state.db, &apns, &l, Some(PUSH), NOW).await;
    assert_eq!(rows.len(), 1, "the island instead of the notification");
    assert_eq!(seen.lock().unwrap()[0].2["aps"]["alert"]["sound"], "default");

    // An older app that never heard of important senders does not wipe them.
    sync(&url, START_TOKEN, vec![]).await;
    assert_eq!(state.db.live_wishes(PUSH).vip.len(), 1);
}

#[tokio::test]
async fn a_device_with_a_letter_to_send_is_woken_once_at_its_second() {
    let (url, state) = start_relay().await;
    let (apns_url, seen) = fake_apns(200).await;
    let apns = apns_for(apns_url);
    let doc = json!({ "device_token": DEVICE, "sandbox": true, "start_token": "", "events": [], "push_token": PUSH, "wakes": [NOW + 5, NOW + 90] });
    live_post(&url, "sync", &doc.to_string()).await.unwrap();
    assert_eq!(live::tick(&state.db, &apns, NOW + 4).await, 0);
    assert_eq!(live::tick(&state.db, &apns, NOW + 5).await, 1);
    assert_eq!(live::tick(&state.db, &apns, NOW + 6).await, 0);
    {
        let seen = seen.lock().unwrap();
        assert_eq!(seen[0].1, format!("/3/device/{PUSH}"));
        assert_eq!(seen[0].0["apns-push-type"], "background");
        assert_eq!(seen[0].2, json!({ "aps": { "content-available": 1 }, "acct": "" }));
    }
    // Taken back: no wake.
    live_post(&url, "sync", &json!({ "device_token": DEVICE, "sandbox": true, "start_token": "", "events": [], "push_token": PUSH, "wakes": [] }).to_string()).await.unwrap();
    assert_eq!(live::tick(&state.db, &apns, NOW + 90).await, 0);
}
