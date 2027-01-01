//! Registrations on disk. The mailbox secret is encrypted with the master key
//! (XChaCha20-Poly1305, a fresh nonce per row, the row's identity as AAD), so
//! a copied database file is not a list of passwords.

use std::sync::Mutex;

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use rand::RngCore;
use rusqlite::{params, Connection, OptionalExtension};
use sha2::{Digest, Sha256};

pub struct Db {
    conn: Mutex<Connection>,
    master: [u8; 32],
    /// One pass over the islands at a time. A new letter makes its own pass beside the one of every second:
    /// both sent the same island, and the phone had it twice (2026-12-23).
    pub live_pass: tokio::sync::Mutex<()>,
}

#[derive(Debug, Clone)]
pub struct Registration {
    pub id: String,
    pub account_id: String,
    pub device_token: String,
    pub sandbox: bool,
    /// The decrypted registration payload (account settings and password).
    pub secret_json: String,
}

pub fn relay_id(device_token: &str, account_id: &str) -> String {
    hex::encode(Sha256::digest(format!("{device_token}\0{account_id}")))
}

pub fn token_hash(token: &str) -> String {
    hex::encode(Sha256::digest(token.as_bytes()))
}

impl Db {
    pub fn open(path: &str, master: [u8; 32]) -> rusqlite::Result<Self> {
        let conn = Connection::open(path)?;
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             CREATE TABLE IF NOT EXISTS registrations (
                id           TEXT PRIMARY KEY,
                account_id   TEXT NOT NULL,
                device_token TEXT NOT NULL,
                sandbox      INTEGER NOT NULL,
                manage_hash  TEXT NOT NULL,
                secret_enc   BLOB NOT NULL,
                created      INTEGER NOT NULL,
                last_push    INTEGER NOT NULL DEFAULT 0
             );
             CREATE TABLE IF NOT EXISTS live_devices (
                device_token TEXT PRIMARY KEY,
                sandbox      INTEGER NOT NULL,
                start_token  TEXT NOT NULL DEFAULT '',
                updated      INTEGER NOT NULL
             );
             CREATE TABLE IF NOT EXISTS live_events (
                id             TEXT PRIMARY KEY,
                device_token   TEXT NOT NULL,
                start          INTEGER NOT NULL,
                end            INTEGER NOT NULL,
                until          INTEGER NOT NULL,
                lead           INTEGER NOT NULL,
                state          INTEGER NOT NULL DEFAULT 0,
                attempts       INTEGER NOT NULL DEFAULT 0,
                activity_token TEXT NOT NULL DEFAULT '',
                body_enc       BLOB NOT NULL
             );
             CREATE TABLE IF NOT EXISTS live_mail (
                account_id   TEXT NOT NULL,
                device_token TEXT NOT NULL,
                PRIMARY KEY (account_id, device_token)
             );
             CREATE TABLE IF NOT EXISTS live_wakes (
                device_token TEXT NOT NULL,
                at           INTEGER NOT NULL,
                PRIMARY KEY (device_token, at)
             );",
        )?;
        // Added later: columns of tables that may already exist (the error of a second try is the answer).
        let _ = conn.execute("ALTER TABLE live_devices ADD COLUMN mail_start_token TEXT NOT NULL DEFAULT ''", []);
        let _ = conn.execute("ALTER TABLE live_mail ADD COLUMN only INTEGER NOT NULL DEFAULT 0", []);
        let _ = conn.execute("ALTER TABLE live_mail ADD COLUMN sound TEXT NOT NULL DEFAULT ''", []);
        let _ = conn.execute("ALTER TABLE live_devices ADD COLUMN mail_seconds INTEGER NOT NULL DEFAULT 20", []);
        // The device's ordinary push token (registrations are kept under it), its important senders and
        // whether newsletters come without a sound.
        let _ = conn.execute("ALTER TABLE live_devices ADD COLUMN push_token TEXT NOT NULL DEFAULT ''", []);
        let _ = conn.execute("ALTER TABLE live_devices ADD COLUMN vip_enc BLOB NOT NULL DEFAULT x''", []);
        let _ = conn.execute("ALTER TABLE live_devices ADD COLUMN quiet_news INTEGER NOT NULL DEFAULT 0", []);
        let _ = conn.execute("ALTER TABLE live_events ADD COLUMN kind TEXT NOT NULL DEFAULT 'event'", []);
        Ok(Self { conn: Mutex::new(conn), master, live_pass: tokio::sync::Mutex::new(()) })
    }

    fn cipher(&self) -> XChaCha20Poly1305 {
        XChaCha20Poly1305::new((&self.master).into())
    }

    fn encrypt(&self, id: &str, plaintext: &str) -> Vec<u8> {
        let mut nonce = [0u8; 24];
        rand::thread_rng().fill_bytes(&mut nonce);
        let body = self
            .cipher()
            .encrypt(XNonce::from_slice(&nonce), Payload { msg: plaintext.as_bytes(), aad: id.as_bytes() })
            .expect("encryption of a short message cannot fail");
        let mut out = nonce.to_vec();
        out.extend_from_slice(&body);
        out
    }

    fn decrypt(&self, id: &str, blob: &[u8]) -> Option<String> {
        if blob.len() < 24 + 16 {
            return None;
        }
        let plain = self
            .cipher()
            .decrypt(XNonce::from_slice(&blob[..24]), Payload { msg: &blob[24..], aad: id.as_bytes() })
            .ok()?;
        String::from_utf8(plain).ok()
    }

    pub fn count(&self) -> usize {
        self.conn
            .lock()
            .unwrap()
            .query_row("SELECT count(*) FROM registrations", [], |r| r.get::<_, i64>(0))
            .unwrap_or(0) as usize
    }

    pub fn count_for_device(&self, device_token: &str) -> usize {
        self.conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT count(*) FROM registrations WHERE device_token = ?1",
                [device_token],
                |r| r.get::<_, i64>(0),
            )
            .unwrap_or(0) as usize
    }

    /// Insert or replace. Returns the relay id.
    pub fn put(&self, reg: &Registration, manage_token: &str) -> String {
        let id = relay_id(&reg.device_token, &reg.account_id);
        let enc = self.encrypt(&id, &reg.secret_json);
        self.conn
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO registrations (id, account_id, device_token, sandbox, manage_hash, secret_enc, created)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, unixepoch())
                 ON CONFLICT(id) DO UPDATE SET sandbox = excluded.sandbox,
                    manage_hash = excluded.manage_hash, secret_enc = excluded.secret_enc",
                params![id, reg.account_id, reg.device_token, reg.sandbox as i32, token_hash(manage_token), enc],
            )
            .expect("write registration");
        id
    }

    /// Replace the stored secret of one registration (a newer refresh token), keeping everything else.
    pub fn update_secret(&self, id: &str, secret_json: &str) {
        let enc = self.encrypt(id, secret_json);
        let _ = self.conn.lock().unwrap().execute("UPDATE registrations SET secret_enc = ?2 WHERE id = ?1", params![id, enc]);
    }

    pub fn all(&self) -> Vec<Registration> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT id, account_id, device_token, sandbox, secret_enc FROM registrations")
            .unwrap();
        let rows = stmt
            .query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?, r.get::<_, i32>(3)?, r.get::<_, Vec<u8>>(4)?))
            })
            .unwrap()
            .filter_map(Result::ok)
            .collect::<Vec<_>>();
        drop(stmt);
        drop(conn);
        rows.into_iter()
            .filter_map(|(id, account_id, device_token, sandbox, blob)| {
                let secret_json = self.decrypt(&id, &blob)?;
                Some(Registration { id, account_id, device_token, sandbox: sandbox != 0, secret_json })
            })
            .collect()
    }

    /// Delete when the token matches. Returns whether a row went.
    pub fn remove_with_token(&self, device_token: &str, account_id: &str, manage_token: &str) -> Option<String> {
        let id = relay_id(device_token, account_id);
        let conn = self.conn.lock().unwrap();
        let stored: Option<String> = conn
            .query_row("SELECT manage_hash FROM registrations WHERE id = ?1", [&id], |r| r.get(0))
            .optional()
            .ok()
            .flatten();
        match stored {
            Some(hash) if hash == token_hash(manage_token) => {
                conn.execute("DELETE FROM registrations WHERE id = ?1", [&id]).ok()?;
                Some(id)
            }
            _ => None,
        }
    }

    pub fn remove(&self, id: &str) {
        let _ = self.conn.lock().unwrap().execute("DELETE FROM registrations WHERE id = ?1", [id]);
    }

    pub fn remove_device(&self, device_token: &str) -> Vec<String> {
        let ids: Vec<String> = {
            let conn = self.conn.lock().unwrap();
            let mut stmt = conn.prepare("SELECT id FROM registrations WHERE device_token = ?1").unwrap();
            stmt.query_map([device_token], |r| r.get(0)).unwrap().filter_map(Result::ok).collect()
        };
        for id in &ids {
            self.remove(id);
        }
        ids
    }

    /// The raw stored bytes, for tests that assert the password is not in them.
    pub fn raw_secret(&self, id: &str) -> Option<Vec<u8>> {
        self.conn
            .lock()
            .unwrap()
            .query_row("SELECT secret_enc FROM registrations WHERE id = ?1", [id], |r| r.get(0))
            .optional()
            .ok()
            .flatten()
    }
}

