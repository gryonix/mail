//! gryonixmailcore — the whole mail client except its pixels.
//!
//! Everything that is the same on macOS, iOS and (later) anywhere else lives
//! here: IMAP, SMTP, MIME, the local cache. The Apple layer is a renderer over
//! this API, which is why it can stay thin.
//!
//! Three rules shape the API:
//! * The cache answers first. Every read has a `cached_*` form that touches no
//!   network, so a list opens instantly and offline.
//! * Passwords are never persisted here. They arrive through `unlock` from the
//!   platform Keychain and live only in memory.
//! * Connections are reused. An operation borrows a logged-in session from the
//!   pool and gives it back; only a broken one is thrown away.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use futures::future::BoxFuture;
use tokio::sync::Notify;

pub mod ai;
mod auth;
mod autoconfig;
mod caldav;
mod carddav;
mod calendar;
mod compose;
mod contacts;
mod error;
mod ews;
mod graph;
mod graph_calendar;
mod graph_people;
mod ical;
mod imap;
mod jmap;
mod mime;
mod model;
pub mod netpolicy;
mod notes;
mod ntlm;
mod pool;
mod quote;
mod remote;
pub mod push_client;
pub mod sealed;
mod server_search;
mod sender_check;
mod smtp;
mod smtp_client;
mod awaited;
mod readings;
mod files;
mod smime;
mod snooze;
mod store;
mod thread;
mod tls;
#[cfg(test)]
mod tls_tests;
pub use calendar::{CopyMark, CopyRefused, CopyStep, ReminderInput, ReminderRecord, calendar_is_conflict, CalendarEventInput, CalendarEventRecord, CalendarScope, CalendarSource};
pub use tls::{CertificateInfo, CertificateService};

pub use autoconfig::{discover_settings, suggest_account, suggest_ews_account, suggest_graph_account, suggest_jmap_account, suggest_settings, Suggestion};
pub use auth::oauth_secret;
pub use error::MailError;
pub use contacts::{contact_has_no_place, contact_photo_stays, keep_own_contact, ContactPhoto, MailContact, MailContacts};
pub use notes::{MailNote, MailNotes};
pub use quote::{html_without_quote, text_without_quote};
pub use files::{FileKind, LetterFile};
pub use readings::LetterReading;
pub use model::{
    AccountConfig, AccountLabel, AttachmentInfo, ConnectionSecurity, MailProtocol, MailboxInfo, MailboxRole, MessageBody, MessageHeader,
    MessageSort, MessageThread, OutgoingAttachment, OutgoingMessage, ReplyMode,
    TransferOutcome,
};

use pool::{Checkout, Lease, Pool};
use store::Store;

uniffi::setup_scaffolding!();

/// How many of the newest messages a sync pulls when the caller does not say.
pub const DEFAULT_SYNC_WINDOW: u32 = 200;

/// How many of the newest cached headers conversation grouping looks at.
///
/// Threading is union-find over a set, so it costs what the set costs; the set
/// used to be bounded by the sync window and now is not. Five thousand is two
/// orders of magnitude more than a screen and still nothing to group.
const THREAD_SCAN_WINDOW: u32 = 5_000;

/// How many of the account's newest letters an opened conversation is looked for in.
const CONVERSATION_SCAN: u32 = 20_000;

/// A folder's newest headers with those of Sent and Archive among them, newest first: what "Complete
/// Threads" groups.
fn completed(store: &Store, account_id: &str, mailbox: &str, limit: u32, others: u32) -> Result<Vec<MessageHeader>, MailError> {
    let mut headers = store.listed(account_id, mailbox, limit, 0, MessageSort::DateNewest, snooze::now())?;
    for role in [MailboxRole::Sent, MailboxRole::Archive] {
        if let Some(other) = store.mailbox_for_role(account_id, role)?.filter(|o| o != mailbox) {
            // A letter without an answer is in the inbox's own list already.
            let there: std::collections::HashSet<u32> = headers.iter().filter(|h| h.mailbox == other).map(|h| h.uid).collect();
            headers.extend(store.headers(account_id, &other, others, 0)?.into_iter().filter(|h| !there.contains(&h.uid)));
        }
    }
    // `group` keeps its input order, and a thread's order is newest first.
    headers.sort_by_key(|m| std::cmp::Reverse(m.date_unix));
    Ok(thread::without_copies(headers, &[mailbox]))
}

/// How many headers threading reads for a given page.
///
/// The floor is the window; above it the scan follows the page being asked
/// for, because a thread is several messages and a page of threads is
/// therefore several pages of messages. Eight is not a measurement of anything
/// — it is a fan-out generous enough that an ordinary mailbox fills the page,
/// and a page ending early looks exactly like the end of the folder, which is
/// the honest answer when the window is genuinely exhausted.
///
/// A free function and not a method: `#[uniffi::export]` refuses associated
/// functions, and an internal helper has no business being on the FFI surface
/// anyway.
fn thread_scan(limit: u32, offset: u32) -> u32 {
    let wanted = offset.saturating_add(limit).saturating_mul(8);
    THREAD_SCAN_WINDOW.max(wanted)
}

/// How many of the newest cached messages a flags-only refresh covers.
const FLAG_REFRESH_WINDOW: u32 = 500;

/// What one IMAP sync round trip produced.
enum SyncOutcome {
    Incremental { fresh: Vec<MessageHeader>, floor: u32, flags: Vec<(u32, bool, bool)> },
    Full { uidvalidity: u32, headers: Vec<MessageHeader> },
}

/// Longest a single `watch_mailbox` call parks on the server. RFC 2177 says to
/// re-issue IDLE at least every 29 minutes; well under that also means a
/// cancelled watch on the Swift side stops costing a connection promptly.
const MAX_WATCH: u64 = 20 * 60;

#[derive(uniffi::Object)]
pub struct MailEngine {
    /// One SQLite connection, serialised. Mail is bursty, not parallel; a pool
    /// here would buy nothing and cost a class of locking bugs.
    store: Mutex<Store>,
    /// account id → password, in memory only, for the life of the process.
    creds: RwLock<HashMap<String, String>>,
    /// Logged-in IMAP sessions waiting to be used again.
    sessions: Pool,
    /// How the current `watch_mailbox` for an account is told to let go. One
    /// watcher per account: without this, every folder the user clicks through
    /// leaves a connection parked on their server until it times out.
    watches: Mutex<HashMap<String, Arc<Notify>>>,
    /// Resolved JMAP sessions. A JMAP client is stateless HTTP, so this is a
    /// cache of the session document, not a pool.
    jmap_clients: Mutex<HashMap<String, Arc<remote::Remote>>>,
    /// The Email state each JMAP account had at its last sync — what a push
    /// event is compared with to tell news from an echo.
    jmap_states: Mutex<HashMap<String, String>>,
    /// Calendar-server clients (CalDAV), by account: HTTP with the home of the
    /// account's calendars already found.
    caldav_clients: Mutex<HashMap<String, Arc<caldav::Client>>>,
    /// The same for the address books (CardDAV).
    people_books: Mutex<HashMap<String, Arc<contacts::Books>>>,
    /// The reply attribution line in the person's language, e.g.
    /// `{date}, {who} wrote:`; set by the app at launch.
    attribution: RwLock<String>,
    /// Messages the person has just moved or deleted: (account, folder, uid) and when.
    /// A sync that was already running when they did it read the folder BEFORE and
    /// writes its rows back AFTER — without this the message comes back from the dead
    /// in the cache (until the next sync notices) minutes after it was deleted.
    removed: Mutex<HashMap<(String, String, u32), std::time::Instant>>,
    /// Encrypted letters the app has opened: what was inside, in memory only and never on the disk.
    opened: Mutex<Vec<Opened>>,
}

struct Opened {
    letter: (String, String, u32),
    raw: Vec<u8>,
    body: MessageBody,
    encrypted: bool,
}

/// How many opened letters are kept.
const MAX_OPENED: usize = 60;

const REMOVED_FOR: std::time::Duration = std::time::Duration::from_secs(30 * 60);

/// Bookkeeping for messages the person just moved or deleted (not exported).
impl MailEngine {
    fn opened_letter<T>(&self, account_id: &str, mailbox: &str, uid: u32, take: impl Fn(&Opened) -> T) -> Option<T> {
        let opened = self.opened.lock().unwrap();
        opened.iter().find(|o| o.letter.2 == uid && o.letter.0 == account_id && o.letter.1 == mailbox).map(take)
    }

    fn mark_removed(&self, account_id: &str, mailbox: &str, uid: u32) {
        let mut m = self.removed.lock().unwrap();
        m.retain(|_, at| at.elapsed() < REMOVED_FOR);
        m.insert((account_id.to_string(), mailbox.to_string(), uid), std::time::Instant::now());
    }

    fn unmark_removed(&self, account_id: &str, mailbox: &str, uid: u32) {
        self.removed.lock().unwrap().remove(&(account_id.to_string(), mailbox.to_string(), uid));
    }

