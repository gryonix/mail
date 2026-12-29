//! Events on the Dynamic Island.
//!
//! The phone sends the relay the events it wants shown (title, place, time, how long before the start
//! the island should begin), sealed like a registration. When a time comes the relay tells Apple to
//! start a Live Activity on the phone (push-to-start), and when the event is over it ends it. Between
//! those two the island counts by itself: the activity shows timers, and turns "stale" at the start,
//! which its view reads as "now", so no push is needed in the middle.

use std::sync::Arc;
use std::time::Duration;

use axum::extract::State;
use axum::http::StatusCode;
use axum::Json;
use gryonixmailcore::sealed;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::apns::{now_secs, Apns, Outcome, LIVE_ATTRIBUTES, MAIL_ATTRIBUTES};
use crate::db::{Db, LiveEvent, LiveStep};
use crate::server::AppState;

/// More than this many events at once from one phone is a mistake or abuse.
const MAX_EVENTS: usize = 300;
/// The longest an activity may begin before its event: a day.
const MAX_LEAD: i64 = 24 * 3600;

type Reply = (StatusCode, Json<Value>);

fn fail(code: StatusCode, message: &str) -> Reply {
    (code, Json(json!({ "error": message })))
}

#[derive(Deserialize)]
pub struct Sealed {
    sealed: String,
}

fn open(s: &AppState, body: &Sealed) -> Result<Value, Reply> {
    let bytes = hex::decode(&body.sealed).map_err(|_| fail(StatusCode::BAD_REQUEST, "malformed"))?;
    let plain = sealed::open(&s.keys.secret, &bytes, gryonixmailcore::push_client::LIVE_AAD)
        .map_err(|_| fail(StatusCode::BAD_REQUEST, "could not open the box"))?;
    serde_json::from_slice(&plain).map_err(|_| fail(StatusCode::BAD_REQUEST, "malformed"))
}

fn hex_token(doc: &Value, key: &str, min: usize) -> Option<String> {
    let t = doc[key].as_str().unwrap_or("");
    (t.len() >= min && t.len() <= 400 && t.chars().all(|c| c.is_ascii_hexdigit())).then(|| t.to_string())
}

fn cut(text: &str, max: usize) -> String {
    text.chars().take(max).collect()
}