/// What a device wants of new mail, beyond what each mailbox is set to.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Wishes {
    /// The important senders, in lower case.
    pub vip: Vec<String>,
    /// Their letters may come to the island.
    pub island: bool,
    /// Newsletters come without a sound.
    pub quiet_news: bool,
}

// MARK: Events for the Dynamic Island

/// One event the phone wants on the Dynamic Island, as it sent it.
#[derive(Debug, Clone, PartialEq)]
pub struct LiveEvent {
    pub id: String,
    pub title: String,
    pub place: String,
    /// What the person wrote in the event's notes (a teacher, a room), cut short by the phone.
    pub notes: String,
    pub calendar: String,
    pub rgb: u32,
    /// How the person wants the island laid out: the app's own JSON, passed on to the activity as it is.
    pub style: Option<serde_json::Value>,
    pub start: i64,
    pub end: i64,
    /// When the island goes away: the event's end, or its start when the person wants it only before.
    pub until: i64,
    /// Seconds before the start at which the activity begins.
    pub lead: i64,
}

impl LiveEvent {
    fn to_json(&self) -> String {
        serde_json::json!({
            "id": self.id, "title": self.title, "place": self.place, "notes": self.notes, "calendar": self.calendar,
            "rgb": self.rgb, "style": self.style,
        })
        .to_string()
    }
}