    /// `headers` without the ones the person removed while the sync was running.
    fn without_removed(&self, headers: Vec<MessageHeader>) -> Vec<MessageHeader> {
        let mut m = self.removed.lock().unwrap();
        if m.is_empty() {
            return headers;
        }
        m.retain(|_, at| at.elapsed() < REMOVED_FOR);
        headers
            .into_iter()
            .filter(|h| !m.contains_key(&(h.account_id.clone(), h.mailbox.clone(), h.uid)))
            .collect()
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// `db_path` is a file the app owns (Application Support), or ":memory:".
    #[uniffi::constructor]
    pub fn new(db_path: String) -> Result<Arc<Self>, MailError> {
        Ok(Arc::new(Self {
            store: Mutex::new(Store::open(&db_path)?),
            creds: RwLock::new(HashMap::new()),
            sessions: Pool::new(),
            watches: Mutex::new(HashMap::new()),
            jmap_clients: Mutex::new(HashMap::new()),
            jmap_states: Mutex::new(HashMap::new()),
            caldav_clients: Mutex::new(HashMap::new()),
            people_books: Mutex::new(HashMap::new()),
            attribution: RwLock::new(String::new()),
            removed: Mutex::new(HashMap::new()),
            opened: Mutex::new(Vec::new()),
        }))
    }

    /// Hand the engine a password read from the Keychain. Nothing that talks to
    /// a server works before this is called for that account.
    pub fn unlock(&self, account_id: String, password: String) {
        // Anything pooled was authenticated with whatever came before, which
        // may be exactly the password the user just corrected.
        self.sessions.evict(&account_id);
        self.jmap_clients.lock().unwrap().remove(&account_id);
        self.caldav_clients.lock().unwrap().remove(&account_id);
        self.people_books.lock().unwrap().remove(&account_id);
        self.creds.write().unwrap().insert(account_id, password);
    }

    /// A password for the account's calendar when it differs from the mail one
    /// (a separate app password, say). An empty one takes it away: the mail
    /// password is tried again.
    pub fn calendar_unlock(&self, account_id: String, password: String) {
        self.caldav_clients.lock().unwrap().remove(&account_id);
        self.people_books.lock().unwrap().remove(&account_id);
        let key = format!("cal:{account_id}");
        if password.is_empty() {
            self.creds.write().unwrap().remove(&key);
        } else {
            self.creds.write().unwrap().insert(key, password);
        }
    }

    /// What Microsoft gave for the contacts of a mailbox, allowed apart from its mail and its calendar. Empty: none.
    pub fn contacts_unlock(&self, account_id: String, password: String) {
        let key = format!("con:{account_id}");
        if password.is_empty() {
            self.creds.write().unwrap().remove(&key);
        } else {
            self.creds.write().unwrap().insert(key, password);
        }
    }

    /// The wording of "X wrote:" above a quote, with `{date}` and `{who}` in it.
    pub fn set_attribution_template(&self, template: String) {
        *self.attribution.write().unwrap() = template;
    }

    pub fn is_unlocked(&self, account_id: String) -> bool {
        self.creds.read().unwrap().contains_key(&account_id)
    }

    /// Prove the settings work before anything is written down: this is what
    /// the "Add account" sheet calls, and its error is what the user reads.
    pub async fn verify_account(
        &self,
        config: AccountConfig,
        password: String,
    ) -> Result<(), MailError> {
        if config.protocol != MailProtocol::Imap {
            let client = remote::Remote::connect(&config, &password).await?;
            return client.mailboxes().await.map(|_| ());
        }
        let mut session =
            imap::connect_account(&config, &password).await?;
        let result = imap::list_mailboxes(&mut session).await.map(|_| ());
        let _ = session.logout().await;
        result
    }

    /// Verify, then store. An account that never connected is never saved —
    /// half-working accounts are the main source of "why is my mail broken".
    pub async fn add_account(
        &self,
        config: AccountConfig,
        password: String,
    ) -> Result<(), MailError> {
        self.verify_account(config.clone(), password.clone()).await?;
        let mut config = config;
        // Exchange knows who the mailbox belongs to; nobody has to type it in.
        if config.display_name.trim().is_empty()
            && matches!(config.protocol, MailProtocol::Ews | MailProtocol::Graph)
        {
            if let Ok(client) = remote::Remote::connect(&config, &password).await {
                if let Some(name) = client.own_name(&config.email).await {
                    config.display_name = name;
                }
            }
        }
        self.store.lock().unwrap().upsert_account(&config)?;
        self.unlock(config.id, password);
        Ok(())
    }

    /// Change how an existing account connects: protocol, servers, ports, login,
    /// address. The new settings are tried first — with `password` if one is
    /// given, else with the one already unlocked — and nothing is written down
    /// unless they work. When the server itself changed (another protocol,
    /// host, login or address), what was cached from the old one is dropped
    /// and read again: its UIDs and ids mean nothing to the new one. The
    /// account's name, place in the list and delivery choice stay.
    pub async fn update_account(
        &self,
        config: AccountConfig,
        password: Option<String>,
    ) -> Result<(), MailError> {
        let old = self
            .store
            .lock()
            .unwrap()
            .accounts()?
            .into_iter()
            .find(|a| a.id == config.id)
            .ok_or_else(|| MailError::NotFound { what: "account".to_string() })?;
        // Only "use as calendar / reminders" or the addresses to send as changed: the mail's sign-in has nothing to do with it.
        let switched = AccountConfig {
            use_calendar: config.use_calendar, use_reminders: config.use_reminders, aliases: config.aliases.clone(), ..old.clone()
        };
        if password.as_deref().unwrap_or("").is_empty() && switched == config {
            return self.store.lock().unwrap().upsert_account(&config);
        }
        let password = match password.filter(|p| !p.is_empty()) {
            Some(p) => p,
            None => self.creds.read().unwrap().get(&config.id).cloned().ok_or_else(|| MailError::Auth {
                message: "enter the password to check the new settings".to_string(),
            })?,
        };
        self.verify_account(config.clone(), password.clone()).await?;

        let other_server = old.protocol != config.protocol
            || old.imap_host != config.imap_host
            || old.jmap_url != config.jmap_url
            || old.login != config.login
            || !old.email.eq_ignore_ascii_case(&config.email);
        {
            let store = self.store.lock().unwrap();
            if other_server {
                store.clear_account_cache(&config.id)?;
            }
            // Another calendar address or login: where the calendars were found
            // may no longer be the place.
            if old.calendar_server != config.calendar_server || old.calendar_login != config.calendar_login {
                store.forget_calendar_home(&config.id)?;
            }
            store.upsert_account(&config)?;
        }
        self.jmap_states.lock().unwrap().remove(&config.id);
        // Drops pooled sessions and the JMAP client, and takes the password.
        self.unlock(config.id, password);
        Ok(())
    }

    /// The certificate one of an account's servers shows, in the mode the
    /// account is set to, for the person to look at and decide whether to trust
    /// it (`trusted_cert` then carries its `sha256`). Nothing is sent but the handshake.
    pub async fn server_certificate(
        &self,
        config: AccountConfig,
        service: CertificateService,
    ) -> Result<CertificateInfo, MailError> {
        match service {
            CertificateService::Imap => tls::imap_certificate(&config.imap_host, config.imap_port, config.imap_security).await,
            CertificateService::Smtp => smtp_client::certificate(&config).await,
            CertificateService::Https => {
                let raw = config.jmap_url.trim();
                if raw.is_empty() {
                    return Err(MailError::Protocol { message: "enter the server address first".into() });
                }
                let with = if raw.contains("://") { raw.to_string() } else { format!("https://{raw}") };
                let url = reqwest::Url::parse(&with)
                    .map_err(|_| MailError::Protocol { message: format!("not a server address: {raw}") })?;
                let host = url.host_str().unwrap_or_default().to_string();
                let port = url.port_or_known_default().unwrap_or(443);
                tls::https_certificate(&host, port).await
            }
        }
    }

    pub fn accounts(&self) -> Result<Vec<AccountConfig>, MailError> {
        self.store.lock().unwrap().accounts()
    }

    /// Removes the account and everything cached for it.
    pub fn delete_account(&self, account_id: String) -> Result<(), MailError> {
        self.store.lock().unwrap().delete_account(&account_id)?;
        self.creds.write().unwrap().remove(&account_id);
        self.creds.write().unwrap().remove(&format!("cal:{account_id}"));
        self.creds.write().unwrap().remove(&format!("con:{account_id}"));
        self.sessions.evict(&account_id);
        self.jmap_clients.lock().unwrap().remove(&account_id);
        self.jmap_states.lock().unwrap().remove(&account_id);
        self.caldav_clients.lock().unwrap().remove(&account_id);
        self.people_books.lock().unwrap().remove(&account_id);
        Ok(())
    }

    // MARK: - Folders

    pub fn cached_mailboxes(&self, account_id: String) -> Result<Vec<MailboxInfo>, MailError> {
        self.store.lock().unwrap().mailboxes(&account_id)
    }

    pub async fn sync_mailboxes(&self, account_id: String) -> Result<Vec<MailboxInfo>, MailError> {
        if self.is_jmap(&account_id)? {
            let remote = self.jmap(&account_id, |c| async move { c.mailboxes().await }).await?;
            let infos: Vec<MailboxInfo> = remote.iter().map(|r| r.info.clone()).collect();
            let pairs: Vec<(String, String)> =
                remote.iter().map(|r| (r.info.name.clone(), r.id.clone())).collect();
            let mut store = self.store.lock().unwrap();
            store.replace_mailboxes(&account_id, &infos)?;
            store.set_jmap_mailboxes(&account_id, &pairs)?;
            return store.mailboxes(&account_id);
        }
        let boxes = self
            .with_session(&account_id, |lease| {
                Box::pin(async move { imap::list_mailboxes(&mut lease.session).await })
            })
            .await?;

        let mut store = self.store.lock().unwrap();
        store.replace_mailboxes(&account_id, &boxes)?;
        store.mailboxes(&account_id)
    }

    // MARK: - Messages

    /// Pull the newest `window` messages of a folder into the cache. Returns
    /// how many rows the cache gained or refreshed.
    pub async fn sync_messages(
        &self,
        account_id: String,
        mailbox: String,
        window: u32,
    ) -> Result<u32, MailError> {
        let window = if window == 0 { DEFAULT_SYNC_WINDOW } else { window };
        if self.is_jmap(&account_id)? {
            return self.jmap_sync(&account_id, &mailbox, window).await;
        }
        // What is cached decides how much has to be asked. With a known
        // UIDVALIDITY and at least one cached message the folder is brought up
        // to date from where it left off — new headers plus a flags-only pass —
        // and the whole window is read only for a folder never synced, or one
        // the server renumbered.
        let (known_validity, newest, floor) = {
            let store = self.store.lock().unwrap();
            (
                store.uidvalidity(&account_id, &mailbox)?,
                store.newest_uid(&account_id, &mailbox)?,
                store.uid_floor(&account_id, &mailbox, FLAG_REFRESH_WINDOW)?,
            )
        };
        let id = account_id.clone();
        let folder = mailbox.clone();

        let outcome = self
            .with_session(&account_id, move |lease| {
                Box::pin(async move {
                    // Always a fresh SELECT here, even when the folder is
                    // already selected: EXISTS is the whole point of the call.
                    lease.mailbox = None;
                    let selected = imap::select(&mut lease.session, &folder).await?;
                    lease.mailbox = Some(folder.clone());
                    if let (Some(newest), Some(floor)) = (newest, floor) {
                        if known_validity != 0 && known_validity == selected.uidvalidity {
                            let fresh =
                                imap::fetch_headers_after(&mut lease.session, &id, &folder, newest)
                                    .await?;
                            let flags = imap::fetch_flags_from(&mut lease.session, floor).await?;
                            return Ok(SyncOutcome::Incremental {
                                fresh,
                                floor,
                                flags,
                            });
                        }
                    }
                    let headers = imap::fetch_headers(
                        &mut lease.session,
                        &id,
                        &folder,
                        selected.exists,
                        window,
                    )
                    .await?;
                    Ok(SyncOutcome::Full { uidvalidity: selected.uidvalidity, headers })
                })
            })
            .await?;

        let mut store = self.store.lock().unwrap();
        let gained = match outcome {
            SyncOutcome::Incremental { fresh, floor, flags } => {
                let kept = self.without_removed(fresh);
                store.upsert_headers(&kept)?;
                store.apply_flag_snapshot(&account_id, &mailbox, floor, &flags)?;
                kept.len() as u32
            }
            SyncOutcome::Full { uidvalidity, headers } => {
                store.check_uidvalidity(&account_id, &mailbox, uidvalidity)?;
                store.upsert_headers(&self.without_removed(headers.clone()))?;
                // Only prune inside the window we actually looked at: anything
                // older was not listed because we did not ask, not because it
                // is gone.
                if headers.len() as u32 >= window {
                    let live: Vec<u32> = headers.iter().map(|h| h.uid).collect();
                    let oldest = live.iter().copied().min().unwrap_or(0);
                    if oldest > 0 {
                        store.prune_missing(&account_id, &mailbox, &live)?;
                    }
                }
                headers.len() as u32
            }
        };
        store.refresh_counts(&account_id, &mailbox)?;
        Ok(gained)
    }

    // MARK: - Push relay (optional)

    /// Register this mailbox with a push relay so mail arrives instantly.
    /// Returns the token that removes it again. The caller has shown the
    /// person the warning first: the relay is given the mailbox's password.
    pub async fn push_register(
        &self,
        account_id: String,
        server_url: String,
        device_token: String,
        sandbox: bool,
        detail: String,
        key_hex: String,
        oauth_json: String,
        bell_url: String,
    ) -> Result<String, MailError> {
        let (config, password) = self.credentials(&account_id)?;
        let detail = push_client::Detail::parse(&detail)
            .ok_or_else(|| MailError::Protocol { message: "unknown push detail".into() })?;
        // A Microsoft sign-in has no password to hand over: the app passes its refresh token and
        // client id (`oauth_json`, empty for every other mailbox).
        if !oauth_json.trim().is_empty() {
            return push_client::register_oauth(&server_url, &config, &device_token, sandbox, detail, &key_hex, &oauth_json, &bell_url).await;
        }
        push_client::register(&server_url, &config, &password, &device_token, sandbox, detail, &key_hex, &bell_url).await
    }

    pub async fn push_unregister(
        &self,
        account_id: String,
        server_url: String,
        device_token: String,
        manage_token: String,
    ) -> Result<(), MailError> {
        push_client::unregister(&server_url, &account_id, &device_token, &manage_token).await
    }

    /// Events for the Dynamic Island, to the push relay: `what` is `sync` (the list of events and the
    /// phone's tokens), `token` (the token of a running activity) or `clear`. The words in the list
    /// travel sealed, like a registration.
    pub async fn live_post(&self, server_url: String, what: String, payload_json: String) -> Result<(), MailError> {
        push_client::live_post(&server_url, &what, &payload_json).await
    }

    // MARK: - Follow up

    /// Letters the person sent at least `min_days` ago (and at most 30) that
    /// nobody has answered, newest first — "Follow Up" suggestions. Judged only
    /// from what is cached, so it never touches the network.
    pub fn unanswered_sent(&self, account_id: String, min_days: u32, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let store = self.store.lock().unwrap();
        let Some(sent) = store.mailbox_for_role(&account_id, MailboxRole::Sent)? else { return Ok(vec![]) };
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        store.unanswered(&account_id, &sent, now, min_days as i64 * 86_400, 30 * 86_400, limit)
    }

    // MARK: - Translation cache (the model itself runs on the device)

    /// The readable text of a message (line breaks kept, cut to `ai::MAX_INPUT_CHARS`),
    /// for a translator that runs on the device itself.
    pub async fn message_plain_text(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
    ) -> Result<String, MailError> {
        let body = self.message_body(account_id, mailbox, uid).await?;
        Ok(mime::plain_text_keep_lines(&body, ai::MAX_INPUT_CHARS))
    }

    /// Keep a translation made outside the core (by the model on the phone), so
    /// it is cached like any other.
    pub fn save_translation(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        lang: String,
        model: String,
        text: String,
    ) -> Result<(), MailError> {
        // What came encrypted is not written down open.
        if self.opened_letter(&account_id, &mailbox, uid, |o| o.encrypted) == Some(true) {
            return Ok(());
        }
        self.store.lock().unwrap().put_translation(&account_id, &mailbox, uid, &lang, &model, &text)
    }

    /// The readable text of a message **if its body is already cached** — no
    /// network, so a list can summarize what it has without downloading mail.
    pub fn cached_plain_text(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        max_chars: u32,
    ) -> Result<Option<String>, MailError> {
        let cached = self.store.lock().unwrap().cached_body(&account_id, &mailbox, uid)?;
        Ok(cached.map(|b| mime::plain_text_keep_lines(&b, max_chars as usize)))
    }

    /// What this letter answers: the letter the conversation began with and the one right before it (one
    /// entry when they are the same), oldest first. Empty for a letter that answers nothing, or whose
    /// earlier letters are not in this mailbox.
    pub async fn earlier_letters(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        max_chars: u32,
    ) -> Result<Vec<model::EarlierLetter>, MailError> {
        let (found, own) = {
            let store = self.store.lock().unwrap();
            let Some(header) = store.header(&account_id, &mailbox, uid)? else { return Ok(vec![]) };
            let ids: Vec<&str> = header
                .references
                .split_whitespace()
                .chain(header.in_reply_to.split_whitespace())
                .filter(|id| !id.is_empty() && *id != header.message_id)
                .collect();
            // The first and the last few: a long conversation names dozens.
            let mut wanted: Vec<&str> = ids.iter().take(3).chain(ids.iter().rev().take(4)).copied().collect();
            wanted.sort_unstable();
            wanted.dedup();
            let mut found = store.with_message_ids(&account_id, &wanted)?;
            found.retain(|h| h.date_unix <= header.date_unix);
            let config = store.account(&account_id)?;
            let mut own = vec![config.email.to_lowercase()];
            own.extend(config.aliases.iter().map(|a| a.email.to_lowercase()));
            (found, own)
        };
        let mut picked = Vec::new();
        if let Some(first) = found.first() {
            picked.push(first.clone());
        }
        if found.len() > 1 {
            picked.extend(found.last().cloned());
        }
        let mut out = Vec::new();
        for h in picked {
            // One that cannot be fetched now is left out: the others still say what it is about.
            let Ok(body) = self.message_body(account_id.clone(), h.mailbox.clone(), h.uid).await else { continue };
            out.push(model::EarlierLetter {
                subject: h.subject,
                from: if h.from_name.trim().is_empty() { h.from_addr.clone() } else { h.from_name },
                mine: own.contains(&h.from_addr.to_lowercase()),
                text: mime::plain_text_keep_lines(&body, max_chars as usize),
            });
        }
        Ok(out)
    }

    /// Everybody who sends newsletters to this mailbox, those who write most first. Read from what is on this
    /// device; no server is asked.
    pub fn newsletters(&self, account_id: String, since: i64) -> Result<Vec<mime::Newsletter>, MailError> {
        mime::newsletters(&self.store, &account_id, since)
    }

    /// Whether the message came from a mailing list and how to leave it. Uses the
    /// raw message the body fetch already cached; asks the server only if it has not.
    pub async fn unsubscribe_info(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
    ) -> Result<Option<mime::UnsubscribeInfo>, MailError> {
        let mut raw = self.store.lock().unwrap().cached_raw(&account_id, &mailbox, uid)?;
        if raw.is_none() {
            self.message_body(account_id.clone(), mailbox.clone(), uid).await?;
            raw = self.store.lock().unwrap().cached_raw(&account_id, &mailbox, uid)?;
        }
        Ok(raw.and_then(|r| mime::unsubscribe_info(&r)))
    }

    /// A translation made earlier, if there is one: reopening a letter must not
    /// cost the person a second request.
    pub fn cached_translation(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        lang: String,
    ) -> Result<Option<String>, MailError> {
        self.store.lock().unwrap().translation(&account_id, &mailbox, uid, &lang)
    }

    /// Bring the Inbox up to date and return the unread messages that arrived
    /// since the last time this was asked — what a notification is made of.
    ///
    /// The first ask for an account returns nothing: an Inbox seen for the
    /// first time is a history, not news, and a notification per old message
    /// would be the worst first impression a mail app can make.
    pub async fn check_new_mail(&self, account_id: String) -> Result<Vec<MessageHeader>, MailError> {
        let mut inbox = self.store.lock().unwrap().mailbox_for_role(&account_id, MailboxRole::Inbox)?;
        if inbox.is_none() {
            self.sync_mailboxes(account_id.clone()).await?;
            inbox = self.store.lock().unwrap().mailbox_for_role(&account_id, MailboxRole::Inbox)?;
        }
        let Some(inbox) = inbox else { return Ok(vec![]) };

        let before = self.store.lock().unwrap().newest_uid(&account_id, &inbox)?;
        self.sync_messages(account_id.clone(), inbox.clone(), 0).await?;
        let Some(before) = before else { return Ok(vec![]) };

        let store = self.store.lock().unwrap();
        let recent = store.headers(&account_id, &inbox, 50, 0)?;
        Ok(recent.into_iter().filter(|h| h.uid > before && !h.seen).collect())
    }

    /// Unread messages in the Inbox, for the app icon's badge.
    pub fn inbox_unread(&self, account_id: String) -> Result<u32, MailError> {
        let store = self.store.lock().unwrap();
        Ok(store
            .mailbox_for_role(&account_id, MailboxRole::Inbox)?
            .map(|name| {
                store
                    .mailboxes(&account_id)
                    .ok()
                    .and_then(|boxes| boxes.into_iter().find(|b| b.name == name))
                    .map(|b| b.unread)
                    .unwrap_or(0)
            })
            .unwrap_or(0))
    }

    /// Pull the page of messages OLDER than everything cached, and say how
    /// many arrived. Zero means the folder has no more.
    ///
    /// **The sync window is not the mailbox.** `sync_messages` deliberately
    /// asks only for the newest few hundred — that is what makes opening the
    /// app fast — and until this existed, everything below that line was
    /// unreachable from the client at all: the list ended, and the mail was
    /// still on the server. This is the other end of that rule, asked for
    /// explicitly by somebody who scrolled to the bottom, never on a timer.
    ///
    /// A folder with nothing cached gets an ordinary sync instead: "older than
    /// what" has no answer yet, and quietly returning nothing would look like
    /// an empty mailbox.
    pub async fn load_older_messages(
        &self,
        account_id: String,
        mailbox: String,
        count: u32,
    ) -> Result<u32, MailError> {
        let count = if count == 0 { DEFAULT_SYNC_WINDOW } else { count };
        if self.is_jmap(&account_id)? {
            return self.jmap_older(&account_id, &mailbox, count).await;
        }
        let oldest = self.store.lock().unwrap().oldest_uid(&account_id, &mailbox)?;
        let Some(oldest) = oldest else {
            return self.sync_messages(account_id, mailbox, count).await;
        };

        let id = account_id.clone();
        let folder = mailbox.clone();
        let (uidvalidity, headers) = self
            .with_session(&account_id, move |lease| {
                Box::pin(async move {
                    // The anchor is resolved against THIS select, so the reply
                    // is about the folder as it is now.
                    lease.mailbox = None;
                    let selected = imap::select(&mut lease.session, &folder).await?;
                    lease.mailbox = Some(folder.clone());
                    let headers =
                        imap::fetch_older_headers(&mut lease.session, &id, &folder, oldest, count)
                            .await?;
                    Ok((selected.uidvalidity, headers))
                })
            })
            .await?;

        let mut store = self.store.lock().unwrap();
        // **UIDVALIDITY is checked here too, and it has to be.** A folder
        // rebuilt on the server between the first sync and this call would
        // otherwise have a page of new-numbering messages written in beside
        // rows that describe the old one.
        if store.check_uidvalidity(&account_id, &mailbox, uidvalidity)? {
            return Ok(0);
        }
        store.upsert_headers(&headers)?;
        // No pruning on this path: a page of old messages says nothing about
        // whether the newer ones the cache holds still exist, and the range
        // this asked for was bounded by count, not by the folder.
        store.refresh_counts(&account_id, &mailbox)?;
        Ok(headers.len() as u32)
    }

    pub fn cached_messages(
        &self,
        account_id: String,
        mailbox: String,
        limit: u32,
        offset: u32,
        sort: MessageSort,
    ) -> Result<Vec<MessageHeader>, MailError> {
        self.store.lock().unwrap().listed(&account_id, &mailbox, limit, offset, sort, snooze::now())
    }

    /// One cached message by its place, or none when it is no longer there:
    /// what a Siri action holds is only the id it was given a while ago.
    pub fn cached_message(&self, account_id: String, mailbox: String, uid: u32) -> Result<Option<MessageHeader>, MailError> {
        self.store.lock().unwrap().header(&account_id, &mailbox, uid)
    }

    /// Names of people by address, as they sign the letters they send.
    pub fn sender_names(&self, addresses: Vec<String>) -> Result<std::collections::HashMap<String, String>, MailError> {
        self.store.lock().unwrap().sender_names(&addresses)
    }

    /// Flagged messages of the account, Trash and Junk left out.
    pub fn cached_flagged_count(&self, account_id: String) -> Result<u32, MailError> {
        self.store.lock().unwrap().flagged_count(&account_id)
    }

    /// How many rows the folder has locally — what tells the list whether
    /// there is another page to show.
    pub fn cached_message_count(
        &self,
        account_id: String,
        mailbox: String,
    ) -> Result<u32, MailError> {
        self.store.lock().unwrap().listed_count(&account_id, &mailbox, snooze::now())
    }

    /// The same folder as conversations. Threading runs over a WINDOW of the
    /// newest headers rather than over one page: a thread whose members
    /// straddled a page boundary would be split in half.
    ///
    /// **The window exists because the folder no longer has a ceiling.** Until
    /// backfill, "everything cached" was the sync window — a few hundred rows
    /// — and grouping all of it on every page was free. A folder somebody has
    /// paged ten years into is a different question, and re-grouping it for
    /// each page is the shape of a list that gets slower the further it is
    /// scrolled.
    ///
    /// What that costs, said plainly: a conversation whose only other message
    /// is older than the window is shown as one message until that page is
    /// loaded. The fix that would not cost it is a thread key stored per
    /// message and merged as mail arrives — worth doing when a real mailbox
    /// says this window is too small, and not before.
    pub fn cached_threads(
        &self,
        account_id: String,
        mailbox: String,
        limit: u32,
        offset: u32,
        sort: MessageSort,
    ) -> Result<Vec<MessageThread>, MailError> {
        let headers = {
            let store = self.store.lock().unwrap();
            store.listed(&account_id, &mailbox, thread_scan(limit, offset), 0, MessageSort::DateNewest, snooze::now())?
        };
        let mut threads = thread::group(headers);
        self.store.lock().unwrap().move_up_returned(&mut threads, snooze::now())?;
        thread::sort(&mut threads, sort);
        let start = (offset as usize).min(threads.len());
        threads.drain(..start);
        threads.truncate(limit as usize);
        Ok(threads)
    }

    /// Like `cached_threads`, but each conversation is completed with its
    /// messages from the Sent and Archive folders — "Complete Threads". Which
    /// conversations are listed does not change: only those with a message in
    /// `mailbox`.
    pub fn cached_threads_complete(
        &self,
        account_id: String,
        mailbox: String,
        limit: u32,
        offset: u32,
        sort: MessageSort,
    ) -> Result<Vec<MessageThread>, MailError> {
        let headers = {
            let store = self.store.lock().unwrap();
            completed(&store, &account_id, &mailbox, thread_scan(limit, offset), 500)?
        };
        let mut threads = thread::group(headers);
        let back = self.store.lock().unwrap().returned_to(&account_id, &mailbox)?;
        threads.retain(|t| t.messages.iter().any(|m| m.mailbox == mailbox || back.contains_key(server_search::bare_id(&m.message_id))));
        self.store.lock().unwrap().move_up_returned(&mut threads, snooze::now())?;
        thread::sort(&mut threads, sort);
        let start = (offset as usize).min(threads.len());
        threads.drain(..start);
        threads.truncate(limit as usize);
        Ok(threads)
    }

    /// Conversations of the same folder of several mailboxes ("All Inboxes"), from the newest `limit`
    /// letters of each. Letters of different mailboxes never join: the same letter in two of them is two.
    pub fn cached_threads_across(
        &self,
        account_ids: Vec<String>,
        role: MailboxRole,
        limit: u32,
        complete: bool,
        sort: MessageSort,
    ) -> Result<Vec<MessageThread>, MailError> {
        let mut threads = Vec::new();
        for account_id in &account_ids {
            let headers = {
                let store = self.store.lock().unwrap();
                let Some(mailbox) = store.mailbox_for_role(account_id, role)? else { continue };
                let headers = if complete {
                    completed(&store, account_id, &mailbox, limit, limit.min(500))?
                } else {
                    store.listed(account_id, &mailbox, limit, 0, MessageSort::DateNewest, snooze::now())?
                };
                (headers, mailbox)
            };
            let (headers, mailbox) = headers;
            let back = self.store.lock().unwrap().returned_to(account_id, &mailbox)?;
            let shown = |m: &MessageHeader| m.mailbox == mailbox || back.contains_key(server_search::bare_id(&m.message_id));
            threads.extend(thread::group(headers).into_iter().filter(|t| t.messages.iter().any(shown)));
        }
        if role == MailboxRole::Inbox {
            self.store.lock().unwrap().move_up_returned(&mut threads, snooze::now())?;
        }
        thread::sort(&mut threads, sort);
        Ok(threads)
    }

    /// Letters already picked (the unread of every folder, say) as conversations.
    pub fn group_letters(&self, mut letters: Vec<MessageHeader>, sort: MessageSort) -> Vec<MessageThread> {
        letters.sort_by_key(|m| std::cmp::Reverse(m.date_unix));
        let mut by_account: Vec<(String, Vec<MessageHeader>)> = Vec::new();
        for m in letters {
            match by_account.iter_mut().find(|(id, _)| *id == m.account_id) {
                Some((_, list)) => list.push(m),
                None => by_account.push((m.account_id.clone(), vec![m])),
            }
        }
        let mut threads: Vec<MessageThread> =
            by_account.into_iter().flat_map(|(_, list)| thread::group(thread::without_copies(list, &[]))).collect();
        thread::sort(&mut threads, sort);
        threads
    }

    /// The whole conversation a letter belongs to, newest first, wherever its letters are kept: answers
    /// in Sent, letters filed away. Drafts, Trash and Junk are left out, unless the letter is there itself.
    pub fn conversation(&self, account_id: String, mailbox: String, uid: u32) -> Result<Vec<MessageHeader>, MailError> {
        let headers = {
            let store = self.store.lock().unwrap();
            let Some(own) = store.header(&account_id, &mailbox, uid)? else { return Ok(vec![]) };
            let mut headers = store.headers_for_conversation(&account_id, &mailbox, CONVERSATION_SCAN)?;
            if !headers.iter().any(|h| h.uid == uid && h.mailbox == mailbox) {
                headers.push(own);
                headers.sort_by_key(|m| std::cmp::Reverse(m.date_unix));
            }
            let inbox = store.mailbox_for_role(&account_id, MailboxRole::Inbox)?.unwrap_or_default();
            let sent = store.mailbox_for_role(&account_id, MailboxRole::Sent)?.unwrap_or_default();
            thread::without_copies(headers, &[mailbox.as_str(), inbox.as_str(), sent.as_str()])
        };
        Ok(thread::group(headers)
            .into_iter()
            .find(|t| t.messages.iter().any(|m| m.uid == uid && m.mailbox == mailbox))
            .map(|t| t.messages)
            .unwrap_or_default())
    }

    /// How many conversations the folder has, so the list knows when it has
    /// shown them all. Counted over the same window `cached_threads` groups —
    /// a count taken over more rows than the list can show would keep the list
    /// asking for a page that never comes.
    pub fn cached_thread_count(
        &self,
        account_id: String,
        mailbox: String,
    ) -> Result<u32, MailError> {
        let headers = {
            let store = self.store.lock().unwrap();
            store.listed(&account_id, &mailbox, thread_scan(0, 0), 0, MessageSort::DateNewest, snooze::now())?
        };
        Ok(thread::group(headers).len() as u32)
    }



    pub fn search(
        &self,
        account_id: String,
        query: String,
        limit: u32,
    ) -> Result<Vec<MessageHeader>, MailError> {
        self.store.lock().unwrap().search(&account_id, &query, limit)
    }

    /// Search with a reach: all mailboxes (`account_id` none), one mailbox, or
    /// one folder of it (`mailbox` set as well).
    pub fn search_scoped(
        &self,
        account_id: Option<String>,
        mailbox: Option<String>,
        query: String,
        limit: u32,
    ) -> Result<Vec<MessageHeader>, MailError> {
        self.store.lock().unwrap().search_scoped(account_id.as_deref(), mailbox.as_deref(), &query, limit)
    }

    /// Cache first, network only on a miss — reopening a message must never
    /// wait on a server.
    pub async fn message_body(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
    ) -> Result<MessageBody, MailError> {
        if let Some(body) = self.opened_letter(&account_id, &mailbox, uid, |o| o.body.clone()) {
            return Ok(body);
        }
        {
            let store = self.store.lock().unwrap();
            if let Some(cached) = store.cached_body(&account_id, &mailbox, uid)? {
                if !store.body_needs_reparse(&account_id, &mailbox, uid)? {
                    return Ok(cached);
                }
                // Read before attachments could stand where the sender put them:
                // built again from the raw message that is kept, with no server.
                if let Some(raw) = store.cached_raw(&account_id, &mailbox, uid)? {
                    let body = mime::parse_body(uid, &raw);
                    let preview = mime::preview_of(&body);
                    store.put_body(&account_id, &mailbox, &body, &preview, &raw)?;
                    return Ok(body);
                }
                return Ok(cached);
            }
        }
        let (body, raw) = if self.is_jmap(&account_id)? {
            let email_id = self.store.lock().unwrap().jmap_email_id(&account_id, uid)?;
            let raw = self.jmap(&account_id, |c| async move { c.raw(&email_id).await }).await?;
            (mime::parse_body(uid, &raw), raw)
        } else {
            let folder = mailbox.clone();
            self.with_session(&account_id, move |lease| {
                Box::pin(async move {
                    imap::ensure_selected(lease, &folder).await?;
                    imap::fetch_body(&mut lease.session, uid).await
                })
            })
            .await?
        };

        let preview = mime::preview_of(&body);
        self.store
            .lock()
            .unwrap()
            .put_body(&account_id, &mailbox, &body, &preview, &raw)?;
        Ok(body)
    }

    /// The signature or the encrypted block of a letter whose body has been read (`message_body`).
    pub fn letter_seal(&self, account_id: String, mailbox: String, uid: u32) -> Result<Option<smime::SealedPart>, MailError> {
        let raw = self.store.lock().unwrap().cached_raw(&account_id, &mailbox, uid)?;
        Ok(raw.and_then(smime::sealed_part))
    }

    /// What was inside an encrypted (or wholly signed) letter: from now on its body, its attachments and an answer
    /// to it are taken from here. Kept in memory only.
    pub fn open_letter(&self, account_id: String, mailbox: String, uid: u32, inside: Vec<u8>, encrypted: bool) -> MessageBody {
        let body = mime::parse_body(uid, &inside);
        let letter = (account_id, mailbox, uid);
        let mut opened = self.opened.lock().unwrap();
        opened.retain(|o| o.letter != letter);
        if opened.len() >= MAX_OPENED {
            opened.remove(0);
        }
        opened.push(Opened { letter, raw: inside, body: body.clone(), encrypted });
        body
    }

    /// Shut every opened letter again: the certificate that opened them has been taken away.
    pub fn close_letters(&self) {
        self.opened.lock().unwrap().clear();
    }

    /// What of this letter is to be signed or encrypted. The result goes back as `sealed`.
    pub fn part_to_seal(&self, account_id: String, message: OutgoingMessage) -> Result<Vec<u8>, MailError> {
        let config = self.store.lock().unwrap().account(&account_id)?;
        let config = compose::sender_of(&config, &message)?;
        let raw = compose::build_open(&config, &message)?;
        smime::part_of(&raw).ok_or_else(|| MailError::Protocol { message: "a letter without a body".into() })
    }

    /// The decoded bytes of one attachment, by the index `MessageBody` gave it.
    /// Served from the cached raw message when there is one, so a file opens
    /// offline as long as the message itself was ever read.
    pub async fn attachment_data(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        index: u32,
    ) -> Result<Vec<u8>, MailError> {
        if let Some(raw) = self.opened_letter(&account_id, &mailbox, uid, |o| o.raw.clone()) {
            return mime::attachment_bytes(&raw, index).ok_or_else(|| MailError::NotFound { what: format!("attachment {index}") });
        }
        let cached = self.store.lock().unwrap().cached_raw(&account_id, &mailbox, uid)?;
        let raw = match cached {
            Some(raw) => raw,
            None => {
                // Fetching the body also caches the raw message, so the next
                // attachment of the same mail costs nothing.
                self.message_body(account_id.clone(), mailbox.clone(), uid).await?;
                self.store
                    .lock()
                    .unwrap()
                    .cached_raw(&account_id, &mailbox, uid)?
                    .ok_or_else(|| MailError::NotFound { what: format!("message body {uid}") })?
            }
        };
        mime::attachment_bytes(&raw, index)
            .ok_or_else(|| MailError::NotFound { what: format!("attachment {index}") })
    }

    // MARK: - Flags

    /// Flag changes are written locally first so the list reacts instantly,
    /// then pushed. A failed push leaves the local row optimistic — the next
    /// sync of that folder corrects it from the server.
    pub async fn set_seen(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        seen: bool,
    ) -> Result<(), MailError> {
        {
            let store = self.store.lock().unwrap();
            store.set_seen(&account_id, &mailbox, uid, seen)?;
            store.refresh_counts(&account_id, &mailbox)?;
        }
        self.push_flag(&account_id, &mailbox, uid, "\\Seen", seen).await
    }

    pub async fn set_flagged(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        flagged: bool,
    ) -> Result<(), MailError> {
        self.store.lock().unwrap().set_flagged(&account_id, &mailbox, uid, flagged)?;
        self.push_flag(&account_id, &mailbox, uid, "\\Flagged", flagged).await
    }

    // MARK: - Moving and deleting

    /// Move one message to another folder on the server, then forget it here.
    /// The local row goes only after the server agreed — an optimistic move
    /// that failed would hide a message the user still has.
    pub async fn move_message(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        destination: String,
    ) -> Result<(), MailError> {
        // Marked first: a sync running right now must not write this row back.
        self.mark_removed(&account_id, &mailbox, uid);
        let done = self.move_message_inner(&account_id, &mailbox, uid, &destination).await;
        if done.is_err() {
            self.unmark_removed(&account_id, &mailbox, uid);
        }
        done
    }

    async fn move_message_inner(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
        destination: &str,
    ) -> Result<(), MailError> {
        let (account_id, mailbox, destination) = (account_id.to_string(), mailbox.to_string(), destination.to_string());
        if self.is_jmap(&account_id)? {
            let (email_id, from, to) = {
                let store = self.store.lock().unwrap();
                (
                    store.jmap_email_id(&account_id, uid)?,
                    store.jmap_mailbox_id(&account_id, &mailbox)?,
                    store.jmap_mailbox_id(&account_id, &destination)?,
                )
            };
            self.jmap(&account_id, |c| async move { c.move_email(&email_id, &from, &to).await })
                .await?;
        } else {
            let folder = mailbox.clone();
            let target = destination.clone();
            self.with_session(&account_id, move |lease| {
                Box::pin(async move {
                    imap::ensure_selected(lease, &folder).await?;
                    imap::move_uid(&mut lease.session, uid, &target).await
                })
            })
            .await?;
        }

        let store = self.store.lock().unwrap();
        store.remove_message(&account_id, &mailbox, uid)?;
        store.refresh_counts(&account_id, &mailbox)?;
        Ok(())
    }

    /// Delete the way a mail client means it: to Trash, unless we are already
    /// in Trash or the server has no such folder, in which case it is really
    /// gone.
    pub async fn delete_message(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
    ) -> Result<(), MailError> {
        let trash = self
            .store
            .lock()
            .unwrap()
            .mailbox_for_role(&account_id, MailboxRole::Trash)?;
        match trash {
            Some(trash) if trash != mailbox => {
                self.move_message(account_id, mailbox, uid, trash).await
            }
            _ => {
                self.mark_removed(&account_id, &mailbox, uid);
                let gone: Result<(), MailError> = async {
                    if self.is_jmap(&account_id)? {
                        let email_id = self.store.lock().unwrap().jmap_email_id(&account_id, uid)?;
                        self.jmap(&account_id, |c| async move { c.destroy(&email_id).await }).await?;
                    } else {
                        let folder = mailbox.clone();
                        self.with_session(&account_id, move |lease| {
                            Box::pin(async move {
                                imap::ensure_selected(lease, &folder).await?;
                                imap::expunge_uid(&mut lease.session, uid).await
                            })
                        })
                        .await?;
                    }
                    Ok(())
                }
                .await;
                if let Err(e) = gone {
                    self.unmark_removed(&account_id, &mailbox, uid);
                    return Err(e);
                }
                let store = self.store.lock().unwrap();
                store.remove_message(&account_id, &mailbox, uid)?;
                store.refresh_counts(&account_id, &mailbox)?;
                Ok(())
            }
        }
    }

    // MARK: - Names, transfer, undo

    /// Give a mailbox a name of the person's own; empty takes it away.
    pub fn set_account_label(&self, account_id: String, label: String) -> Result<(), MailError> {
        self.store.lock().unwrap().set_account_label(&account_id, &label)
    }

    pub fn account_labels(&self) -> Result<Vec<AccountLabel>, MailError> {
        Ok(self
            .store
            .lock()
            .unwrap()
            .account_labels()?
            .into_iter()
            .map(|(account_id, label)| AccountLabel { account_id, label })
            .collect())
    }

    /// Put a copy of one message into a folder of ANOTHER (or the same)
    /// mailbox, whatever protocols the two speak: the message travels as the
    /// raw bytes it arrived as, so nothing in it is rewritten. Read and
    /// flagged marks go along where the destination can take them.
    ///
    /// With `remove_original` the source is deleted afterwards — to its Trash,
    /// not for good — and only once the copy is in place.
    pub async fn transfer_message(
        &self,
        from_account: String,
        from_mailbox: String,
        uid: u32,
        to_account: String,
        to_mailbox: String,
        remove_original: bool,
    ) -> Result<TransferOutcome, MailError> {
        let header = self
            .store
            .lock()
            .unwrap()
            .header(&from_account, &from_mailbox, uid)?
            .ok_or_else(|| MailError::NotFound { what: format!("message {uid}") })?;

        let already = self
            .store
            .lock()
            .unwrap()
            .find_by_message_id(&to_account, &to_mailbox, &header.message_id)?
            .is_some();

        if !already {
            let was_cached = self
                .store
                .lock()
                .unwrap()
                .cached_raw(&from_account, &from_mailbox, uid)?
                .is_some();
            let raw = self.raw_message(&from_account, &from_mailbox, uid).await?;
            if self.is_jmap(&to_account)? {
                let target = self.store.lock().unwrap().jmap_mailbox_id(&to_account, &to_mailbox)?;
                let mut keywords: Vec<&str> = Vec::new();
                if header.seen {
                    keywords.push("$seen");
                }
                if header.flagged {
                    keywords.push("$flagged");
                }
                self.jmap(&to_account, move |c| async move {
                    c.import(&raw, &target, &keywords).await
                })
                .await?;
            } else {
                let mut flags = Vec::new();
                if header.seen {
                    flags.push("\\Seen");
                }
                if header.flagged {
                    flags.push("\\Flagged");
                }
                let flags = format!("({})", flags.join(" "));
                self.append_to(&to_account, &to_mailbox, &flags, &raw, false).await?;
            }
            // Read only to be copied: do not keep it.
            if !was_cached {
                let _ = self.store.lock().unwrap().forget_body(&from_account, &from_mailbox, uid);
            }
        }

        if remove_original {
            self.delete_message(from_account, from_mailbox, uid).await?;
        }
        Ok(if already { TransferOutcome::AlreadyThere } else { TransferOutcome::Copied })
    }

    /// Undo a move or a delete: find the message again in the folder it went
    /// to — a move gives it a new uid, so it is found by `Message-ID` — and
    /// move it back. Fails with `NotFound` when the server no longer has it
    /// there (emptied Trash, a message without a `Message-ID`).
    pub async fn restore_message(
        &self,
        account_id: String,
        mailbox: String,
        message_id: String,
        destination: String,
    ) -> Result<(), MailError> {
        let _ = self.sync_messages(account_id.clone(), mailbox.clone(), 60).await?;
        let found = self
            .store
            .lock()
            .unwrap()
            .find_by_message_id(&account_id, &mailbox, &message_id)?
            .ok_or_else(|| MailError::NotFound { what: format!("message {message_id}") })?;
        self.move_message(account_id, mailbox, found.uid, destination).await
    }

    /// Make a new folder at the top level of a mailbox, so a transfer has
    /// somewhere to put a folder the other side does not have. Returns the
    /// folder as the server now lists it; one that already exists (same name,
    /// any case) is returned as it is.
    pub async fn create_mailbox(&self, account_id: String, name: String) -> Result<MailboxInfo, MailError> {
        let wanted = name.replace(['/', '\\'], "-").trim().to_string();
        if wanted.is_empty() {
            return Err(MailError::NotFound { what: "a folder name".into() });
        }
        let existing = self.store.lock().unwrap().mailboxes(&account_id)?;
        if let Some(found) = existing.iter().find(|b| {
            b.display_name.eq_ignore_ascii_case(&wanted) || b.name.eq_ignore_ascii_case(&wanted)
        }) {
            return Ok(found.clone());
        }
        let made = if self.is_jmap(&account_id)? {
            let w = wanted.clone();
            self.jmap(&account_id, move |c| async move { c.create_mailbox(&w).await }).await?;
            wanted.clone()
        } else {
            let w = wanted.clone();
            self.with_session(&account_id, move |lease| {
                Box::pin(async move { imap::create_mailbox(&mut lease.session, &w).await })
            })
            .await?
        };
        let boxes = self.sync_mailboxes(account_id).await?;
        boxes
            .into_iter()
            .find(|b| b.name == made || b.display_name.eq_ignore_ascii_case(&made))
            .ok_or_else(|| MailError::NotFound { what: format!("folder {made}") })
    }

    /// The server's name for a well-known folder, so the UI can offer "Archive"
    /// only when there is somewhere to archive to.
    pub fn mailbox_for_role(
        &self,
        account_id: String,
        role: MailboxRole,
    ) -> Result<Option<String>, MailError> {
        self.store.lock().unwrap().mailbox_for_role(&account_id, role)
    }

    // MARK: - Writing

    /// What the composer should open with when the user answers this message.
    /// Built from the cache, so pressing Reply cannot hang on a server.
    pub async fn reply_draft(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        mode: ReplyMode,
    ) -> Result<OutgoingMessage, MailError> {
        let (config, header) = {
            let store = self.store.lock().unwrap();
            let config = store.account(&account_id)?;
            let header = store
                .header(&account_id, &mailbox, uid)?
                .ok_or_else(|| MailError::NotFound { what: format!("message {uid}") })?;
            (config, header)
        };
        // Quoting wants the body; fetching it is the one thing here that may
        // touch the network, and only for a message never opened.
        let body = self.message_body(account_id, mailbox, uid).await.ok();
        let template = self.attribution.read().unwrap().clone();
        let mut draft = compose::reply_draft(&config, &header, body.as_ref(), mode, &template);
        // The answer quotes what came encrypted: it goes the same way, or the person says otherwise.
        draft.encrypt = self.opened_letter(&header.account_id, &header.mailbox, uid, |o| o.encrypted).unwrap_or(false);
        Ok(draft)
    }

    /// Send it, then file a copy in Sent. A server that keeps its own copy
    /// (Gmail) is left alone, or the user gets two of everything.
    pub async fn send(
        &self,
        account_id: String,
        message: OutgoingMessage,
    ) -> Result<(), MailError> {
        let (config, password) = self.credentials(&account_id)?;
        let own = config.email.clone();
        let config = compose::sender_of(&config, &message)?;
        let raw = compose::build(&config, &message)?;
        let recipients: Vec<String> = message
            .to
            .iter()
            .chain(message.cc.iter())
            .chain(message.bcc.iter())
            .cloned()
            .collect();

        if config.protocol != MailProtocol::Imap {
            // JMAP submits through the same connection it reads with: no SMTP
            // host, and the server files the copy in Sent itself.
            let (drafts, sent) = self.drafts_and_sent(&account_id);
            let drafts = drafts.ok_or_else(|| MailError::NotFound {
                what: "Drafts folder on the server".into(),
            })?;
            let from = config.email.clone();
            let bcc = message.bcc.clone();
            return self
                .jmap(&account_id, move |c| async move {
                    c.submit(&from, &own, &raw, &recipients, &bcc, &drafts, sent.as_deref()).await
                })
                .await;
        }

        smtp::send_from(&config, &own, &password, &raw, &recipients).await?;

        // Past this point the mail is gone and the user is owed a success.
        // Failing to file the copy is worth no error of its own.
        let sent = self
            .store
            .lock()
            .unwrap()
            .mailbox_for_role(&account_id, MailboxRole::Sent)
            .ok()
            .flatten();
        // No folder known as Sent: one is made, or nobody would ever see what was sent.
        let sent = match sent {
            Some(name) => Some(name),
            None => self.make_sent(&account_id).await.ok().flatten(),
        };
        if let Some(sent) = sent {
            let _ = self.append_to(&account_id, &sent, "(\\Seen)", &raw, true).await;
        }
        Ok(())
    }

    /// Give the letter to the server now, to be sent at `at_unix`: it goes out on time with this device off.
    /// `None`: this server cannot (or not for so long), and nothing was handed over; the app keeps the letter.
    /// Else a ticket for `cancel_later`. Plain SMTP is never used for it, even where the server offers to
    /// hold a letter (RFC 4865): such a letter cannot be taken back.
    pub async fn send_later(
        &self,
        account_id: String,
        message: OutgoingMessage,
        at_unix: i64,
    ) -> Result<Option<String>, MailError> {
        let (config, _) = self.credentials(&account_id)?;
        if config.protocol == MailProtocol::Imap {
            return Ok(None);
        }
        let own = config.email.clone();
        let config = compose::sender_of(&config, &message)?;
        let raw = compose::build(&config, &message)?;
        let recipients: Vec<String> = message.to.iter().chain(&message.cc).chain(&message.bcc).cloned().collect();
        let (drafts, sent) = self.drafts_and_sent(&account_id);
        let drafts = drafts.ok_or_else(|| MailError::NotFound { what: "Drafts folder on the server".into() })?;
        let (from, bcc) = (config.email.clone(), message.bcc.clone());
        self.jmap(&account_id, move |c| async move {
            c.submit_later(&from, &own, &raw, &recipients, &bcc, &drafts, sent.as_deref(), at_unix).await
        })
        .await
    }

    /// Take a letter back that the server holds. `false`: too late, it has gone out.
    pub async fn cancel_later(&self, account_id: String, ticket: String) -> Result<bool, MailError> {
        let (drafts, _) = self.drafts_and_sent(&account_id);
        self.jmap(&account_id, move |c| async move { c.cancel_later(&ticket, drafts.as_deref()).await }).await
    }

    /// Put a draft in the server's Drafts folder, so it is there on the phone
    /// too. Returns the folder it landed in.
    pub async fn save_draft(
        &self,
        account_id: String,
        message: OutgoingMessage,
    ) -> Result<String, MailError> {
        let config = self.store.lock().unwrap().account(&account_id)?;
        let config = compose::sender_of(&config, &message)?;
        let raw = compose::build(&config, &message)?;
        let drafts = self
            .store
            .lock()
            .unwrap()
            .mailbox_for_role(&account_id, MailboxRole::Drafts)?
            .ok_or_else(|| MailError::NotFound { what: "Drafts folder on the server".into() })?;
        if config.protocol != MailProtocol::Imap {
            let jid = self.store.lock().unwrap().jmap_mailbox_id(&account_id, &drafts)?;
            self.jmap(&account_id, move |c| async move {
                c.import(&raw, &jid, &["$draft", "$seen"]).await
            })
            .await?;
            return Ok(drafts);
        }
        self.append_to(&account_id, &drafts, "(\\Draft \\Seen)", &raw, false).await?;
        Ok(drafts)
    }

    /// The signature the server keeps for this mailbox's address. Only a JMAP server has a place for
    /// one (its sender identity); for any other mailbox, and for a JMAP server with no signature, `None`.
    pub async fn server_signature(&self, account_id: String) -> Result<Option<String>, MailError> {
        let config = self.store.lock().unwrap().account(&account_id)?;
        if config.protocol != MailProtocol::Jmap {
            return Ok(None);
        }
        let email = config.email.clone();
        self.jmap(&account_id, move |c| async move { c.signature(&email).await }).await
    }

    /// Write the signature to the server (JMAP only; any other mailbox does nothing).
    pub async fn set_server_signature(&self, account_id: String, text: String) -> Result<(), MailError> {
        let config = self.store.lock().unwrap().account(&account_id)?;
        if config.protocol != MailProtocol::Jmap {
            return Ok(());
        }
        let email = config.email.clone();
        self.jmap(&account_id, move |c| async move { c.set_signature(&email, &text).await }).await
    }

    // MARK: - Live updates

    /// Park on a folder until the server says something changed, or until
    /// `timeout_secs` runs out. `true` means "re-sync now".
    ///
    /// This is the whole of push on macOS. On iOS it works only while the app
    /// is in front, which is the honest limit of having no server of our own.
    pub async fn watch_mailbox(
        &self,
        account_id: String,
        mailbox: String,
        timeout_secs: u32,
    ) -> Result<bool, MailError> {
        let stop = self.take_over_watch(&account_id);

        if self.is_jmap(&account_id)? {
            let known = self.jmap_states.lock().unwrap().get(&account_id).cloned();
            let window = Duration::from_secs((timeout_secs as u64).clamp(10, MAX_WATCH));
            return self
                .jmap(&account_id, move |c| async move {
                    c.wait_for_change(known.as_deref(), window, &stop).await
                })
                .await;
        }

        let mut lease = self.lease(&account_id).await?;
        // A failed SELECT means this session is not fit to idle on; let it go
        // rather than park a broken connection on the server.
        imap::ensure_selected(&mut lease, &mailbox).await?;

        let Lease { session, mailbox: selected } = lease;
        let window = Duration::from_secs((timeout_secs as u64).clamp(10, MAX_WATCH));
        let (session, changed) = imap::idle_for(session, window, stop).await?;
        // An IDLE that ended cleanly, timeout or not, is a healthy connection.
        self.sessions.put(&account_id, Lease { session, mailbox: selected });
        Ok(changed)
    }
}

impl MailEngine {
    /// The server's ids of the Drafts and Sent folders of a mailbox read over HTTP.
    fn drafts_and_sent(&self, account_id: &str) -> (Option<String>, Option<String>) {
        let store = self.store.lock().unwrap();
        let role = |r| -> Option<String> {
            store
                .mailbox_for_role(account_id, r)
                .ok()
                .flatten()
                .and_then(|name| store.jmap_mailbox_id(account_id, &name).ok())
        };
        (role(MailboxRole::Drafts), role(MailboxRole::Sent))
    }

