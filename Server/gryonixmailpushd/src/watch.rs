//! One watcher per registration: log in with the stored secret, wait for the
//! mailbox to change, tell Apple to wake the phone.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use gryonixmailcore::push_client::Detail;
use gryonixmailcore::{AccountConfig, MailEngine, MailError, MailProtocol};
use tokio::task::JoinHandle;

use crate::apns::{Apns, Outcome};
use crate::db::{Db, Registration};
use crate::notice::{self, Item};

/// No more than one push per registration in this long, however busy the box.
const MIN_PUSH_GAP: Duration = Duration::from_secs(15);
/// A registration whose login is refused this many times in a row is dropped:
/// the password was changed or revoked, and retrying forever helps nobody.
const MAX_AUTH_FAILURES: u32 = 5;
/// How often a Microsoft mailbox is looked at (there is no IDLE for it).
const OAUTH_POLL: Duration = Duration::from_secs(45);

/// How long after a letter was read the phone is woken: whoever reads one often reads the next.
const READ_WAIT: Duration = Duration::from_secs(5);
/// And how often at most. iOS lets an app be woken only a few times an hour.
const READ_GAP: Duration = Duration::from_secs(60);
/// Letters remembered per mailbox, only by their numbers and only in memory.
const TOLD_MAX: usize = 100;

/// The letters a phone was told of that nobody has read yet.
#[derive(Default)]
pub struct Told {
    letters: Vec<(String, u32)>,
    last: Option<Instant>,
    waiting: Arc<std::sync::atomic::AtomicBool>,
}

impl Told {
    pub fn add(&mut self, mailbox: &str, uid: u32) {
        self.letters.push((mailbox.to_string(), uid));
        let over = self.letters.len().saturating_sub(TOLD_MAX);
        self.letters.drain(..over);
    }

    /// Forgets those that were read or are gone, as `unread` says; whether there were any.
    pub fn settle(&mut self, unread: impl Fn(&str, u32) -> bool) -> bool {
        let before = self.letters.len();
        self.letters.retain(|(mailbox, uid)| unread(mailbox, *uid));
        self.letters.len() < before
    }
}

pub struct Watchers {
    db: Arc<Db>,
    apns: Arc<Apns>,
    tasks: Mutex<HashMap<String, JoinHandle<()>>>,
}

/// The mailbox settings out of a registration payload.
pub fn parse_account(reg: &Registration) -> Option<(AccountConfig, String)> {
    let doc: serde_json::Value = serde_json::from_str(&reg.secret_json).ok()?;
    let a = &doc["account"];
    let text = |k: &str| a[k].as_str().unwrap_or("").to_string();
    let protocol = if a["protocol"].as_str() == Some("jmap") { MailProtocol::Jmap } else { MailProtocol::Imap };
    Some((
        AccountConfig {
            id: reg.id.clone(),
            email: text("email"),
            display_name: String::new(),
            imap_host: text("imap_host"),
            imap_port: a["imap_port"].as_u64().unwrap_or(993) as u16,
            smtp_host: String::new(),
            smtp_port: 0,
            login: text("login"),
            protocol,
            jmap_url: text("jmap_url"),
            // Newer settings of the core (security, trusted certificate, ...)
            // are not part of a registration: public certificates, implicit TLS.
            ..AccountConfig::default()
        },
        doc["password"].as_str()?.to_string(),
    ))
}

/// The mailbox of a Microsoft sign-in. The servers are Microsoft's, fixed here: a registration
/// cannot point a token at any other host.
fn oauth_config(reg: &Registration, tokens: &crate::oauth::Tokens) -> AccountConfig {
    let doc: serde_json::Value = serde_json::from_str(&reg.secret_json).unwrap_or_default();
    let email = doc["account"]["email"].as_str().unwrap_or("").to_string();
    let mut c = AccountConfig { id: reg.id.clone(), email: email.clone(), login: email, ..AccountConfig::default() };
    if tokens.provider == "microsoftGraph" {
        c.protocol = MailProtocol::Graph;
    } else {
        c.protocol = MailProtocol::Imap;
        c.imap_host = "outlook.office365.com".into();
        c.imap_port = 993;
    }
    c
}