/// What the scheduler has to do for one event right now.
#[derive(Debug, Clone, PartialEq)]
pub enum LiveStep {
    /// Begin the activity (push-to-start).
    Start,
    /// The event is over: take the activity off the screen.
    End,
}

#[derive(Debug, Clone)]
pub struct LiveDue {
    pub row: String,
    /// "event" (a calendar event) or "mail" (a letter that has just come).
    pub kind: String,
    pub step: LiveStep,
    pub device_token: String,
    pub sandbox: bool,
    pub start_token: String,
    pub activity_token: String,
    pub event: LiveEvent,
}

pub fn live_row_id(device_token: &str, event_id: &str) -> String {
    hex::encode(Sha256::digest(format!("live\0{device_token}\0{event_id}")))
}

impl Db {
    /// The phone's whole list of events replaces the one the relay had; an event that was already
    /// started keeps its state, so a new list does not start it twice.
    pub fn live_replace(&self, device_token: &str, sandbox: bool, start_token: &str, events: &[LiveEvent]) {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().expect("transaction");
        tx.execute(
            "INSERT INTO live_devices (device_token, sandbox, start_token, updated) VALUES (?1, ?2, ?3, unixepoch())
             ON CONFLICT(device_token) DO UPDATE SET sandbox = excluded.sandbox, updated = unixepoch(),
                start_token = CASE WHEN excluded.start_token = '' THEN live_devices.start_token ELSE excluded.start_token END",
            params![device_token, sandbox as i32, start_token],
        )
        .expect("write device");
        let mut keep = Vec::new();
        for e in events {
            let id = live_row_id(device_token, &e.id);
            let enc = self.encrypt(&id, &e.to_json());
            tx.execute(
                "INSERT INTO live_events (id, device_token, start, end, until, lead, body_enc) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                 ON CONFLICT(id) DO UPDATE SET start = excluded.start, end = excluded.end, until = excluded.until, lead = excluded.lead,
                    body_enc = excluded.body_enc,
                    -- a moved event is a new one: it may start again
                    state = CASE WHEN live_events.start <> excluded.start THEN 0 ELSE live_events.state END,
                    attempts = CASE WHEN live_events.start <> excluded.start THEN 0 ELSE live_events.attempts END",
                params![id, device_token, e.start, e.end, e.until, e.lead, enc],
            )
            .expect("write event");
            keep.push(id);
        }
        let mut stmt = tx.prepare("SELECT id FROM live_events WHERE device_token = ?1 AND kind = 'event'").unwrap();
        let have: Vec<String> = stmt.query_map([device_token], |r| r.get(0)).unwrap().filter_map(Result::ok).collect();
        drop(stmt);
        for id in have.into_iter().filter(|id| !keep.contains(id)) {
            tx.execute("DELETE FROM live_events WHERE id = ?1", [id]).ok();
        }
        tx.commit().expect("commit");
    }