    fn is_jmap(&self, account_id: &str) -> Result<bool, MailError> {
        Ok(self.store.lock().unwrap().account(account_id)?.protocol != MailProtocol::Imap)
    }

    /// The account's JMAP client, resolving the session on first use.
    async fn jmap_client(&self, account_id: &str) -> Result<Arc<remote::Remote>, MailError> {
        if let Some(c) = self.jmap_clients.lock().unwrap().get(account_id) {
            return Ok(c.clone());
        }
        let (config, password) = self.credentials(account_id)?;
        let client = Arc::new(remote::Remote::connect(&config, &password).await?);
        self.jmap_clients.lock().unwrap().insert(account_id.to_string(), client.clone());
        Ok(client)
    }

    /// Run one JMAP operation. A network or auth failure forgets the cached
    /// session, so the next call re-resolves it instead of reusing URLs from a
    /// document the server may since have replaced.
    async fn jmap<T, F, Fut>(&self, account_id: &str, f: F) -> Result<T, MailError>
    where
        F: FnOnce(Arc<remote::Remote>) -> Fut,
        Fut: std::future::Future<Output = Result<T, MailError>>,
    {
        let client = self.jmap_client(account_id).await?;
        let out = f(client).await;
        if matches!(out, Err(MailError::Network { .. }) | Err(MailError::Auth { .. })) {
            self.jmap_clients.lock().unwrap().remove(account_id);
        }
        out
    }