/// How much the person let this mailbox's pushes say, and the key their
/// phone decrypts it with. Registrations from before the choice existed (and
/// any that name no key) fall back to the silent wake.
pub fn parse_detail(reg: &Registration) -> (Detail, Option<[u8; 32]>) {
    let doc: serde_json::Value = serde_json::from_str(&reg.secret_json).unwrap_or_default();
    let detail = doc["detail"].as_str().and_then(Detail::parse).unwrap_or(Detail::Wake);
    let key = doc["push_key"].as_str().and_then(notice::parse_key);
    match (detail, key) {
        (Detail::Wake, _) => (Detail::Wake, None),
        (d, Some(k)) => (d, Some(k)),
        (_, None) => (Detail::Wake, None),
    }
}

/// The bell a registration names, if it is one: `https://<host>/bell/v1/send/<64 hex digits>`.
pub fn bell_of(doc: &serde_json::Value) -> Option<&str> {
    let bell = doc["bell"].as_str()?;
    let (host, id) = bell.strip_prefix("https://")?.split_once("/bell/v1/send/")?;
    let named = !host.is_empty() && host.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-'));
    (named && id.len() == 64 && id.chars().all(|c| c.is_ascii_hexdigit())).then_some(bell)
}

/// Where the pushes of a registration go: to its bell, or to the phone through Apple.
pub fn address(reg: &Registration) -> String {
    serde_json::from_str::<serde_json::Value>(&reg.secret_json)
        .ok()
        .and_then(|doc| bell_of(&doc).map(str::to_string))
        .unwrap_or_else(|| reg.device_token.clone())
}

/// Whether the app of this registration knows the push that says "something was read elsewhere".
pub fn understands_reads(reg: &Registration) -> bool {
    serde_json::from_str::<serde_json::Value>(&reg.secret_json).is_ok_and(|doc| doc["reads"] == true)
}

impl Watchers {
    pub fn new(db: Arc<Db>, apns: Arc<Apns>) -> Arc<Self> {
        Arc::new(Self { db, apns, tasks: Mutex::new(HashMap::new()) })
    }

    pub fn running(&self) -> usize {
        self.tasks.lock().unwrap().len()
    }

    pub fn start(self: &Arc<Self>, reg: Registration) {
        let me = self.clone();
        let id = reg.id.clone();
        let handle = tokio::spawn(async move { me.run(reg).await });
        if let Some(old) = self.tasks.lock().unwrap().insert(id, handle) {
            old.abort();
        }
    }

    pub fn stop(&self, id: &str) {
        if let Some(h) = self.tasks.lock().unwrap().remove(id) {
            h.abort();
        }
    }