    /// The phone began (or finished starting) an activity itself, or tells its token: no start push for
    /// it, and the token is what ends it.
    pub fn live_set_token(&self, device_token: &str, event_id: &str, activity_token: &str) -> bool {
        let id = live_row_id(device_token, event_id);
        self.conn
            .lock()
            .unwrap()
            .execute(
                "UPDATE live_events SET activity_token = ?2, state = CASE WHEN state = 0 THEN 1 ELSE state END WHERE id = ?1",
                params![id, activity_token],
            )
            .map(|n| n > 0)
            .unwrap_or(false)
    }

    /// Whether the start of this row was sent and accepted (or the phone said it is up).
    pub fn live_started(&self, row: &str) -> bool {
        self.conn
            .lock()
            .unwrap()
            .query_row("SELECT state > 0 FROM live_events WHERE id = ?1", [row], |r| r.get::<_, bool>(0))
            .unwrap_or(false)
    }

    /// Whether the phone has told the activity token of this row (its island is up).
    pub fn live_has_token(&self, row: &str) -> bool {
        self.conn
            .lock()
            .unwrap()
            .query_row("SELECT activity_token <> '' FROM live_events WHERE id = ?1", [row], |r| r.get::<_, bool>(0))
            .unwrap_or(false)
    }

    pub fn live_clear(&self, device_token: &str) {
        let conn = self.conn.lock().unwrap();
        let _ = conn.execute("DELETE FROM live_events WHERE device_token = ?1", [device_token]);
        let _ = conn.execute("DELETE FROM live_devices WHERE device_token = ?1", [device_token]);
        let _ = conn.execute("DELETE FROM live_wakes WHERE device_token = ?1", [device_token]);
    }

    /// What the device says beside its events: its ordinary push token, the senders that matter, whether
    /// newsletters are to be silent, and the moments it wants to be woken at to send a letter itself.
    /// The device's row is there already (`live_replace`).
    pub fn live_set_wishes(&self, device_token: &str, push_token: &str, vip: &[String], vip_island: bool, quiet_news: bool, wakes: &[i64]) {
        let enc = self.encrypt(&format!("vip\0{device_token}"), &serde_json::json!({ "list": vip, "island": vip_island }).to_string());
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().expect("transaction");
        // One device, one row: the app put on it anew has a new id but may keep the push token.
        tx.execute("UPDATE live_devices SET push_token = '' WHERE push_token = ?1 AND device_token <> ?2", params![push_token, device_token]).ok();
        tx.execute("UPDATE live_devices SET push_token = ?2, vip_enc = ?3, quiet_news = ?4 WHERE device_token = ?1",
                   params![device_token, push_token, enc, quiet_news as i32]).ok();
        tx.execute("DELETE FROM live_wakes WHERE device_token = ?1", [device_token]).ok();
        for at in wakes {
            tx.execute("INSERT OR IGNORE INTO live_wakes (device_token, at) VALUES (?1, ?2)", params![device_token, at]).ok();
        }
        tx.commit().expect("commit");
    }