    /// Give fetched JMAP messages their `u32` uids (oldest first, so a bigger
    /// uid is a newer message) and write them to the cache.
    fn jmap_store(&self, account_id: &str, rows: Vec<jmap::RemoteEmail>) -> Result<Vec<MessageHeader>, MailError> {
        let ids: Vec<String> = rows.iter().rev().map(|r| r.id.clone()).collect();
        let mut store = self.store.lock().unwrap();
        let mut uids = store.jmap_uids(account_id, &ids)?;
        uids.reverse();
        let headers: Vec<MessageHeader> = rows
            .into_iter()
            .zip(uids)
            .map(|(r, uid)| MessageHeader { uid, ..r.header })
            .collect();
        let headers = self.without_removed(headers);
        store.upsert_headers(&headers)?;
        Ok(headers)
    }

    async fn jmap_sync(&self, account_id: &str, mailbox: &str, window: u32) -> Result<u32, MailError> {
        let jid = self.store.lock().unwrap().jmap_mailbox_id(account_id, mailbox)?;

        // A folder already brought up to date once asks only what changed
        // since. A server that cannot say, or any hiccup in saying it, falls
        // back to reading the window — slower, never wrong.
        let known = self.store.lock().unwrap().jmap_state(account_id, mailbox)?;
        if let Some(state) = known {
            match self.jmap_apply_changes(account_id, mailbox, &jid, state).await {
                Ok(Some(gained)) => return Ok(gained),
                Ok(None) => {}
                Err(MailError::Network { message }) => return Err(MailError::Network { message }),
                Err(MailError::Auth { message }) => return Err(MailError::Auth { message }),
                Err(_) => {}
            }
        }

        let (acc, name) = (account_id.to_string(), mailbox.to_string());
        let (rows, state) = {
            let jid = jid.clone();
            self.jmap(account_id, move |c| async move { c.headers(&acc, &name, &jid, 0, window).await })
                .await?
        };
        let full = rows.len() as u32 >= window;
        let headers = self.jmap_store(account_id, rows)?;
        let live: Vec<u32> = headers.iter().map(|h| h.uid).collect();
        let since = if full { headers.iter().map(|h| h.date_unix).min() } else { None };

        let mut store = self.store.lock().unwrap();
        // Only prune what the window covered: a window that came back full
        // says nothing about rows older than it, a short one says the folder
        // is listed in its entirety.
        store.prune_missing_since(account_id, mailbox, &live, since)?;
        store.refresh_counts(account_id, mailbox)?;
        store.set_jmap_state(account_id, mailbox, &state)?;
        drop(store);
        self.jmap_states.lock().unwrap().insert(account_id.to_string(), state);
        Ok(headers.len() as u32)
    }