    async fn run(self: Arc<Self>, reg: Registration) {
        if let Some(tokens) = crate::oauth::parse(&reg.secret_json) {
            return self.run_oauth(reg, tokens).await;
        }
        let Some((config, password)) = parse_account(&reg) else {
            self.db.remove(&reg.id);
            return;
        };
        let (detail, key) = parse_detail(&reg);
        let Ok(engine) = MailEngine::new(":memory:".into()) else { return };
        let mut backoff = Duration::from_secs(5);
        let mut auth_failures = 0u32;
        let mut last_push: Option<Instant> = None;
        let mut told = Told::default();

        loop {
            // Logging in is what `add_account` does; it also hands the engine
            // the password for the watch that follows.
            if let Err(e) = engine.add_account(config.clone(), password.clone()).await {
                eprintln!("watch {}: login failed: {e}", &reg.account_id[..8.min(reg.account_id.len())]);
                if matches!(e, MailError::Auth { .. }) {
                    auth_failures += 1;
                    if auth_failures >= MAX_AUTH_FAILURES {
                        self.db.remove(&reg.id);
                        self.tasks.lock().unwrap().remove(&reg.id);
                        return;
                    }
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(600));
                continue;
            }
            auth_failures = 0;

            // An Inbox seen for the first time is history, not news: the first
            // check only records where things stand.
            if detail != Detail::Wake {
                let _ = engine.check_new_mail(reg.id.clone()).await;
            }

            loop {
                match engine.watch_mailbox(reg.id.clone(), "INBOX".into(), 600).await {
                    Ok(true) => {
                        eprintln!("watch {}: change seen", &reg.account_id[..8.min(reg.account_id.len())]);
                        backoff = Duration::from_secs(5);
                        let outcomes = if let Some(key) = key.as_ref().filter(|_| detail != Detail::Wake) {
                            self.send_news(&reg, &engine, detail, key, &mut told).await
                        } else {
                            if last_push.is_some_and(|t| t.elapsed() < MIN_PUSH_GAP) {
                                continue;
                            }
                            last_push = Some(Instant::now());
                            vec![self.apns.silent(&address(&reg), reg.sandbox, &reg.account_id).await]
                        };
                        if outcomes.iter().any(|o| *o == Outcome::DeviceGone) {
                            // The phone no longer wants anything: drop every
                            // registration it had, and the passwords with them.
                            for id in self.db.remove_device(&reg.device_token) {
                                self.stop(&id);
                            }
                            return;
                        }
                    }
                    Ok(false) => backoff = Duration::from_secs(5),
                    Err(_) => break, // reconnect through the outer loop
                }
            }
            tokio::time::sleep(backoff).await;
            backoff = (backoff * 2).min(Duration::from_secs(600));
        }
    }

    /// A mailbox signed in with Microsoft: there is no IDLE to wait on with a token that
    /// lasts an hour, so the relay looks at the Inbox about every 45 seconds with a fresh
    /// access token, and speaks only when something new is there. It always connects to
    /// Microsoft's own servers, never to an address from the registration.
    async fn run_oauth(self: Arc<Self>, reg: Registration, mut tokens: crate::oauth::Tokens) {
        let short = reg.account_id[..8.min(reg.account_id.len())].to_string();
        let (detail, key) = parse_detail(&reg);
        let key = key.filter(|_| detail != Detail::Wake);
        let config = oauth_config(&reg, &tokens);
        let Ok(http) = reqwest::Client::builder().connect_timeout(Duration::from_secs(15)).user_agent("gryonixmailpushd").build() else { return };
        let Ok(engine) = MailEngine::new(":memory:".into()) else { return };
        let mut access_until = Instant::now();
        let mut ready = false;
        let mut backoff = Duration::from_secs(5);
        let mut refused = 0u32;
        let mut last_push: Option<Instant> = None;
        let mut told = Told::default();

        loop {
            // A new access token a few minutes before the old one runs out.
            if !ready || Instant::now() + Duration::from_secs(300) >= access_until {
                match crate::oauth::refresh(&http, &tokens).await {
                    Ok(fresh) => {
                        refused = 0;
                        access_until = Instant::now() + Duration::from_secs(fresh.expires_in);
                        if let Some(newer) = fresh.refresh.filter(|r| *r != tokens.refresh) {
                            if let Some(json) = crate::oauth::with_refresh(&reg.secret_json_latest(&self.db), &newer) {
                                self.db.update_secret(&reg.id, &json);
                            }
                            tokens.refresh = newer;
                        }
                        let secret = gryonixmailcore::oauth_secret(fresh.access);
                        let logged = if ready {
                            engine.unlock(reg.id.clone(), secret);
                            Ok(())
                        } else {
                            engine.add_account(config.clone(), secret).await
                        };
                        if let Err(e) = logged {
                            eprintln!("watch {short}: login failed: {e}");
                            tokio::time::sleep(backoff).await;
                            backoff = (backoff * 2).min(Duration::from_secs(600));
                            continue;
                        }
                        if !ready {
                            ready = true;
                            // What is in the Inbox now is history, not news.
                            let _ = engine.check_new_mail(reg.id.clone()).await;
                        }
                    }
                    Err(crate::oauth::Failure::Refused(why)) => {
                        refused += 1;
                        eprintln!("watch {short}: Microsoft refused the token ({why})");
                        if refused >= 3 {
                            self.db.remove(&reg.id);
                            self.tasks.lock().unwrap().remove(&reg.id);
                            return;
                        }
                        tokio::time::sleep(backoff).await;
                        continue;
                    }
                    Err(crate::oauth::Failure::Temporary(why)) => {
                        eprintln!("watch {short}: token refresh failed ({why})");
                        tokio::time::sleep(backoff).await;
                        backoff = (backoff * 2).min(Duration::from_secs(600));
                        continue;
                    }
                }
            }

            let outcomes = if let Some(key) = key.as_ref() {
                self.send_news(&reg, &engine, detail, key, &mut told).await
            } else {
                match engine.check_new_mail(reg.id.clone()).await {
                    Ok(news) if !news.is_empty() && !last_push.is_some_and(|t| t.elapsed() < MIN_PUSH_GAP) => {
                        last_push = Some(Instant::now());
                        vec![self.apns.silent(&address(&reg), reg.sandbox, &reg.account_id).await]
                    }
                    Ok(_) => vec![],
                    Err(e) => {
                        eprintln!("watch {short}: checking failed: {e}");
                        tokio::time::sleep(backoff).await;
                        backoff = (backoff * 2).min(Duration::from_secs(600));
                        continue;
                    }
                }
            };
            backoff = Duration::from_secs(5);
            if outcomes.iter().any(|o| *o == Outcome::DeviceGone) {
                for id in self.db.remove_device(&reg.device_token) {
                    self.stop(&id);
                }
                return;
            }
            tokio::time::sleep(OAUTH_POLL).await;
        }
    }