/// `POST /v1/live/sync`: the phone's events, its device token and its push-to-start token.
pub async fn sync(State(s): State<Arc<AppState>>, Json(body): Json<Sealed>) -> Result<Reply, Reply> {
    let doc = open(&s, &body)?;
    let device = hex_token(&doc, "device_token", 32).ok_or_else(|| fail(StatusCode::BAD_REQUEST, "bad device token"))?;
    // Empty is allowed: the phone may not have its push-to-start token yet.
    let start_token = if doc["start_token"].as_str().unwrap_or("").is_empty() {
        String::new()
    } else {
        hex_token(&doc, "start_token", 16).ok_or_else(|| fail(StatusCode::BAD_REQUEST, "bad start token"))?
    };
    // The mailboxes whose new mail may come to the island, with the phone's start token for that kind
    // of activity. Absent: the phone does not ask for it (and nothing it had is touched).
    if let Some(list) = doc["mail_accounts"].as_array() {
        let mail_token = if doc["mail_start_token"].as_str().unwrap_or("").is_empty() {
            String::new()
        } else {
            hex_token(&doc, "mail_start_token", 16).ok_or_else(|| fail(StatusCode::BAD_REQUEST, "bad mail start token"))?
        };
        // The ones that want only the island, with no ordinary notification beside it.
        let only: Vec<&str> = doc["mail_only"].as_array().map(|l| l.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
        // The sound each mailbox rings with: a file of the app's ("gm-drop.caf"), or "default".
        let sounds = &doc["mail_sounds"];
        let accounts: Vec<(String, bool, String)> = list.iter().filter_map(|a| a.as_str()).filter(|a| !a.is_empty() && a.len() <= 100).take(50)
            .map(|a| {
                let sound = sounds[a].as_str().filter(|s| s.len() <= 64 && s.chars().all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c)))
                    .unwrap_or("").to_string();
                (a.to_string(), only.contains(&a), sound)
            })
            .collect();
        // How long a letter stays, as the person chose; an older app does not say.
        let seconds = doc["mail_seconds"].as_i64().unwrap_or(MAIL_SECONDS).clamp(5, 3600);
        s.db.live_set_mail(&device, doc["sandbox"].as_bool().unwrap_or(false), &mail_token, seconds, &accounts);
    }
    let list = doc["events"].as_array().ok_or_else(|| fail(StatusCode::BAD_REQUEST, "no events"))?;
    if list.len() > MAX_EVENTS {
        return Err(fail(StatusCode::BAD_REQUEST, "too many events"));
    }
    let mut events = Vec::new();
    for e in list {
        let (start, end) = (e["start"].as_i64().unwrap_or(0), e["end"].as_i64().unwrap_or(0));
        let id = e["id"].as_str().unwrap_or("");
        if id.is_empty() || id.len() > 300 || start <= 0 || end <= start {
            continue;
        }
        events.push(LiveEvent {
            id: id.to_string(),
            title: cut(e["title"].as_str().unwrap_or(""), 200),
            place: cut(e["place"].as_str().unwrap_or(""), 200),
            notes: cut(e["notes"].as_str().unwrap_or(""), 400),
            calendar: cut(e["calendar"].as_str().unwrap_or(""), 100),
            rgb: e["rgb"].as_u64().unwrap_or(0) as u32 & 0xFFFFFF,
            // The layout is a small object; anything bigger is not one the app made.
            style: e.get("style").filter(|v| v.is_object() && v.to_string().len() <= 1200).cloned(),
            start,
            end,
            // Only before the event, or through it too: `until` is the start for the first.
            until: e["until"].as_i64().unwrap_or(end).clamp(start, end),
            lead: e["lead"].as_i64().unwrap_or(600).clamp(0, MAX_LEAD),
        });
    }
    s.db.live_replace(&device, doc["sandbox"].as_bool().unwrap_or(false), &start_token, &events);
    // Told by newer apps only; an older one leaves what it never knew of untouched.
    if doc.get("push_token").is_some() {
        let push = hex_token(&doc, "push_token", 32).unwrap_or_default();
        let vip: Vec<String> = doc["vip"].as_array().map(|l| l.iter().filter_map(Value::as_str).filter(|a| a.contains('@') && a.len() <= 254)
            .map(str::to_lowercase).take(500).collect()).unwrap_or_default();
        let wakes: Vec<i64> = doc["wakes"].as_array().map(|l| l.iter().filter_map(Value::as_i64).filter(|t| *t > 0).take(100).collect()).unwrap_or_default();
        s.db.live_set_wishes(&device, &push, &vip, doc["vip_island"].as_bool().unwrap_or(false), doc["quiet_newsletters"].as_bool().unwrap_or(false), &wakes);
    }
    Ok((StatusCode::OK, Json(json!({ "events": events.len() }))))
}

/// `POST /v1/live/token`: the phone has an activity for this event (started here or by the phone)
/// and this is the token that ends it.
pub async fn token(State(s): State<Arc<AppState>>, Json(body): Json<Sealed>) -> Result<Reply, Reply> {
    let doc = open(&s, &body)?;
    let device = hex_token(&doc, "device_token", 32).ok_or_else(|| fail(StatusCode::BAD_REQUEST, "bad device token"))?;
    let activity = hex_token(&doc, "activity_token", 16).ok_or_else(|| fail(StatusCode::BAD_REQUEST, "bad activity token"))?;
    let event = doc["event_id"].as_str().unwrap_or("");
    if s.db.live_set_token(&device, event, &activity) {
        Ok((StatusCode::OK, Json(json!({}))))
    } else {
        Err(fail(StatusCode::NOT_FOUND, "no such event"))
    }
}

/// `POST /v1/live/clear`: forget everything of this phone.
pub async fn clear(State(s): State<Arc<AppState>>, Json(body): Json<Sealed>) -> Result<Reply, Reply> {
    let doc = open(&s, &body)?;
    let device = hex_token(&doc, "device_token", 32).ok_or_else(|| fail(StatusCode::BAD_REQUEST, "bad device token"))?;
    s.db.live_clear(&device);
    Ok((StatusCode::NO_CONTENT, Json(json!({}))))
}