    /// Bring one folder up to date from `Email/changes`. `None`: the server
    /// cannot answer for that state any more.
    async fn jmap_apply_changes(
        &self,
        account_id: &str,
        mailbox: &str,
        jid: &str,
        mut state: String,
    ) -> Result<Option<u32>, MailError> {
        let mut gained = 0u32;
        loop {
            let since = state.clone();
            let Some(changes) = self.jmap(account_id, move |c| async move { c.changes(&since).await }).await? else {
                self.store.lock().unwrap().clear_jmap_state(account_id, mailbox)?;
                return Ok(None);
            };

            let ids: Vec<String> = changes.created.iter().chain(changes.updated.iter()).cloned().collect();
            let rows = if ids.is_empty() {
                Vec::new()
            } else {
                let (acc, name) = (account_id.to_string(), mailbox.to_string());
                self.jmap(account_id, move |c| async move { c.emails_by_ids(&acc, &name, &ids).await }).await?
            };
            let (here, away): (Vec<_>, Vec<_>) =
                rows.into_iter().partition(|r| r.mailbox_ids.iter().any(|m| m == jid));

            {
                let store = self.store.lock().unwrap();
                // Moved out of this folder, or deleted: the row goes.
                for email_id in away.iter().map(|r| &r.id).chain(changes.destroyed.iter()) {
                    if let Some(uid) = store.jmap_uid_of(account_id, email_id)? {
                        store.remove_message(account_id, mailbox, uid)?;
                    }
                }
            }
            gained += here.len() as u32;
            self.jmap_store(account_id, here)?;

            state = changes.new_state;
            self.store.lock().unwrap().set_jmap_state(account_id, mailbox, &state)?;
            if !changes.has_more {
                break;
            }
        }
        self.store.lock().unwrap().refresh_counts(account_id, mailbox)?;
        self.jmap_states.lock().unwrap().insert(account_id.to_string(), state);
        Ok(Some(gained))
    }