    /// Something the phone was told of was read on another device: it is woken, a moment later and once
    /// for all of them, to take the notices off. An app too old to know this push is not sent it.
    fn tell_read(&self, reg: &Registration, engine: &Arc<MailEngine>, told: &mut Told) {
        use std::sync::atomic::Ordering;
        // What cannot be looked up counts as unread: it is asked about again the next time.
        let any = told.settle(|mailbox, uid| match engine.cached_message(reg.id.clone(), mailbox.to_string(), uid) {
            Ok(Some(h)) => !h.seen,
            Ok(None) => false,
            Err(_) => true,
        });
        if !any || told.waiting.swap(true, Ordering::SeqCst) {
            return;
        }
        let wait = told.last.map_or(READ_WAIT, |t| READ_GAP.saturating_sub(t.elapsed()).max(READ_WAIT));
        told.last = Some(Instant::now() + wait);
        let (apns, reg, waiting) = (self.apns.clone(), reg.clone(), told.waiting.clone());
        tokio::spawn(async move {
            tokio::time::sleep(wait).await;
            // First, so that a letter read from now on is told of again.
            waiting.store(false, Ordering::SeqCst);
            let outcome = apns.read_elsewhere(&address(&reg), reg.sandbox, &reg.account_id).await;
            eprintln!("watch {}: read elsewhere: {outcome:?}", &reg.account_id[..8.min(reg.account_id.len())]);
        });
    }