/// The words of the alert that goes with the start of an activity (shown when the phone is locked).
fn alert_for(e: &LiveEvent, now: i64) -> (String, String) {
    let mins = ((e.start - now).max(0) + 59) / 60;
    let body = if e.start <= now {
        e.place.clone()
    } else if e.place.is_empty() {
        format!("{mins} min")
    } else {
        format!("{mins} min · {}", e.place)
    };
    (e.title.clone(), body)
}

/// One pass: start what is due, end what is over. Returns how many pushes were sent.
pub async fn tick(db: &Db, apns: &Apns, now: i64) -> usize {
    let _pass = db.live_pass.lock().await;
    db.live_purge(now);
    let mut sent = 0;
    // A device that has a letter to send at this second ("Send Later") is woken; the push says nothing.
    for (push_token, sandbox) in db.live_wakes_due(now) {
        if apns.silent(&push_token, sandbox, "").await == Outcome::Sent {
            sent += 1;
        }
    }
    for due in db.live_due(now) {
        match due.step {
            LiveStep::Start if due.kind == "mail" => {
                // New mail: the sender, the subject and the start of the text, and who it came to.
                // `style` carries where the letter is (for the tap) and how many came.
                let extra = due.event.style.clone().unwrap_or_else(|| json!({}));
                let mut attributes = json!({
                    "eventID": due.event.id, "sender": due.event.place, "subject": due.event.title,
                    "preview": due.event.notes, "account": due.event.calendar, "rgb": due.event.rgb,
                    "received": due.event.start as f64 - 978_307_200.0,
                    "acct": extra["acct"], "mailbox": extra["mailbox"], "uid": extra["uid"],
                });
                if let Some(n) = extra["count"].as_i64() {
                    attributes["count"] = json!(n);
                }
                let stale = due.event.until;
                // The start itself opens the island wide, ringing with the mailbox's sound (the usual
                // one when an older app did not say). "shown": the app does not open it a second time.
                let sound = Some(extra["sound"].as_str().filter(|s| !s.is_empty()).unwrap_or("default"));
                let phase = "shown";
                match apns.live_start(&due.start_token, due.sandbox, MAIL_ATTRIBUTES, attributes, json!({ "phase": phase }), stale,
                                      &due.event.place, &due.event.title, sound).await {
                    Outcome::Sent => {
                        db.live_mark(&due.row, 1);
                        sent += 1;
                    }
                    Outcome::DeviceGone => db.live_forget_mail_token(&due.device_token),
                    Outcome::Failed(_) => db.live_attempt(&due.row),
                }
            }
            LiveStep::Start => {
                let (title, body) = alert_for(&due.event, now);
                let mut attributes = json!({
                    "eventID": due.event.id, "title": due.event.title, "place": due.event.place,
                    "calendar": due.event.calendar, "rgb": due.event.rgb,
                    "start": due.event.start as f64 - 978_307_200.0, "end": due.event.end as f64 - 978_307_200.0,
                    "until": due.event.until as f64 - 978_307_200.0,
                });
                if !due.event.notes.is_empty() {
                    attributes["notes"] = json!(due.event.notes);
                }
                if let Some(style) = &due.event.style {
                    attributes["style"] = style.clone();
                }
                // The activity is stale from its start on: before that the view counts down to it.
                let stale = due.event.start.max(now + 1);
                match apns.live_start(&due.start_token, due.sandbox, LIVE_ATTRIBUTES, attributes, json!({ "phase": "soon" }), stale, &title, &body, Some("default")).await {
                    Outcome::Sent => {
                        db.live_mark(&due.row, 1);
                        sent += 1;
                    }
                    Outcome::DeviceGone => db.live_forget_start_token(&due.device_token),
                    Outcome::Failed(_) => db.live_attempt(&due.row),
                }
            }
            LiveStep::End => {
                if due.activity_token.is_empty() {
                    // Nothing to end it with (the phone never said): the phone ends it itself when
                    // it next runs. Done as far as the relay is concerned.
                    db.live_mark(&due.row, 2);
                    continue;
                }
                match apns.live_end(&due.activity_token, due.sandbox, json!({ "phase": "over" })).await {
                    Outcome::Sent | Outcome::DeviceGone => {
                        db.live_mark(&due.row, 2);
                        sent += 1;
                    }
                    Outcome::Failed(_) => db.live_attempt(&due.row),
                }
            }
        }
    }
    sent
}