    async fn jmap_older(&self, account_id: &str, mailbox: &str, count: u32) -> Result<u32, MailError> {
        let jid = self.store.lock().unwrap().jmap_mailbox_id(account_id, mailbox)?;
        let before = self.store.lock().unwrap().message_count(account_id, mailbox)?;
        if before == 0 {
            return self.jmap_sync(account_id, mailbox, count).await;
        }
        // JMAP pages by position, not by UID. The cache is the newest `before`
        // messages, so the next page starts there; if the server's page is all
        // rows we already hold (mail arrived meanwhile and shifted it), step
        // past them rather than report an end that is not.
        let mut position = before;
        for _ in 0..5 {
            let (acc, name, jid) = (account_id.to_string(), mailbox.to_string(), jid.clone());
            let (rows, _) = self
                .jmap(account_id, move |c| async move {
                    c.headers(&acc, &name, &jid, position, count).await
                })
                .await?;
            let got = rows.len() as u32;
            if got == 0 {
                return Ok(0);
            }
            self.jmap_store(account_id, rows)?;
            let after = self.store.lock().unwrap().message_count(account_id, mailbox)?;
            if after > before {
                self.store.lock().unwrap().refresh_counts(account_id, mailbox)?;
                return Ok(after - before);
            }
            position += got;
        }
        Ok(0)
    }