    /// Look at what arrived, build the notices the chosen detail allows, seal
    /// each and send it.
    async fn send_news(&self, reg: &Registration, engine: &Arc<MailEngine>, detail: Detail, key: &[u8; 32], told: &mut Told) -> Vec<Outcome> {
        let news = match engine.check_new_mail(reg.id.clone()).await {
            Ok(n) => n,
            Err(e) => {
                eprintln!("watch {}: checking new mail failed: {e}", &reg.account_id[..8.min(reg.account_id.len())]);
                return vec![];
            }
        };
        eprintln!("watch {}: {} new", &reg.account_id[..8.min(reg.account_id.len())], news.len());
        self.tell_read(reg, engine, told);
        if understands_reads(reg) {
            news.iter().for_each(|h| told.add(&h.mailbox, h.uid));
        }
        if news.is_empty() {
            return vec![];
        }
        let label = parse_account(reg).map(|(c, _)| c.email).unwrap_or_default();
        // Who matters to this device, and whether its newsletters are silent. Only where the person let
        // the relay read who a letter is from.
        let reads = detail != Detail::Wake && detail != Detail::Fact;
        let wishes = if reads { self.db.live_wishes(&reg.device_token) } else { Default::default() };
        let mut items = Vec::with_capacity(news.len());
        for h in &news {
            // The text is only fetched when it will be shown.
            let text = if detail == Detail::Full && news.len() <= notice::MAX_INDIVIDUAL {
                engine.message_text(reg.id.clone(), h.mailbox.clone(), h.uid, 1200).await.unwrap_or_default()
            } else {
                String::new()
            };
            let vip = wishes.vip.contains(&h.from_addr.to_lowercase());
            let quiet = wishes.quiet_news && !vip && {
                let listed = !text.is_empty()
                    && matches!(engine.unsubscribe_info(reg.id.clone(), h.mailbox.clone(), h.uid).await, Ok(Some(_)));
                notice::is_newsletter(&h.from_addr, &h.subject, listed)
            };
            items.push(Item { header: h, text, vip, quiet });
        }
        // The island for new mail, for the phones that asked: the sender and the subject (the relay
        // has them at these levels), the start of the text only at "Full".
        let mut island_instead = Vec::new();
        if reads {
            // The newest one from somebody who matters, or else the newest that is no newsletter.
            if let Some(last) = items.iter().rfind(|i| i.vip).or_else(|| items.iter().rfind(|i| !i.quiet)) {
                let h = last.header;
                let who = if h.from_name.trim().is_empty() { h.from_addr.clone() } else { h.from_name.clone() };
                let preview: String = last.text.split_whitespace().collect::<Vec<_>>().join(" ");
                island_instead = crate::live::mail_arrived(&self.db, &self.apns, &crate::live::Arrived {
                    account_id: &reg.account_id, account_label: &label, sender: &who, subject: &h.subject, preview: &preview,
                    mailbox: &h.mailbox, uid: h.uid, count: items.len(),
                }, (last.vip && wishes.island).then_some(reg.device_token.as_str()), crate::apns::now_secs()).await;
            }
        }
        let sealed: Vec<String> = notice::compose(detail, &label, &items).iter().map(|plain| notice::seal(key, &reg.account_id, plain)).collect();
        // The island instead of the notification. Refused by Apple: the ordinary alert goes now (below).
        // Accepted but not confirmed in time: the ordinary alert too. The phone allows only so many
        // starts by push in an hour and drops the rest without a word, and a letter told of twice is
        // better than one told of silently.
        if !island_instead.is_empty() && crate::live::island_accepted(&self.db, &island_instead) {
            let (db, apns, reg) = (self.db.clone(), self.apns.clone(), reg.clone());
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_secs(crate::live::MAIL_CONFIRM_SECONDS)).await;
                if crate::live::island_confirmed(&db, &island_instead) {
                    return;
                }
                eprintln!("watch {}: island not confirmed, sending the notification", &reg.account_id[..8.min(reg.account_id.len())]);
                for s in sealed {
                    apns.alert(&address(&reg), reg.sandbox, &reg.account_id, &s).await;
                }
            });
            return vec![];
        }
        let mut out = vec![];
        for s in sealed {
            out.push(self.apns.alert(&address(&reg), reg.sandbox, &reg.account_id, &s).await);
        }
        out
    }
}

impl Registration {
    /// The registration's secret as stored now: a newer refresh token may have been written since
    /// this copy was read.
    fn secret_json_latest(&self, db: &Db) -> String {
        db.all().into_iter().find(|r| r.id == self.id).map(|r| r.secret_json).unwrap_or_else(|| self.secret_json.clone())
    }
}