    /// What the device with this push token wants of new mail.
    pub fn live_wishes(&self, push_token: &str) -> Wishes {
        let row: Option<(String, Vec<u8>, i32)> = self.conn.lock().unwrap()
            .query_row("SELECT device_token, vip_enc, quiet_news FROM live_devices WHERE push_token = ?1 AND push_token <> ''", [push_token],
                       |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .optional().ok().flatten();
        let Some((device, enc, quiet)) = row else { return Wishes::default() };
        let doc: serde_json::Value = self.decrypt(&format!("vip\0{device}"), &enc).and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default();
        Wishes {
            vip: serde_json::from_value(doc["list"].clone()).unwrap_or_default(),
            island: doc["island"].as_bool().unwrap_or(false),
            quiet_news: quiet != 0,
        }
    }

    /// The device with this push token, if it can start the island for a letter, and for how many seconds one stays.
    pub fn live_mail_device(&self, push_token: &str) -> Option<(String, i64)> {
        self.conn.lock().unwrap()
            .query_row("SELECT device_token, mail_seconds FROM live_devices WHERE push_token = ?1 AND push_token <> '' AND mail_start_token <> ''",
                       [push_token], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional().ok().flatten()
    }

    /// The devices to be woken now; each moment is given out once. One missed by more than ten minutes
    /// (the relay was off) is dropped: the device sends the letter when it next runs.
    pub fn live_wakes_due(&self, now: i64) -> Vec<(String, bool)> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare("SELECT DISTINCT d.push_token, d.sandbox FROM live_wakes w JOIN live_devices d ON d.device_token = w.device_token
                                     WHERE w.at <= ?1 AND w.at > ?1 - 600 AND d.push_token <> ''").unwrap();
        let out = stmt.query_map([now], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i32>(1)? != 0))).unwrap().filter_map(Result::ok).collect();
        let _ = conn.execute("DELETE FROM live_wakes WHERE at <= ?1", [now]);
        out
    }

    pub fn live_count(&self, device_token: &str) -> usize {
        self.conn
            .lock()
            .unwrap()
            .query_row("SELECT count(*) FROM live_events WHERE device_token = ?1", [device_token], |r| r.get::<_, i64>(0))
            .unwrap_or(0) as usize
    }

    pub fn live_forget_start_token(&self, device_token: &str) {
        let _ = self.conn.lock().unwrap().execute("UPDATE live_devices SET start_token = '' WHERE device_token = ?1", [device_token]);
    }

    pub fn live_forget_mail_token(&self, device_token: &str) {
        let _ = self.conn.lock().unwrap().execute("UPDATE live_devices SET mail_start_token = '' WHERE device_token = ?1", [device_token]);
    }

    /// The phone's list of mailboxes that may put new mail on the island, and its push-to-start token
    /// for that kind of activity. The whole list replaces the old one; an empty one switches it off.
    pub fn live_set_mail(&self, device_token: &str, sandbox: bool, mail_start_token: &str, mail_seconds: i64, accounts: &[(String, bool, String)]) {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().expect("transaction");
        tx.execute(
            "INSERT INTO live_devices (device_token, sandbox, mail_start_token, mail_seconds, updated) VALUES (?1, ?2, ?3, ?4, unixepoch())
             ON CONFLICT(device_token) DO UPDATE SET sandbox = excluded.sandbox, mail_seconds = excluded.mail_seconds, updated = unixepoch(),
                mail_start_token = CASE WHEN excluded.mail_start_token = '' THEN live_devices.mail_start_token ELSE excluded.mail_start_token END",
            params![device_token, sandbox as i32, mail_start_token, mail_seconds],
        )
        .expect("write device");
        tx.execute("DELETE FROM live_mail WHERE device_token = ?1", [device_token]).ok();
        for (a, only, sound) in accounts {
            tx.execute("INSERT OR REPLACE INTO live_mail (account_id, device_token, only, sound) VALUES (?1, ?2, ?3, ?4)",
                       params![a, device_token, *only as i32, sound]).ok();
        }
        tx.commit().expect("commit");
    }