    /// What the calendar signs in with: the account as it is, with the calendar's
    /// own login and password where the person gave them.
    pub(crate) fn calendar_credentials(&self, account_id: &str) -> Result<(AccountConfig, String), MailError> {
        let (config, mut password) = self.credentials(account_id)?;
        if let Some(own) = self.creds.read().unwrap().get(&format!("cal:{account_id}")).filter(|p| !p.is_empty()) {
            password = own.clone();
        }
        Ok((crate::calendar::calendar_account(&config), password))
    }

    fn credentials(&self, account_id: &str) -> Result<(AccountConfig, String), MailError> {
        let config = self.store.lock().unwrap().account(account_id)?;
        let password = self
            .creds
            .read()
            .unwrap()
            .get(account_id)
            .cloned()
            .ok_or_else(|| MailError::Locked { account_id: account_id.to_string() })?;
        Ok((config, password))
    }

    /// Claim the watch slot for this account, telling whoever held it to stop.
    ///
    /// The Swift side cancels a watch by dropping its task, and a dropped task
    /// does not necessarily unwind the Rust future behind it — so the new
    /// watcher evicts the old one rather than waiting for it to notice.
    fn take_over_watch(&self, account_id: &str) -> Arc<Notify> {
        let stop = Arc::new(Notify::new());
        let previous = self
            .watches
            .lock()
            .unwrap()
            .insert(account_id.to_string(), stop.clone());
        if let Some(previous) = previous {
            // notify_one, not notify_waiters: the old watcher may not have
            // reached its await yet, and this leaves a permit if so.
            previous.notify_one();
        }
        stop
    }