/// How long a letter stays on the island before it is taken off, when the phone does not say.
pub const MAIL_SECONDS: i64 = 20;

/// How long a phone that wants only the island has to say its island is up (it reports the activity's
/// token). A start Apple accepted is not always confirmed (the phone cannot reach the relay from
/// outside, the app was not woken) and now and then not shown: after this the letter is put quietly
/// into Notification Center, so it is not lost and does not ring over the island.
pub const MAIL_CONFIRM_SECONDS: u64 = 30;

/// The letter an island is started for.
#[derive(Clone, Copy)]
pub struct Arrived<'a> {
    pub account_id: &'a str,
    pub account_label: &'a str,
    pub sender: &'a str,
    pub subject: &'a str,
    pub preview: &'a str,
    pub mailbox: &'a str,
    pub uid: u32,
    /// How many came at once.
    pub count: usize,
}

/// New mail came to `account_id`: every phone that asked puts the newest letter on its island, and
/// the relay starts it at once (not at the next pass). Returns the rows of the phones that want the
/// island *instead of* the ordinary notification: the caller sends the alert at once if Apple took no
/// start (`island_accepted`), and also if none is confirmed in time (`island_confirmed`).
///
/// A letter from an important sender (`vip_of`: the push token of the device whose list names them) comes
/// to that device's island even where the mailbox itself does not use it, and always rings.
pub async fn mail_arrived(db: &Db, apns: &Apns, letter: &Arrived<'_>, vip_of: Option<&str>, now: i64) -> Vec<String> {
    let Arrived { account_id, account_label, sender, subject, preview, mailbox, uid, count } = *letter;
    let mut instead = Vec::new();
    let mut devices = db.live_mail_devices(account_id);
    if let Some((device, seconds)) = vip_of.and_then(|t| db.live_mail_device(t)) {
        if !devices.iter().any(|d| d.0 == device) {
            devices.push((device, true, String::new(), seconds));
        }
    }
    for (device, only, sound, seconds) in devices {
        let id = format!("mail|{account_id}|{uid}|{now}");
        if only {
            instead.push(crate::db::live_row_id(&device, &id));
        }
        db.live_add_mail(&device, &LiveEvent {
            id,
            title: cut(subject, 160),
            place: cut(sender, 120),
            notes: cut(preview, 200),
            calendar: cut(account_label, 100),
            rgb: 0x3478F6,
            style: Some(json!({ "acct": account_id, "mailbox": mailbox, "uid": uid, "count": count, "sound": sound })),
            start: now,
            end: now + seconds,
            until: now + seconds,
            lead: 0,
        }, now, seconds);
    }
    tick(db, apns, now).await;
    instead
}

/// Whether Apple accepted the start of any of these islands. If not, they are given up (no late start
/// beside the ordinary notification the caller sends instead).
pub fn island_accepted(db: &Db, rows: &[String]) -> bool {
    if rows.iter().any(|r| db.live_started(r)) {
        return true;
    }
    for r in rows {
        db.live_mark(r, 2);
    }
    false
}

/// Whether any of these islands was confirmed by its phone (its activity token came back).
pub fn island_confirmed(db: &Db, rows: &[String]) -> bool {
    rows.iter().any(|r| db.live_has_token(r))
}

/// Runs `tick` at every full second for as long as the relay lives: a ring is to come to the second.
pub fn spawn(db: Arc<Db>, apns: Arc<Apns>) {
    tokio::spawn(async move {
        loop {
            let past = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.subsec_millis());
            tokio::time::sleep(Duration::from_millis(1000 - past as u64)).await;
            if apns.is_configured() {
                tick(&db, &apns, now_secs()).await;
            }
        }
    });
}