    /// The phones that want the island for new mail of this mailbox (and can start one).
    /// With whether the person wants the island instead of the ordinary notification, and the sound
    /// the mailbox rings with ("" when the phone did not say), and for how many seconds a letter stays.
    pub fn live_mail_devices(&self, account_id: &str) -> Vec<(String, bool, String, i64)> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT m.device_token, m.only, m.sound, d.mail_seconds FROM live_mail m JOIN live_devices d ON d.device_token = m.device_token
                 WHERE m.account_id = ?1 AND d.mail_start_token <> ''",
            )
            .unwrap();
        stmt.query_map([account_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i32>(1)? != 0, r.get::<_, String>(2)?, r.get::<_, i64>(3)?)))
            .unwrap().filter_map(Result::ok).collect()
    }

    /// A letter for the island: shown from `now` for `seconds`, then ended. `e.title` is the subject,
    /// `e.place` the sender, `e.notes` the start of the text, `e.calendar` the mailbox.
    pub fn live_add_mail(&self, device_token: &str, e: &LiveEvent, now: i64, seconds: i64) {
        let id = live_row_id(device_token, &e.id);
        let enc = self.encrypt(&id, &e.to_json());
        let _ = self.conn.lock().unwrap().execute(
            "INSERT OR REPLACE INTO live_events (id, device_token, start, end, until, lead, state, attempts, activity_token, body_enc, kind)
             VALUES (?1, ?2, ?3, ?4, ?4, 0, 0, 0, '', ?5, 'mail')",
            params![id, device_token, now, now + seconds, enc],
        );
    }

    pub fn live_mark(&self, row: &str, state: i32) {
        let _ = self.conn.lock().unwrap().execute("UPDATE live_events SET state = ?2, attempts = 0 WHERE id = ?1", params![row, state]);
    }

    pub fn live_attempt(&self, row: &str) {
        let _ = self.conn.lock().unwrap().execute("UPDATE live_events SET attempts = attempts + 1 WHERE id = ?1", [row]);
    }

    /// Events that are over for long are forgotten.
    pub fn live_purge(&self, now: i64) {
        let _ = self.conn.lock().unwrap().execute("DELETE FROM live_events WHERE until < ?1", [now - 3600]);
    }

    /// What to do at `now`: begin the activities whose time has come (from `lead` seconds before the
    /// start until the end) and end the ones that were begun and are over. Five failed tries drop a step;
    /// after a failed one it is tried again only every ten seconds. A start is sent a second ahead: that
    /// is about what the push takes.
    pub fn live_due(&self, now: i64) -> Vec<LiveDue> {
        let rows = {
            let conn = self.conn.lock().unwrap();
            let mut stmt = conn
                .prepare(
                    "SELECT e.id, e.device_token, d.sandbox, CASE e.kind WHEN 'mail' THEN d.mail_start_token ELSE d.start_token END, e.activity_token, e.start, e.end, e.until, e.lead, e.state, e.body_enc, e.kind
                     FROM live_events e JOIN live_devices d ON d.device_token = e.device_token
                     WHERE e.attempts < 5 AND (e.attempts = 0 OR ?1 % 10 = 0) AND (
                        -- a row that ends as it begins is one the phone has had already
                        (e.state = 0 AND e.start - e.lead <= ?1 + 1 AND e.until > ?1 AND (e.until > e.start OR e.lead > 0) AND (CASE e.kind WHEN 'mail' THEN d.mail_start_token ELSE d.start_token END) <> '')
                        OR (e.state = 1 AND e.until <= ?1))",
                )
                .unwrap();
            stmt.query_map([now], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i32>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, i64>(5)?,
                    r.get::<_, i64>(6)?,
                    r.get::<_, i64>(7)?,
                    r.get::<_, i64>(8)?,
                    r.get::<_, i32>(9)?,
                    r.get::<_, Vec<u8>>(10)?,
                    r.get::<_, String>(11)?,
                ))
            })
            .unwrap()
            .filter_map(Result::ok)
            .collect::<Vec<_>>()
        };
        rows.into_iter()
            .filter_map(|(row, device_token, sandbox, start_token, activity_token, start, end, until, lead, state, blob, kind)| {
                let body: serde_json::Value = serde_json::from_str(&self.decrypt(&row, &blob)?).ok()?;
                let text = |k: &str| body[k].as_str().unwrap_or("").to_string();
                Some(LiveDue {
                    row,
                    kind,
                    step: if state == 0 { LiveStep::Start } else { LiveStep::End },
                    device_token,
                    sandbox: sandbox != 0,
                    start_token,
                    activity_token,
                    event: LiveEvent {
                        id: text("id"),
                        title: text("title"),
                        place: text("place"),
                        notes: text("notes"),
                        calendar: text("calendar"),
                        rgb: body["rgb"].as_u64().unwrap_or(0) as u32,
                        style: body.get("style").filter(|v| v.is_object()).cloned(),
                        start,
                        end,
                        until,
                        lead,
                    },
                })
            })
            .collect()
    }

    /// The stored bytes of an event, for tests that assert the title is not in them.
    pub fn live_raw(&self, device_token: &str, event_id: &str) -> Option<Vec<u8>> {
        self.conn
            .lock()
            .unwrap()
            .query_row("SELECT body_enc FROM live_events WHERE id = ?1", [live_row_id(device_token, event_id)], |r| r.get(0))
            .optional()
            .ok()
            .flatten()
    }
}