    /// A logged-in session: reused if the pool has a live one, opened if not.
    async fn lease(&self, account_id: &str) -> Result<Lease, MailError> {
        loop {
            match self.sessions.take(account_id) {
                Checkout::Ready(lease) => return Ok(lease),
                Checkout::Probe(mut lease) => {
                    if imap::ping(&mut lease.session).await.is_ok() {
                        return Ok(lease);
                    }
                    // Dead one; try whatever else is parked before dialling.
                }
                Checkout::Empty => break,
            }
        }
        let (config, password) = self.credentials(account_id)?;
        let session =
            imap::connect_account(&config, &password).await?;
        Ok(Lease::new(session))
    }

    /// Borrow a session, do one thing with it, give it back. A session that
    /// saw a network or protocol error is dropped instead: reconnecting costs
    /// a round trip, and a desynchronised stream costs correctness.
    async fn with_session<T>(
        &self,
        account_id: &str,
        f: impl for<'a> FnOnce(&'a mut Lease) -> BoxFuture<'a, Result<T, MailError>>,
    ) -> Result<T, MailError> {
        let mut lease = self.lease(account_id).await?;
        let outcome = f(&mut lease).await;
        if !matches!(outcome, Err(MailError::Network { .. }) | Err(MailError::Protocol { .. })) {
            self.sessions.put(account_id, lease);
        }
        outcome
    }

    async fn push_flag(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
        flag: &str,
        on: bool,
    ) -> Result<(), MailError> {
        if self.is_jmap(account_id)? {
            let keyword = if flag == "\\Seen" { "$seen" } else { "$flagged" };
            let email_id = self.store.lock().unwrap().jmap_email_id(account_id, uid)?;
            return self
                .jmap(account_id, move |c| async move { c.set_keyword(&email_id, keyword, on).await })
                .await;
        }
        let folder = mailbox.to_string();
        let flag = flag.to_string();
        self.with_session(account_id, move |lease| {
            Box::pin(async move {
                imap::ensure_selected(lease, &folder).await?;
                imap::store_flag(&mut lease.session, uid, &flag, on).await
            })
        })
        .await
    }

    /// APPEND, optionally skipped on servers that file the message themselves.
    async fn append_to(
        &self,
        account_id: &str,
        mailbox: &str,
        flags: &str,
        raw: &[u8],
        skip_if_server_files_it: bool,
    ) -> Result<(), MailError> {
        let folder = mailbox.to_string();
        let flags = flags.to_string();
        let body = raw.to_vec();
        self.with_session(account_id, move |lease| {
            Box::pin(async move {
                if skip_if_server_files_it
                    && imap::files_sent_mail_itself(&mut lease.session).await
                {
                    return Ok(());
                }
                imap::append(&mut lease.session, &folder, Some(&flags), &body).await
            })
        })
        .await
    }
}

impl MailEngine {
    /// The Sent folder of a mailbox where none is known: looked for on the server once more, then made.
    /// None where the server files what is sent itself.
    async fn make_sent(&self, account_id: &str) -> Result<Option<String>, MailError> {
        let (made, folders) = self
            .with_session(account_id, move |lease| {
                Box::pin(async move {
                    let find = |boxes: &[MailboxInfo]| boxes.iter().find(|b| b.role == MailboxRole::Sent).map(|b| b.name.clone());
                    let boxes = imap::list_mailboxes(&mut lease.session).await?;
                    if let Some(name) = find(&boxes) {
                        return Ok((Some(name), boxes));
                    }
                    if imap::files_sent_mail_itself(&mut lease.session).await {
                        return Ok((None, boxes));
                    }
                    imap::create_mailbox(&mut lease.session, "Sent").await?;
                    let boxes = imap::list_mailboxes(&mut lease.session).await?;
                    Ok((find(&boxes), boxes))
                })
            })
            .await?;
        self.store.lock().unwrap().replace_mailboxes(account_id, &folders)?;
        Ok(made)
    }

    /// The message exactly as it arrived: from the cache when it was ever
    /// opened, otherwise fetched (which caches it).
    async fn raw_message(&self, account_id: &str, mailbox: &str, uid: u32) -> Result<Vec<u8>, MailError> {
        if let Some(raw) = self.store.lock().unwrap().cached_raw(account_id, mailbox, uid)? {
            return Ok(raw);
        }
        self.message_body(account_id.to_string(), mailbox.to_string(), uid).await?;
        self.store
            .lock()
            .unwrap()
            .cached_raw(account_id, mailbox, uid)?
            .ok_or_else(|| MailError::NotFound { what: format!("raw message {uid}") })
    }

    /// The start of a message as plain text, for a notification that shows it.
    /// Not exported to Swift: only the push relay asks.
    pub async fn message_text(
        &self,
        account_id: String,
        mailbox: String,
        uid: u32,
        max_chars: usize,
    ) -> Result<String, MailError> {
        let body = self.message_body(account_id, mailbox, uid).await?;
        Ok(mime::plain_text(&body, max_chars))
    }
}

/// Test-only door into the store: the real path (`add_account`) insists on a
/// working server, which unit tests do not have.
impl MailEngine {
    #[doc(hidden)]
    pub fn store_account_for_test(&self, config: AccountConfig) -> Result<(), MailError> {
        self.store.lock().unwrap().upsert_account(&config)
    }

    #[doc(hidden)]
    pub fn store_mailboxes_for_test(&self, account_id: &str, boxes: &[MailboxInfo]) -> Result<(), MailError> {
        self.store.lock().unwrap().replace_mailboxes(account_id, boxes)
    }

    #[doc(hidden)]
    pub fn store_headers_for_test(&self, headers: &[MessageHeader]) -> Result<(), MailError> {
        self.store.lock().unwrap().upsert_headers(headers)
    }

    /// Forget one message the way a move or a delete does, so a test can ask
    /// what the index looks like afterwards.
    #[doc(hidden)]
    pub fn forget_message_for_test(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
    ) -> Result<(), MailError> {
        self.store.lock().unwrap().remove_message(account_id, mailbox, uid)
    }

    /// A body, with the preview the reader would have written. The preview is
    /// the half of a message the search index cannot get from a header fetch,
    /// so a test about search without this door would be a test about subjects.
    #[doc(hidden)]
    pub fn store_body_for_test(
        &self,
        account_id: &str,
        mailbox: &str,
        body: &MessageBody,
        preview: &str,
    ) -> Result<(), MailError> {
        self.store.lock().unwrap().put_body(account_id, mailbox, body, preview, b"")
    }
}

/// What a stranger's bytes go through before a person sees them, for `tests/hostile.rs`.
#[doc(hidden)]
pub mod hostile {
    pub fn read_letter(raw: &[u8]) {
        let body = crate::mime::parse_body(1, raw);
        let _ = crate::mime::unsubscribe_info(raw);
        let _ = crate::mime::preview_of(&body);
        let _ = crate::mime::plain_text(&body, 300);
        if let Some(html) = body.html {
            let _ = crate::mime::html_to_text(&html);
            let _ = crate::quote::html_without_quote("Re: x".into(), html);
        }
        if let Some(text) = body.text {
            let _ = crate::quote::text_without_quote("Re: x".into(), text);
        }
        let _ = crate::notes::parse("x", raw);
        let _ = crate::sender_check::check("Anna \u{130} PayPal", "a@x.test", raw);
    }

    pub fn read_calendar(raw: &[u8]) {
        let text = String::from_utf8_lossy(raw);
        let events = crate::ical::parse_events(&text);
        let day = 1_798_000_000;
        let _ = crate::ical::expand(&events, day - 40 * 86_400, day + 400 * 86_400);
        let _ = crate::ical::bounds(&events);
        for e in &events {
            if let Some(r) = &e.rrule {
                let _ = crate::ical::rule_summary(r);
            }
        }
        let _ = crate::ical::set_partstat(&text, &["b@x.test".into()], "ACCEPTED");
        let _ = crate::ical::itip_reply(&text, "b@x.test", "ACCEPTED", "x");
        let _ = crate::ical::stored_invitation(&text, true);
        let _ = crate::ical::exclude_occurrence(&text, day);
        let _ = crate::ical::attachment_body(&text, "a.txt");
    }
}
