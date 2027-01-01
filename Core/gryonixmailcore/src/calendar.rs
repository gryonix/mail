//! The calendar side of the engine: what the app sees (`CalendarSource`,
//! `CalendarEventRecord`), and the glue between the cache (`store.rs`), the
//! protocol (`caldav.rs`) and the file format (`ical.rs`).
//!
//! The same rules as for mail hold. The cache answers first: `calendar_cached_*`
//! touch no network, so a month can be drawn at once and offline, and the app
//! then refreshes with `calendar_sync_*`. The password is only in memory. A
//! write is never optimistic: the event is shown as saved when the server has
//! accepted it, and a server that says the event changed meanwhile is a
//! conflict the person is told about, not something quietly overwritten.

mod graph;
mod carry;
mod copying;
mod manage;
mod reminders;
pub use copying::{CopyMark, CopyRefused, CopyStep};
pub use reminders::{ReminderInput, ReminderRecord};

use std::collections::HashMap;
use std::sync::Arc;

use chrono::{Duration, NaiveDateTime};
use chrono_tz::Tz;

use crate::caldav::{self, Cond};
use crate::error::MailError;
use crate::ical::{self, Edit, RruleChange, Vevent, Zone};
use crate::model::AccountConfig;
use crate::store::StoredCalendar;
use crate::MailEngine;

/// One calendar of an account.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CalendarSource {
    pub account_id: String,
    /// Stable for the calendar on its server: pass it back to every other call.
    pub id: String,
    pub name: String,
    /// `#RRGGBB`, or empty when the server has no color for it.
    pub color_hex: String,
    /// The person may not change it (a holiday calendar, one shared for reading).
    pub read_only: bool,
    /// The server's own order of its calendars, from 0.
    pub position: u32,
    /// Holds events.
    #[uniffi(default = true)]
    pub events: bool,
    /// Holds reminders: a list of the Reminders kind.
    #[uniffi(default = false)]
    pub todos: bool,
}

/// One event, or one occurrence of a repeating event, as the app draws it.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CalendarEventRecord {
    /// Unique among everything on screen: the file, and the occurrence in it.
    pub id: String,
    pub account_id: String,
    pub calendar_id: String,
    pub uid: String,
    /// Where the event's file is on the server: pass it back to save or delete it.
    pub href: String,
    /// The version of the file this was read from: pass it back to save or
    /// delete it, so a change made elsewhere meanwhile is noticed.
    pub etag: String,
    pub title: String,
    pub location: String,
    pub notes: String,
    pub url: String,
    pub organizer: String,
    /// Seconds since 1970. A whole-day event starts at the start of its day on
    /// the person's own clock.
    pub start_unix: i64,
    /// For a whole-day event: the start of the day after its last day.
    pub end_unix: i64,
    pub all_day: bool,
    /// `CONFIRMED`, `TENTATIVE`, `CANCELLED`, or empty.
    pub status: String,
    /// The repeat rule of the series (`FREQ=WEEKLY;BYDAY=MO`), empty if none or
    /// if the server sent only single occurrences.
    pub rrule: String,
    /// `daily`, `weekly`, `monthly`, `yearly`, or empty: for wording the repeat.
    pub repeat_freq: String,
    pub repeat_interval: u32,
    /// The event belongs to a repeating series.
    pub has_repeat: bool,
    /// This record is one occurrence of a series (then `recurrence_id_unix` is set).
    pub is_instance: bool,
    /// Where this occurrence stood in its series before anyone moved it; what
    /// "this one" means when saving or deleting a repeating event.
    pub recurrence_id_unix: Option<i64>,
    /// Its calendar cannot be changed.
    pub read_only: bool,
    /// Minutes before the start the alert goes off; -1 for none.
    pub alarm_minutes: i32,
    /// Minutes of travel before the start; 0 for none.
    pub travel_minutes: u32,
    /// The files the event carries.
    pub attachments: Vec<EventAttachment>,
    /// The IANA zone the event's start is written in; empty for UTC or no zone.
    pub time_zone: String,
    /// The people asked to it.
    #[uniffi(default = [])]
    pub attendees: Vec<EventAttendee>,
    /// The organiser's address, without `mailto:`.
    #[uniffi(default = "")]
    pub organizer_email: String,
    /// The event leaves the time free (`TRANSP:TRANSPARENT`).
    #[uniffi(default = false)]
    pub shows_free: bool,
    /// It came as an invitation by mail: an answer goes back by mail.
    #[uniffi(default = false)]
    pub reply_by_mail: bool,
    /// The second alert, in minutes before the start; -1 for none.
    #[uniffi(default = -1)]
    pub alarm2_minutes: i32,
    /// Marked private: others who see the calendar see only that the time is taken.
    #[uniffi(default = false)]
    pub is_private: bool,
    /// What the person wrote to the organiser with their answer.
    #[uniffi(default = "")]
    pub my_comment: String,
}

/// Someone asked to an event.
#[derive(Debug, Clone, uniffi::Record)]
pub struct EventAttendee {
    pub name: String,
    pub email: String,
    /// `NEEDS-ACTION`, `ACCEPTED`, `DECLINED`, `TENTATIVE`, `DELEGATED`, or empty.
    pub status: String,
    /// `REQ-PARTICIPANT`, `OPT-PARTICIPANT`, `CHAIR`, `NON-PARTICIPANT`, or empty.
    pub role: String,
}

/// An answer to an invitation, as it was kept.
#[derive(Debug, Clone, uniffi::Record)]
pub struct InvitationAnswer {
    pub record: CalendarEventRecord,
    /// The iTIP `REPLY` to mail to the organiser; empty when the calendar's
    /// server tells the organiser itself.
    pub reply_ics: String,
    pub organizer_email: String,
    /// Which of the person's addresses was on the list.
    pub my_email: String,
}

/// A file on an event.
#[derive(Debug, Clone, uniffi::Record)]
pub struct EventAttachment {
    pub name: String,
    pub mime: String,
    /// Bytes of a file kept in the event; 0 for a link.
    pub size: u64,
}

/// A file to put on an event.
#[derive(Debug, Clone, uniffi::Record)]
pub struct EventAttachmentUpload {
    pub name: String,
    pub mime: String,
    pub data: Vec<u8>,
}

/// What the editor hands back: a new event (`href` empty) or a changed one.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CalendarEventInput {
    pub calendar_id: String,
    /// Empty for a new event.
    pub href: String,
    /// The `etag` of the record being changed; empty for a new event.
    pub etag: String,
    /// Empty for a new event (one is made); else the record's.
    pub uid: String,
    pub title: String,
    pub location: String,
    pub notes: String,
    pub url: String,
    pub start_unix: i64,
    /// For a whole-day event: the start of the day after its last day.
    pub end_unix: i64,
    pub all_day: bool,
    /// The IANA name (`Europe/Berlin`) the times are written in; empty keeps
    /// the event's own zone, or UTC for a new event. A repeating event should
    /// be given one, so that it stays at the same hour over summer time.
    pub time_zone: String,
    /// `None`: the repeat is left as it is (a new event does not repeat). `Some("")`:
    /// the event does not repeat. `Some("FREQ=WEEKLY;BYDAY=MO")`: it repeats so.
    pub rrule: Option<String>,
    /// The `recurrence_id_unix` of the occurrence being edited, if the event
    /// was read as an occurrence of a series.
    pub recurrence_id_unix: Option<i64>,
    /// `None`: the alerts stay as they are. `Some(-1)`: none. `Some(n)`: one, n minutes before the start.
    #[uniffi(default = None)]
    pub alarm_minutes: Option<i32>,
    /// `None`: stays. `Some(0)`: no travel time. `Some(n)`: n minutes.
    #[uniffi(default = None)]
    pub travel_minutes: Option<i32>,
    #[uniffi(default = [])]
    pub attachments_add: Vec<EventAttachmentUpload>,
    /// Names of files to take off.
    #[uniffi(default = [])]
    pub attachments_remove: Vec<String>,
    /// `None`: stays. `Some(true)`: shown as free, `Some(false)`: as busy.
    #[uniffi(default = None)]
    pub shows_free: Option<bool>,
    /// The second alert: `None` stays, `Some(-1)` none, `Some(n)` n minutes before the start.
    #[uniffi(default = None)]
    pub alarm2_minutes: Option<i32>,
    /// `None`: stays. `Some(true)`: private.
    #[uniffi(default = None)]
    pub is_private: Option<bool>,
}

/// A file of an event, opened: its bytes, or the address it lives at (`url`, then `data` is empty).
#[derive(Debug, Clone, uniffi::Record)]
pub struct EventAttachmentFile {
    pub name: String,
    pub mime: String,
    pub data: Vec<u8>,
    pub url: String,
}

/// Which occurrences of a repeating event a change is for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CalendarScope {
    /// Only the occurrence named by `recurrence_id_unix`.
    ThisOne,
    /// That occurrence and every later one.
    ThisAndFuture,
    /// The whole series. For an event that does not repeat, the event.
    AllEvents,
}

/// Whether the message of a `MailError::Protocol` from a calendar write says
/// the event was changed on the server meanwhile (the person should look at
/// the current version and decide), as opposed to the write having failed.
#[uniffi::export]
pub fn calendar_is_conflict(message: String) -> bool {
    message.starts_with(caldav::CONFLICT)
}

// MARK: - Records

fn source(account_id: &str, c: &StoredCalendar) -> CalendarSource {
    CalendarSource {
        account_id: account_id.to_string(),
        id: c.id.clone(),
        name: c.name.clone(),
        color_hex: c.color.clone(),
        read_only: c.read_only,
        position: c.position,
        events: c.events,
        todos: c.todos,
    }
}

/// The records of every occurrence in `from..to` of the event files given.
/// `replace` holds files the server wrote the repeats out of itself, which
/// stand in for the cached ones where this side cannot expand the rule.
fn records_of(
    account_id: &str,
    cal: &StoredCalendar,
    files: &[caldav::Resource],
    from: i64,
    to: i64,
    replace: &HashMap<String, String>,
) -> Vec<CalendarEventRecord> {
    let mut out = Vec::new();
    for f in files {
        let ics = replace.get(&f.href).unwrap_or(&f.ics);
        let events = ical::parse_events(ics);
        for inst in ical::expand(&events, from, to) {
            out.push(record(account_id, cal, &f.href, &f.etag, &events, &inst));
        }
    }
    out.sort_by(|a, b| (a.start_unix, a.end_unix, &a.id).cmp(&(b.start_unix, b.end_unix, &b.id)));
    out
}

fn record(account_id: &str, cal: &StoredCalendar, href: &str, etag: &str, events: &[Vevent], inst: &ical::Instance) -> CalendarEventRecord {
    let e = &events[inst.event];
    // A changed occurrence has no rule of its own: the series' is the one to show.
    let rrule = events
        .iter()
        .find(|m| m.uid == e.uid && m.recurrence_id.is_none() && m.rrule.is_some())
        .and_then(|m| m.rrule.clone())
        .unwrap_or_default();
    let (repeat_freq, repeat_interval) = if rrule.is_empty() { (String::new(), 1) } else { ical::rule_summary(&rrule) };
    CalendarEventRecord {
        // Every event of a subscription stands in the same file: its own name and calendar tell it from
        // the others of that hour or day, of this subscription and of the next one.
        id: if is_subs(account_id) {
            format!("{}/{}#{}", cal.id, e.uid, inst.recurrence.unwrap_or(inst.start))
        } else {
            format!("{href}#{}", inst.recurrence.unwrap_or(inst.start))
        },
        account_id: account_id.to_string(),
        calendar_id: cal.id.clone(),
        uid: e.uid.clone(),
        href: href.to_string(),
        etag: etag.to_string(),
        title: e.summary.clone(),
        location: e.location.clone(),
        notes: e.description.clone(),
        url: e.url.clone(),
        organizer: e.organizer.clone(),
        start_unix: inst.start,
        end_unix: inst.end,
        all_day: inst.all_day,
        status: e.status.clone(),
        rrule,
        repeat_freq,
        repeat_interval,
        has_repeat: inst.repeats || e.ews_repeat,
        is_instance: inst.recurrence.is_some() || e.ews_repeat,
        recurrence_id_unix: inst.recurrence.or(if e.ews_repeat { Some(inst.start) } else { None }),
        read_only: cal.read_only,
        alarm_minutes: e.alarm_minutes.map(|m| m as i32).unwrap_or(-1),
        travel_minutes: e.travel_minutes.max(0) as u32,
        attachments: e.attachments.iter().map(|a| EventAttachment { name: a.name.clone(), mime: a.mime.clone(), size: a.size }).collect(),
        time_zone: match e.start.map(|s| (s.zone, s.all_day)) {
            Some((Zone::Named(tz), false)) => tz.name().to_string(),
            _ => String::new(),
        },
        attendees: e
            .attendees
            .iter()
            .map(|a| EventAttendee { name: a.name.clone(), email: a.email.clone(), status: a.status.clone(), role: a.role.clone() })
            .collect(),
        organizer_email: e.organizer_email.clone(),
        shows_free: e.transp == "TRANSPARENT",
        reply_by_mail: e.reply_by_mail,
        alarm2_minutes: e.alarm2_minutes.map(|m| m as i32).unwrap_or(-1),
        is_private: e.private,
        my_comment: e.my_comment.clone(),
    }
}

/// The record for what was just written: the occurrence of `ics` nearest to
/// `from..to`, else its first.
fn record_near(account_id: &str, cal: &StoredCalendar, href: &str, etag: &str, ics: &str, from: i64, to: i64) -> Result<CalendarEventRecord, MailError> {
    let events = ical::parse_events(ics);
    let wide = [(from, to.max(from + 1)), (from - 366 * 86400, to + 366 * 86400)];
    for (a, b) in wide {
        if let Some(inst) = ical::expand(&events, a, b).into_iter().min_by_key(|i| (i.start - from).abs()) {
            return Ok(record(account_id, cal, href, etag, &events, &inst));
        }
    }
    let first = events.iter().position(|e| e.recurrence_id.is_none() && e.start.is_some()).unwrap_or(0);
    let o = events.get(first).and_then(|e| e.first()).ok_or_else(|| MailError::Protocol { message: "the saved event has no time".into() })?;
    let inst = ical::Instance { event: first, start: o.start, end: o.end, all_day: o.all_day, recurrence: None, repeats: events[first].rrule.is_some() };
    Ok(record(account_id, cal, href, etag, &events, &inst))
}

// MARK: - Edits

fn new_uid() -> String {
    let mut b: [u8; 16] = rand::random();
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = hex::encode(b);
    format!("{}-{}-{}-{}-{}@gryonixmail", &h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
}

/// The name an event's file gets: its uid, with whatever a path does not allow made harmless.
fn file_name(uid: &str) -> String {
    let safe: String = uid.chars().map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '@') { c } else { '_' }).collect();
    format!("{}.ics", safe.trim_start_matches('.'))
}

fn conflict() -> MailError {
    MailError::Protocol { message: format!("{}the event was changed on the server meanwhile", caldav::CONFLICT) }
}

fn same_etag(a: &str, b: &str) -> bool {
    let norm = |s: &str| s.trim().trim_start_matches("W/").trim_matches('"').to_string();
    norm(a) == norm(b)
}

fn edit_of(input: &CalendarEventInput) -> Result<Edit, MailError> {
    let tz = match input.time_zone.trim() {
        "" => None,
        name => Some(ical::zone_by_name(name).ok_or_else(|| MailError::Protocol { message: format!("not a time zone: {name}") })?),
    };
    let rrule = match &input.rrule {
        None => RruleChange::Keep,
        Some(r) if r.trim().is_empty() => RruleChange::Clear,
        Some(r) => {
            if ical::rule_summary(r).0.is_empty() {
                return Err(MailError::Protocol { message: format!("not a repeat rule: {r}") });
            }
            RruleChange::Set(r.trim().to_string())
        }
    };
    Ok(Edit {
        title: input.title.clone(),
        location: input.location.clone(),
        notes: input.notes.clone(),
        url: input.url.clone(),
        start: input.start_unix,
        end: input.end_unix,
        all_day: input.all_day,
        tz,
        rrule,
        alarm_minutes: input.alarm_minutes,
        alarm2_minutes: input.alarm2_minutes,
        private: input.is_private,
        travel_minutes: input.travel_minutes,
        attach_add: input.attachments_add.iter().map(|a| ical::Attach { name: a.name.clone(), mime: a.mime.clone(), data: a.data.clone() }).collect(),
        attach_remove: input.attachments_remove.clone(),
        shows_free: input.shows_free,
    })
}

/// Changing a whole series from one of its occurrences: the series keeps its
/// first day, and moves by as much as that occurrence was moved (on the wall
/// clock, so that summer time does not creep in).
fn shifted_to_series(master: &Vevent, slot: i64, e: &Edit) -> Edit {
    let Some(start) = master.start else { return e.clone() };
    let zone = if start.all_day { Zone::Floating } else { e.tz.map(Zone::Named).unwrap_or(start.zone) };
    let delta: Duration = ical::wall_in(e.start, zone) - ical::wall_in(slot, zone);
    let first_wall: NaiveDateTime = if start.all_day {
        start.wall
    } else {
        // The series' first start, on the clock of the zone the new times are in.
        ical::wall_in(start.unix(), zone)
    };
    let new_wall = first_wall.checked_add_signed(delta).unwrap_or(first_wall);
    let new_start = ical::instant(new_wall, zone);
    let mut shifted = e.clone();
    shifted.start = new_start;
    shifted.end = new_start + (e.end - e.start).max(0);
    if e.all_day {
        // Whole days: keep the number of them, whatever the clocks did.
        let days = ((e.end - e.start).max(0) + 43200) / 86400;
        let last = new_wall.checked_add_signed(Duration::days(days.max(1))).unwrap_or(new_wall);
        shifted.end = ical::instant(last, zone);
    }
    shifted
}

fn is_repeating(events: &[Vevent]) -> bool {
    events.iter().find(|e| e.recurrence_id.is_none()).is_some_and(|m| m.rrule.is_some() || !m.rdates.is_empty())
}

/// The account as the calendar sees it: the calendar's own login, if there is one.
pub(crate) fn calendar_account(config: &AccountConfig) -> AccountConfig {
    let mut c = config.clone();
    let own = config.calendar_login.trim();
    if !own.is_empty() {
        c.login = own.to_string();
    }
    c
}

/// The calendar of the app itself: it lives on the device, needs no server and
/// no account, and is the one a person without any calendar service uses.
pub const LOCAL_ACCOUNT: &str = "local";
const LOCAL_CALENDAR: &str = "main";

fn is_local(account_id: &str) -> bool {
    account_id == LOCAL_ACCOUNT
}

/// Calendars that are feeds read from a link (a subscription, public holidays):
/// kept on the device, read-only, fetched again now and then.
pub const SUBS_ACCOUNT: &str = "subs";
const SUBS_REFRESH_SECS: i64 = 6 * 3600;
const FEED_LIMIT: usize = 12 * 1024 * 1024;

fn is_subs(account_id: &str) -> bool {
    account_id == SUBS_ACCOUNT
}

/// `webcal://` is `https://` with another name.
fn feed_url(raw: &str) -> Result<String, MailError> {
    let t = raw.trim();
    let lower = t.to_ascii_lowercase();
    let url = if lower.starts_with("webcals://") {
        format!("https://{}", &t[10..])
    } else if lower.starts_with("webcal://") {
        format!("https://{}", &t[9..])
    } else {
        t.to_string()
    };
    if !(url.starts_with("https://") || url.starts_with("http://")) || reqwest::Url::parse(&url).is_err() {
        return Err(MailError::Protocol { message: "this is not a calendar address".into() });
    }
    Ok(url)
}

async fn fetch_feed(url: &str) -> Result<String, MailError> {
    let http = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .user_agent("gryonixMail")
        .build()
        .map_err(|e| MailError::Protocol { message: e.to_string() })?;
    let resp = http.get(url).send().await.map_err(|e| MailError::Protocol { message: e.to_string() })?;
    if !resp.status().is_success() {
        return Err(MailError::Protocol { message: format!("the calendar answered {}", resp.status().as_u16()) });
    }
    let bytes = resp.bytes().await.map_err(|e| MailError::Protocol { message: e.to_string() })?;
    if bytes.len() > FEED_LIMIT {
        return Err(MailError::Protocol { message: "the calendar is too big".into() });
    }
    let text = String::from_utf8_lossy(&bytes).into_owned();
    if !text.contains("BEGIN:VCALENDAR") {
        return Err(MailError::Protocol { message: "this is not a calendar".into() });
    }
    Ok(text)
}

/// The name a feed gives itself.
fn feed_name(ics: &str) -> Option<String> {
    ics.lines()
        .find_map(|l| l.strip_prefix("X-WR-CALNAME:"))
        .map(|n| n.trim().replace("\\,", ",").replace("\\;", ";"))
        .filter(|n| !n.is_empty())
}

fn now_unix() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn path_of(url: &str) -> String {
    if !url.contains("://") {
        // An event of the local calendar: its "address" is only a name.
        return url.to_string();
    }
    reqwest::Url::parse(url).map(|u| u.path().to_string()).unwrap_or_else(|_| url.to_string())
}

/// What the remembered calendar home starts with when the calendar is read through EWS.
const EWS_HOME: &str = "ews:";
/// Between the address and the login that worked, when it is not the one the account has.
const EWS_LOGIN_SEP: char = '\u{1}';

fn ews_home(url: &str, login: &Option<String>) -> String {
    match login {
        Some(l) => format!("{EWS_HOME}{url}{EWS_LOGIN_SEP}{l}"),
        None => format!("{EWS_HOME}{url}"),
    }
}

/// An address that names Exchange Web Services (`…/EWS/Exchange.asmx`) rather than a CalDAV server.
pub(crate) fn typed_ews(server: &str) -> bool {
    server.trim().trim_end_matches('/').to_ascii_lowercase().ends_with("/exchange.asmx")
}

fn is_exchange_error(e: &MailError) -> bool {
    matches!(e, MailError::Protocol { message } if message == caldav::EXCHANGE_NO_CALDAV)
}

/// Sign in to the account's Exchange server: the address typed in the calendar settings,
/// else the host that showed itself to be Exchange (both spellings of the path, because
/// some servers' front ends tell `/EWS/` from `/ews/`).
pub(crate) async fn ews_find(config: &AccountConfig, password: &str) -> Result<(crate::ews::Client, String, Option<String>), MailError> {
    let typed = config.calendar_server.trim();
    let mut urls: Vec<String> = Vec::new();
    if !typed.is_empty() {
        let base = crate::ews::endpoint(typed);
        urls.push(base.clone());
        urls.push(base.replace("/EWS/Exchange.asmx", "/ews/exchange.asmx"));
    } else {
        // First the addresses that really answer an NTLM sign-in: the host that gave away Exchange
        // may be only its IMAP door (`mail.`), with EWS on `webmail.`.
        for url in caldav::exchange_ews_guesses(config) {
            if crate::ews::ntlm_domain(&url).await.is_some() {
                urls.push(url);
                break;
            }
        }
        if let Some(host) = caldav::exchange_host(config).await {
            for url in [format!("https://{host}/ews/exchange.asmx"), format!("https://{host}/EWS/Exchange.asmx")] {
                if !urls.contains(&url) {
                    urls.push(url);
                }
            }
        }
    }
    let mut last: Option<MailError> = None;
    for url in urls {
        match crate::ews::Client::connect_at(config, password, &url).await {
            Ok(c) => return Ok((c, url, None)),
            Err(e @ MailError::Auth { .. }) => {
                // IMAP lets people in by a short login; Exchange's web side often wants `DOMAIN\name`.
                // The domain is asked of the server itself, and one more try is made — only one, so
                // a school's directory is not hammered with wrong guesses.
                let login = if config.login.trim().is_empty() { &config.email } else { &config.login };
                if !login.contains('\\') {
                    if let Some(domain) = crate::ews::ntlm_domain(&url).await {
                        let short = login.split('@').next().unwrap_or(login);
                        let with_domain = format!("{domain}\\{short}");
                        let mut c2 = config.clone();
                        c2.login = with_domain.clone();
                        if let Ok(c) = crate::ews::Client::connect_at(&c2, password, &url).await {
                            return Ok((c, url, Some(with_domain)));
                        }
                    }
                }
                return Err(e);
            }
            Err(e) => last = Some(e),
        }
    }
    Err(last.unwrap_or(MailError::NotFound { what: "an Exchange server for the calendar".into() }))
}

/// The calendars of an Exchange mailbox, in the shape the CalDAV ones have. Written to as far as the
/// server lets the person: a calendar they may not change answers with an error on saving.
/// The mailbox's calendars as Exchange lists them, and whether the list is whole
/// (see `calendar_folders`).
async fn ews_calendars(ews: &crate::ews::Client) -> Result<(Vec<caldav::RemoteCalendar>, bool), MailError> {
    let (folders, complete) = ews.calendar_folders().await?;
    let list = folders
        .into_iter()
        .enumerate()
        .map(|(i, f)| caldav::RemoteCalendar {
            id: f.id.clone(),
            url: f.id,
            name: f.name,
            color: String::new(),
            read_only: false,
            ctag: String::new(),
            sync_token: String::new(),
            order: i as i64,
            events: true,
            todos: false,
        })
        .collect();
    Ok((list, complete))
}

/// A short list (the server's answer for the other calendars did not come) with the
/// calendars already known added back, after what the server did list.
fn keep_known(mut list: Vec<caldav::RemoteCalendar>, known: &[StoredCalendar]) -> Vec<caldav::RemoteCalendar> {
    for c in known.iter().filter(|c| c.events) {
        if list.iter().any(|r| r.id == c.id) {
            continue;
        }
        list.push(caldav::RemoteCalendar {
            id: c.id.clone(),
            url: c.url.clone(),
            name: c.name.clone(),
            color: c.color.clone(),
            read_only: c.read_only,
            ctag: String::new(),
            sync_token: String::new(),
            order: list.len() as i64,
            events: true,
            todos: false,
        });
    }
    list
}

fn remote_source(account_id: &str, c: &caldav::RemoteCalendar, position: usize) -> CalendarSource {
    CalendarSource {
        account_id: account_id.to_string(),
        id: c.id.clone(),
        name: c.name.clone(),
        color_hex: c.color.clone(),
        read_only: c.read_only,
        position: position as u32,
        events: c.events,
        todos: c.todos,
    }
}

fn writable(cal: &StoredCalendar) -> Result<(), MailError> {
    if cal.read_only {
        return Err(MailError::Protocol { message: "this calendar is read-only".into() });
    }
    Ok(())
}

// MARK: - The engine

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// Check that an account's server has a calendar, before the person turns
    /// "Use as calendar" on: finds the server, signs in, lists the calendars.
    /// Nothing is written down for an account that is not saved yet.
    pub async fn calendar_verify(&self, config: AccountConfig, password: String) -> Result<Vec<CalendarSource>, MailError> {
        let config = calendar_account(&config);
        let server = Some(config.calendar_server.as_str()).filter(|s| !s.trim().is_empty());
        let client = match caldav::Client::discover(&config, &password, server).await {
            Ok(c) => c,
            Err(e) if is_exchange_error(&e) => {
                let (ews, url, login) = ews_find(&config, &password).await?;
                if self.store.lock().unwrap().account(&config.id).is_ok() {
                    self.store.lock().unwrap().set_calendar_home(&config.id, &ews_home(&url, &login))?;
                }
                return Ok(ews_calendars(&ews).await?.0.iter().enumerate().map(|(i, c)| remote_source(&config.id, c, i)).collect());
            }
            Err(e) => return Err(e),
        };
        let list = client.calendars().await?;
        if self.store.lock().unwrap().account(&config.id).is_ok() {
            self.store.lock().unwrap().set_calendar_home(&config.id, &client.home())?;
            self.caldav_clients.lock().unwrap().remove(&config.id);
        }
        Ok(list
            .iter()
            .enumerate()
            .map(|(i, c)| CalendarSource {
                account_id: config.id.clone(),
                id: c.id.clone(),
                name: c.name.clone(),
                color_hex: c.color.clone(),
                read_only: c.read_only,
                position: i as u32,
                events: c.events,
                todos: c.todos,
            })
            .collect())
    }

    /// Look for the account's calendars on `server` (an address, or a host:
    /// empty looks where the account's own settings and provider point), keep
    /// where they were found, and list them. For a server the automatic search
    /// does not reach.
    pub async fn calendar_discover(&self, account_id: String, server: String) -> Result<Vec<CalendarSource>, MailError> {
        if self.graph_client(&account_id)?.is_some() {
            return self.calendar_sync_calendars(account_id).await;
        }
        let (config, password) = self.calendar_credentials(&account_id)?;
        let server = if server.trim().is_empty() { config.calendar_server.clone() } else { server };
        // The address of an Exchange server's web services is not a CalDAV address: go straight to it.
        if typed_ews(&server) {
            let mut at = config.clone();
            at.calendar_server = server.trim().to_string();
            let (_, url, login) = ews_find(&at, &password).await?;
            self.store.lock().unwrap().set_calendar_home(&account_id, &ews_home(&url, &login))?;
            self.caldav_clients.lock().unwrap().remove(&account_id);
            return self.calendar_sync_calendars(account_id).await;
        }
        let client = match caldav::Client::discover(&config, &password, Some(server.as_str()).filter(|s| !s.trim().is_empty())).await {
            Ok(c) => c,
            Err(e) if is_exchange_error(&e) => {
                let (_, url, login) = ews_find(&config, &password).await?;
                self.store.lock().unwrap().set_calendar_home(&account_id, &ews_home(&url, &login))?;
                self.caldav_clients.lock().unwrap().remove(&account_id);
                return self.calendar_sync_calendars(account_id).await;
            }
            Err(e) => return Err(e),
        };
        self.store.lock().unwrap().set_calendar_home(&account_id, &client.home())?;
        self.caldav_clients.lock().unwrap().insert(account_id.clone(), Arc::new(client));
        self.calendar_sync_calendars(account_id).await
    }

    /// Subscribe to a calendar by its address (`webcal://` or `https://`): public
    /// holidays, a team's or a sports calendar. Read-only; kept and refreshed here.
    /// An empty `name` takes the one the feed gives itself.
    pub async fn calendar_subscribe(&self, url: String, name: String, color_hex: String) -> Result<CalendarSource, MailError> {
        let url = feed_url(&url)?;
        if let Some(have) = self.store.lock().unwrap().calendars(SUBS_ACCOUNT)?.into_iter().find(|c| c.url == url) {
            return Ok(source(SUBS_ACCOUNT, &have));
        }
        let ics = fetch_feed(&url).await?;
        let name = Some(name.trim().to_string()).filter(|n| !n.is_empty()).or_else(|| feed_name(&ics)).unwrap_or_else(|| {
            reqwest::Url::parse(&url).ok().and_then(|u| u.host_str().map(String::from)).unwrap_or_else(|| url.clone())
        });
        let id = hex::encode(rand::random::<[u8; 6]>());
        let color = if color_hex.trim().is_empty() { "#34C759".to_string() } else { color_hex };
        let store = self.store.lock().unwrap();
        store.put_subscription(SUBS_ACCOUNT, &id, &url, &name, &color)?;
        store.put_calendar_file(SUBS_ACCOUNT, &id, "feed", "", &ics)?;
        store.set_calendar_fetched(SUBS_ACCOUNT, &id, now_unix())?;
        Ok(source(SUBS_ACCOUNT, &store.calendar(SUBS_ACCOUNT, &id)?))
    }

    /// Stop following a subscription and forget its events.
    pub fn calendar_unsubscribe(&self, calendar_id: String) -> Result<(), MailError> {
        self.store.lock().unwrap().remove_calendar(SUBS_ACCOUNT, &calendar_id)
    }

    /// The calendars last seen on the server. No network.
    pub fn calendar_cached_calendars(&self, account_id: String) -> Result<Vec<CalendarSource>, MailError> {
        if is_local(&account_id) {
            self.store.lock().unwrap().ensure_local_calendar(LOCAL_ACCOUNT, LOCAL_CALENDAR, "Календарь", "#3478F6")?;
        }
        Ok(self.store.lock().unwrap().calendars(&account_id)?.iter().map(|c| source(&account_id, c)).collect())
    }

    /// Ask the server for the calendars (finding it first, the first time) and
    /// refresh the cached list.
    pub async fn calendar_sync_calendars(&self, account_id: String) -> Result<Vec<CalendarSource>, MailError> {
        if is_local(&account_id) || is_subs(&account_id) {
            return self.calendar_cached_calendars(account_id);
        }
        let remote = self.caldav_list(&account_id).await?;
        let mut store = self.store.lock().unwrap();
        store.replace_calendars(&account_id, &remote)?;
        Ok(store.calendars(&account_id)?.iter().map(|c| source(&account_id, c)).collect())
    }

    /// The events of the given calendars in `from_unix..to_unix` as last
    /// fetched. No network; repeating events are expanded from the cached files,
    /// so any month is right for as far as the files were fetched.
    pub fn calendar_cached_events(
        &self,
        account_id: String,
        calendar_ids: Vec<String>,
        from_unix: i64,
        to_unix: i64,
    ) -> Result<Vec<CalendarEventRecord>, MailError> {
        let store = self.store.lock().unwrap();
        let mut out = Vec::new();
        for id in calendar_ids {
            let Ok(cal) = store.calendar(&account_id, &id) else { continue };
            let files = store.calendar_files(&account_id, &id, from_unix, to_unix)?;
            out.extend(records_of(&account_id, &cal, &files, from_unix, to_unix, &HashMap::new()));
        }
        out.sort_by(|a, b| (a.start_unix, a.end_unix, &a.id).cmp(&(b.start_unix, b.end_unix, &b.id)));
        Ok(out)
    }

    /// Bring the cache up to date for `from_unix..to_unix` and return the events
    /// of the given calendars in it. A calendar the server says has not changed
    /// since the stretch was last fetched is not asked again.
    pub async fn calendar_sync_events(
        &self,
        account_id: String,
        calendar_ids: Vec<String>,
        from_unix: i64,
        to_unix: i64,
    ) -> Result<Vec<CalendarEventRecord>, MailError> {
        if to_unix <= from_unix {
            return Ok(Vec::new());
        }
        if is_local(&account_id) {
            return self.calendar_cached_events(account_id, calendar_ids, from_unix, to_unix);
        }
        if is_subs(&account_id) {
            // A feed that cannot be reached leaves what was fetched before.
            for id in &calendar_ids {
                let _ = self.refresh_feed(id, false).await;
            }
            return self.calendar_cached_events(account_id, calendar_ids, from_unix, to_unix);
        }
        if let Some((graph, me)) = self.graph_client(&account_id)? {
            return self.graph_sync_events(&account_id, &graph, &me, calendar_ids, from_unix, to_unix).await;
        }
        // An Exchange mailbox: the server expands repeats, and says nothing of what changed.
        if let Some(ews) = self.ews_client(&account_id).await? {
            let remote = self.ews_list(&account_id, &ews).await?;
            self.store.lock().unwrap().replace_calendars(&account_id, &remote)?;
            let me = self.calendar_credentials(&account_id)?.0.email;
            let mut out = Vec::new();
            for id in calendar_ids {
                let Some(rc) = remote.iter().find(|c| c.id == id && c.events) else { continue };
                let files = ews.calendar_view(&rc.url, &me, from_unix, to_unix).await?;
                self.store.lock().unwrap().store_calendar_window(&account_id, &id, (from_unix, to_unix), "", &files)?;
                let cal = self.store.lock().unwrap().calendar(&account_id, &id)?;
                let files = self.store.lock().unwrap().calendar_files(&account_id, &id, from_unix, to_unix)?;
                out.extend(records_of(&account_id, &cal, &files, from_unix, to_unix, &HashMap::new()));
            }
            out.sort_by(|a, b| (a.start_unix, a.end_unix, &a.id).cmp(&(b.start_unix, b.end_unix, &b.id)));
            return Ok(out);
        }
        // One request that also says which calendars changed, and refreshes
        // names, colors and rights while it is at it.
        let remote = self.caldav_list(&account_id).await?;
        self.store.lock().unwrap().replace_calendars(&account_id, &remote)?;
        let client = self.caldav_client(&account_id).await?;
        let mut out = Vec::new();
        for id in calendar_ids {
            let Some(rc) = remote.iter().find(|c| c.id == id && c.events) else { continue };
            let cal = self.store.lock().unwrap().calendar(&account_id, &id)?;
            let unchanged = !rc.ctag.is_empty()
                && rc.ctag == cal.ctag
                && cal.covered_to > cal.covered_from
                && cal.covered_from <= from_unix
                && cal.covered_to >= to_unix;
            let mut replace: HashMap<String, String> = HashMap::new();
            if !unchanged {
                let files = client.query(&cal.url, from_unix, to_unix, false).await?;
                // A repeat rule this side cannot expand is expanded by the server instead
                // (once, and only for those files).
                let needs_server = files.iter().any(|f| {
                    ical::parse_events(&f.ics).iter().any(|e| e.rrule.as_deref().is_some_and(|r| !ical::rule_supported(r)))
                });
                if needs_server {
                    if let Ok(expanded) = client.query(&cal.url, from_unix, to_unix, true).await {
                        replace = expanded.into_iter().map(|r| (r.href, r.ics)).collect();
                    }
                }
                self.store.lock().unwrap().store_calendar_window(&account_id, &id, (from_unix, to_unix), &rc.ctag, &files)?;
            }
            let cal = self.store.lock().unwrap().calendar(&account_id, &id)?;
            let files = self.store.lock().unwrap().calendar_files(&account_id, &id, from_unix, to_unix)?;
            out.extend(records_of(&account_id, &cal, &files, from_unix, to_unix, &replace));
        }
        out.sort_by(|a, b| (a.start_unix, a.end_unix, &a.id).cmp(&(b.start_unix, b.end_unix, &b.id)));
        Ok(out)
    }

    /// Make an event (`input.href` empty) or change one. For a repeating event
    /// `scope` says which occurrences; it is ignored for an event that does not
    /// repeat. Returns the event as the server now has it. A server that has
    /// the event in another version than `input.etag` is a conflict: the error
    /// is `MailError::Protocol` whose message starts with `conflict:`.
    pub async fn calendar_save_event(
        &self,
        account_id: String,
        input: CalendarEventInput,
        scope: CalendarScope,
    ) -> Result<CalendarEventRecord, MailError> {
        if is_local(&account_id) {
            return self.local_save(input, scope);
        }
        if let Some((graph, me)) = self.graph_client(&account_id)? {
            return self.graph_save(&account_id, &graph, &me, input, scope).await;
        }
        if let Some(ews) = self.ews_client(&account_id).await? {
            return self.ews_save(&account_id, &ews, input, scope).await;
        }
        let cal = self.store.lock().unwrap().calendar(&account_id, &input.calendar_id)?;
        writable(&cal)?;
        let edit = edit_of(&input)?;
        let client = self.caldav_client(&account_id).await?;

        if input.href.trim().is_empty() {
            let uid = if input.uid.trim().is_empty() { new_uid() } else { input.uid.trim().to_string() };
            let ics = ical::new_resource(&uid, &edit);
            let url = format!("{}/{}", cal.url.trim_end_matches('/'), file_name(&uid));
            let etag = client.put(&url, &ics, Cond::Create).await?;
            let href = path_of(&url);
            self.store.lock().unwrap().put_calendar_file(&account_id, &cal.id, &href, &etag, &ics)?;
            return record_near(&account_id, &cal, &href, &etag, &ics, edit.start, edit.end);
        }

        let current = self.caldav_current(&client, &account_id, &cal.id, &input.href, &input.etag).await?;
        let events = ical::parse_events(&current.ics);
        let repeating = is_repeating(&events);
        let slot = input.recurrence_id_unix;
        let (new_ics, near) = match (scope, slot, repeating) {
            (CalendarScope::ThisOne, Some(slot), true) => {
                (ical::edit_occurrence(&current.ics, slot, &edit).map_err(MailError::protocol)?, edit.start)
            }
            (CalendarScope::ThisAndFuture, Some(slot), true) => {
                let uid = new_uid();
                let (older, fresh) = ical::split_series(&current.ics, slot, &edit, &uid).map_err(MailError::protocol)?;
                if let Some(older) = older {
                    return self.caldav_split(&client, &account_id, &cal, &current, &older, &fresh, &uid, &edit).await;
                }
                // Nothing before it: the whole series is the one being changed.
                let master = events.iter().find(|e| e.recurrence_id.is_none()).cloned().unwrap_or_default();
                let shifted = shifted_to_series(&master, slot, &edit);
                (ical::edit_series(&current.ics, &shifted).map_err(MailError::protocol)?, shifted.start)
            }
            (_, Some(slot), true) => {
                let master = events.iter().find(|e| e.recurrence_id.is_none()).cloned().unwrap_or_default();
                let shifted = shifted_to_series(&master, slot, &edit);
                (ical::edit_series(&current.ics, &shifted).map_err(MailError::protocol)?, shifted.start)
            }
            _ => (ical::edit_series(&current.ics, &edit).map_err(MailError::protocol)?, edit.start),
        };
        let etag = client.put(&input.href, &new_ics, Cond::Match(&current.etag)).await?;
        self.store.lock().unwrap().put_calendar_file(&account_id, &cal.id, &path_of(&input.href), &etag, &new_ics)?;
        record_near(&account_id, &cal, &path_of(&input.href), &etag, &new_ics, near, near + (edit.end - edit.start).max(1))
    }

    /// A file on an event, from the copy of the event kept on this device.
    pub fn calendar_attachment(&self, account_id: String, calendar_id: String, href: String, name: String) -> Result<EventAttachmentFile, MailError> {
        let account = if is_local(&account_id) { LOCAL_ACCOUNT.to_string() } else { account_id };
        let file = self.store.lock().unwrap().calendar_file(&account, &calendar_id, &href)?
            .ok_or_else(|| MailError::protocol("the event is not on this device"))?;
        match ical::attachment_body(&file.ics, &name) {
            Some(ical::AttachmentBody::Inline { mime, data }) => Ok(EventAttachmentFile { name, mime, data, url: String::new() }),
            Some(ical::AttachmentBody::Link(url)) => Ok(EventAttachmentFile { name, mime: String::new(), data: vec![], url }),
            None => Err(MailError::protocol("the file is not on the event")),
        }
    }

    /// Remove an event, or for a repeating one the occurrences `scope` names
    /// (`recurrence_id_unix` says which). Removing what is already gone is not
    /// an error.
    pub async fn calendar_delete_event(
        &self,
        account_id: String,
        calendar_id: String,
        href: String,
        etag: String,
        recurrence_id_unix: Option<i64>,
        scope: CalendarScope,
    ) -> Result<(), MailError> {
        if is_local(&account_id) {
            return self.local_delete(&calendar_id, &href, recurrence_id_unix, scope);
        }
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            return self.graph_delete(&account_id, &graph, &calendar_id, &href, recurrence_id_unix, scope).await;
        }
        if let Some(ews) = self.ews_client(&account_id).await? {
            return self.ews_delete(&account_id, &ews, &calendar_id, &href, recurrence_id_unix, scope).await;
        }
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        writable(&cal)?;
        let client = self.caldav_client(&account_id).await?;
        let path = path_of(&href);

        let Some(slot) = recurrence_id_unix.filter(|_| scope != CalendarScope::AllEvents) else {
            client.delete(&path, &etag).await?;
            return self.store.lock().unwrap().delete_calendar_file(&account_id, &cal.id, &path);
        };
        let current = match self.caldav_current(&client, &account_id, &cal.id, &path, &etag).await {
            Ok(c) => c,
            // Already gone.
            Err(MailError::NotFound { .. }) => return Ok(()),
            Err(e) => return Err(e),
        };
        let events = ical::parse_events(&current.ics);
        if !is_repeating(&events) {
            client.delete(&path, &current.etag).await?;
            return self.store.lock().unwrap().delete_calendar_file(&account_id, &cal.id, &path);
        }
        let new_ics = match scope {
            CalendarScope::ThisOne => Some(ical::exclude_occurrence(&current.ics, slot).map_err(MailError::protocol)?),
            _ => ical::truncate_series(&current.ics, slot).map_err(MailError::protocol)?,
        };
        match new_ics {
            Some(ics) => {
                let new_etag = client.put(&path, &ics, Cond::Match(&current.etag)).await?;
                self.store.lock().unwrap().put_calendar_file(&account_id, &cal.id, &path, &new_etag, &ics)?;
            }
            // Nothing of the series is left.
            None => {
                client.delete(&path, &current.etag).await?;
                self.store.lock().unwrap().delete_calendar_file(&account_id, &cal.id, &path)?;
            }
        }
        Ok(())
    }
}

// MARK: - Exchange: writing events

/// Saving and deleting on an Exchange server (EWS). Events are the server's occurrences, each with
/// an item id of its own as `href`; a repeating event is told apart by `X-GM-REPEAT`, and "all
/// events" or "this and the following" go through the series' master.
impl MailEngine {
    async fn ews_save(
        &self,
        account_id: &str,
        ews: &crate::ews::Client,
        input: CalendarEventInput,
        scope: CalendarScope,
    ) -> Result<CalendarEventRecord, MailError> {
        use crate::ews::{self, EventFields, Recurrence, RecurrenceEnd};
        let cal = self.store.lock().unwrap().calendar(account_id, &input.calendar_id)?;
        writable(&cal)?;
        if !input.attachments_add.is_empty() {
            return Err(MailError::Protocol { message: "an Exchange calendar does not take files from this app".into() });
        }
        if input.alarm2_minutes.is_some_and(|n| n >= 0) || input.is_private.is_some() {
            return Err(MailError::Protocol { message: "an Exchange calendar takes one alert and no private mark from this app".into() });
        }
        let tz = match input.time_zone.trim() {
            "" => None,
            name => Some(ical::zone_by_name(name).ok_or_else(|| MailError::Protocol { message: format!("not a time zone: {name}") })?),
        };
        let fields = EventFields {
            title: input.title.clone(),
            location: input.location.clone(),
            // The list does not carry notes, so an empty field is "not looked at", not "emptied".
            notes: input.notes.clone(),
            start: input.start_unix,
            end: input.end_unix,
            all_day: input.all_day,
            tz,
            alarm_minutes: input.alarm_minutes,
        };
        let wanted_rule = match &input.rrule {
            Some(r) if !r.trim().is_empty() => Some(ews::recurrence_of_rule(r, &fields)?),
            _ => None,
        };
        let uid = if input.uid.trim().is_empty() { new_uid() } else { input.uid.trim().to_string() };
        let alarm = input.alarm_minutes.map(i64::from);
        let finish = |id: &str, f: &EventFields, repeats: bool| -> Result<CalendarEventRecord, MailError> {
            let ics = ews::occurrence_ics(id, &uid, &f.title, &f.location, &f.notes, f.start, f.end, f.all_day, repeats, alarm);
            self.store.lock().unwrap().put_calendar_file(account_id, &cal.id, id, "", &ics)?;
            record_near(account_id, &cal, id, "", &ics, f.start, f.end)
        };

        if input.href.trim().is_empty() {
            let id = ews.create_event(&cal.url, &fields, wanted_rule.as_ref()).await?;
            return finish(&id, &fields, wanted_rule.is_some());
        }
        if matches!(&input.rrule, Some(r) if r.trim().is_empty()) && input.recurrence_id_unix.is_some() {
            return Err(MailError::Protocol { message: "Exchange: to stop a series repeating, delete it and make a new event".into() });
        }

        let slot = input.recurrence_id_unix;
        match (scope, slot) {
            (CalendarScope::AllEvents, Some(slot)) | (CalendarScope::ThisAndFuture, Some(slot)) => {
                let Some(master) = ews.series_master(&input.href).await? else {
                    ews.update_event(&input.href, &fields, true, None).await?;
                    return finish(&input.href, &fields, false);
                };
                let new_first = |f: &EventFields| -> EventFields {
                    // The series keeps its first day and moves by what this occurrence moved.
                    let mut g = f.clone();
                    g.start = master.start + (f.start - slot);
                    g.end = g.start + (f.end - f.start);
                    g
                };
                let future_only = scope == CalendarScope::ThisAndFuture
                    && master.recurrence.as_ref().is_some_and(|r| {
                        chrono::NaiveDate::parse_from_str(&r.start_date, "%Y-%m-%d").is_ok_and(|first| ews::local_date(&fields, slot) > first)
                    });
                if !future_only {
                    let g = new_first(&fields);
                    let rec = match &input.rrule {
                        Some(r) if !r.trim().is_empty() => Some(ews::recurrence_of_rule(r, &g)?),
                        _ => None,
                    };
                    ews.update_event(&master.id, &g, true, rec.as_ref()).await?;
                    return finish(&input.href, &fields, true);
                }
                // This and the ones after it: the old series stops the day before, a new one starts here.
                let old = master.recurrence.clone().ok_or_else(|| MailError::Protocol { message: "Exchange sent no repeat for this series".into() })?;
                let day_before = ews::local_date(&fields, slot).pred_opt().unwrap_or_else(|| ews::local_date(&fields, slot));
                let cut = Recurrence { pattern_xml: old.pattern_xml.clone(), start_date: old.start_date.clone(), end: RecurrenceEnd::Until(day_before.format("%Y-%m-%d").to_string()) };
                let fresh = match wanted_rule {
                    Some(r) => r,
                    None => {
                        if let RecurrenceEnd::Count(_) = old.end {
                            return Err(MailError::Protocol { message: "Exchange: a series with a fixed number of repeats can only be changed as a whole".into() });
                        }
                        Recurrence {
                            pattern_xml: old.pattern_xml,
                            start_date: ews::local_date(&fields, fields.start).format("%Y-%m-%d").to_string(),
                            end: old.end,
                        }
                    }
                };
                let id = ews.create_event(&cal.url, &fields, Some(&fresh)).await?;
                ews.set_recurrence(&master.id, &cut).await?;
                finish(&id, &fields, true)
            }
            _ => {
                ews.update_event(&input.href, &fields, true, None).await?;
                finish(&input.href, &fields, slot.is_some())
            }
        }
    }

    /// Exchange tells the organiser itself.
    #[allow(clippy::too_many_arguments)]
    async fn ews_respond(&self, account_id: &str, ews: &crate::ews::Client, calendar_id: &str, href: &str, my_emails: &[String], status: &str, comment: &str) -> Result<InvitationAnswer, MailError> {
        let cal = self.store.lock().unwrap().calendar(account_id, calendar_id)?;
        let kept = self.store.lock().unwrap().calendar_file(account_id, calendar_id, href)?.ok_or_else(|| MailError::NotFound { what: "event".into() })?;
        // An invitation to a series is answered for the series, not for the one day that was open.
        let master = if kept.ics.contains("X-GM-REPEAT") { ews.series_master(href).await? } else { None };
        ews.answer_event(master.as_ref().map(|m| m.id.as_str()).unwrap_or(href), status, comment).await?;
        let (answered, me) = ical::set_partstat(&kept.ics, my_emails, status).unwrap_or_else(|| (kept.ics.clone(), String::new()));
        let events = ical::parse_events(&answered);
        let start = events.iter().find_map(|e| e.start.map(|d| d.unix())).unwrap_or(0);
        let organizer_email = events.iter().map(|e| e.organizer_email.clone()).find(|o| !o.is_empty()).unwrap_or_default();
        let record = record_near(account_id, &cal, href, "", &answered, start, start + 1)?;
        let store = self.store.lock().unwrap();
        if status == "DECLINED" {
            // Exchange takes a declined meeting out of the calendar.
            store.delete_calendar_file(account_id, calendar_id, href)?;
        } else {
            store.put_calendar_file(account_id, calendar_id, href, "", &answered)?;
        }
        Ok(InvitationAnswer { record, reply_ics: String::new(), organizer_email, my_email: me })
    }

    async fn ews_delete(
        &self,
        account_id: &str,
        ews: &crate::ews::Client,
        calendar_id: &str,
        href: &str,
        recurrence_id_unix: Option<i64>,
        scope: CalendarScope,
    ) -> Result<(), MailError> {
        use crate::ews::{self, EventFields, Recurrence, RecurrenceEnd};
        let cal = self.store.lock().unwrap().calendar(account_id, calendar_id)?;
        writable(&cal)?;
        match (scope, recurrence_id_unix) {
            (CalendarScope::AllEvents, Some(_)) => match ews.series_master(href).await? {
                Some(m) => ews.delete_event(&m.id).await?,
                None => ews.delete_event(href).await?,
            },
            (CalendarScope::ThisAndFuture, Some(slot)) => match ews.series_master(href).await? {
                Some(m) => {
                    let probe = EventFields { title: String::new(), location: String::new(), notes: String::new(), start: slot, end: slot, all_day: false, tz: None, alarm_minutes: None };
                    let day = ews::local_date(&probe, slot);
                    let first = m.recurrence.as_ref().and_then(|r| chrono::NaiveDate::parse_from_str(&r.start_date, "%Y-%m-%d").ok());
                    match (&m.recurrence, first) {
                        (Some(r), Some(first)) if day > first => {
                            let cut = Recurrence {
                                pattern_xml: r.pattern_xml.clone(),
                                start_date: r.start_date.clone(),
                                end: RecurrenceEnd::Until(day.pred_opt().unwrap_or(day).format("%Y-%m-%d").to_string()),
                            };
                            ews.set_recurrence(&m.id, &cut).await?;
                        }
                        // Nothing of it is left before this one.
                        _ => ews.delete_event(&m.id).await?,
                    }
                }
                None => ews.delete_event(href).await?,
            },
            _ => ews.delete_event(href).await?,
        }
        self.store.lock().unwrap().delete_calendar_file(account_id, &cal.id, href)
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// Put an invitation that came by mail (the `.ics` of the letter) in a
    /// calendar, as it is: with its organiser and the people asked. A newer
    /// letter about the same event (same `UID`) replaces the older one; an older
    /// one does not overwrite what a newer one said. A cancellation marks the
    /// event cancelled. Returns the event as kept.
    pub async fn calendar_import_invitation(
        &self,
        account_id: String,
        calendar_id: String,
        ics: String,
    ) -> Result<CalendarEventRecord, MailError> {
        let incoming = ical::parse_events(&ics);
        let Some(first) = incoming.iter().find(|e| e.start.is_some()) else {
            return Err(MailError::Protocol { message: "the invitation holds no event".into() });
        };
        let uid = first.uid.trim().to_string();
        if uid.is_empty() {
            return Err(MailError::Protocol { message: "the invitation has no UID".into() });
        }
        let sequence = incoming.iter().map(|e| e.sequence).max().unwrap_or(0);
        let start = first.start.map(|d| d.unix()).unwrap_or(0);
        let stored = ical::stored_invitation(&ics, true);
        if is_local(&account_id) {
            self.store.lock().unwrap().ensure_local_calendar(LOCAL_ACCOUNT, LOCAL_CALENDAR, "Календарь", "#3478F6")?;
        }
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        let existing = self
            .store
            .lock()
            .unwrap()
            .calendar_all_files(&account_id, &calendar_id)?
            .into_iter()
            .find(|f| ical::parse_events(&f.ics).iter().any(|e| e.uid.trim() == uid));
        if let Some(old) = &existing {
            let old_sequence = ical::parse_events(&old.ics).iter().map(|e| e.sequence).max().unwrap_or(0);
            let cancel = ical::parse_events(&stored).iter().any(|e| e.status == "CANCELLED");
            // The same letter read again (or an older one) leaves the kept event and its answer alone.
            if old_sequence >= sequence && !cancel {
                return record_near(&account_id, &cal, &old.href, &old.etag, &old.ics, start, start + 1);
            }
        }
        if is_local(&account_id) {
            let href = existing.map(|f| f.href).unwrap_or_else(|| format!("local/{}", file_name(&uid)));
            self.store.lock().unwrap().put_calendar_file(LOCAL_ACCOUNT, &cal.id, &href, "", &stored)?;
            return record_near(LOCAL_ACCOUNT, &cal, &href, "", &stored, start, start + 1);
        }
        self.not_exchange(&account_id)?;
        writable(&cal)?;
        let client = self.caldav_client(&account_id).await?;
        let (url, cond_etag) = match &existing {
            Some(f) => (f.href.clone(), Some(f.etag.clone())),
            None => (format!("{}/{}", cal.url.trim_end_matches('/'), file_name(&uid)), None),
        };
        let etag = match &cond_etag {
            Some(e) => client.put(&url, &stored, Cond::Match(e)).await?,
            None => client.put(&url, &stored, Cond::Create).await?,
        };
        let href = path_of(&url);
        self.store.lock().unwrap().put_calendar_file(&account_id, &cal.id, &href, &etag, &stored)?;
        record_near(&account_id, &cal, &href, &etag, &stored, start, start + 1)
    }

    /// Answer an invitation kept in a calendar: whichever of `my_emails` is on
    /// its list gets `status` (`ACCEPTED`, `TENTATIVE`, `DECLINED`). The kept
    /// event changes at once; the reply for the organiser comes back to be
    /// mailed when the invitation came by mail or lives on this device (a
    /// calendar server tells the organiser itself). `comment` goes with the reply
    /// and stays in the event; empty for none.
    pub async fn calendar_respond(
        &self,
        account_id: String,
        calendar_id: String,
        href: String,
        my_emails: Vec<String>,
        status: String,
        comment: String,
    ) -> Result<InvitationAnswer, MailError> {
        let status = status.trim().to_ascii_uppercase();
        if !["ACCEPTED", "TENTATIVE", "DECLINED"].contains(&status.as_str()) {
            return Err(MailError::Protocol { message: format!("not an answer: {status}") });
        }
        if let Some((graph, me)) = self.graph_client(&account_id)? {
            return self.graph_respond(&account_id, &graph, &me, &calendar_id, &href, &status, &comment).await;
        }
        if let Some(ews) = self.ews_client(&account_id).await? {
            return self.ews_respond(&account_id, &ews, &calendar_id, &href, &my_emails, &status, &comment).await;
        }
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        let local = is_local(&account_id);
        let (current_ics, current_etag) = if local {
            let f = self
                .store
                .lock()
                .unwrap()
                .calendar_file(LOCAL_ACCOUNT, &calendar_id, &href)?
                .ok_or_else(|| MailError::NotFound { what: "event".into() })?;
            (f.ics, f.etag)
        } else {
            let client = self.caldav_client(&account_id).await?;
            let f = self.caldav_current(&client, &account_id, &calendar_id, &href, "").await?;
            (f.ics, f.etag)
        };
        let (answered, me) = ical::set_partstat(&current_ics, &my_emails, &status)
            .ok_or_else(|| MailError::Protocol { message: "none of your addresses is on this invitation".into() })?;
        let answered = ical::set_my_comment(&answered, &comment);
        let events = ical::parse_events(&answered);
        let by_mail = local || events.iter().any(|e| e.reply_by_mail);
        let organizer = events.iter().map(|e| e.organizer_email.clone()).find(|o| !o.is_empty()).unwrap_or_default();
        let mut reply_ics = if by_mail && !organizer.is_empty() && !organizer.eq_ignore_ascii_case(&me) {
            ical::itip_reply(&answered, &me, &status, &comment).unwrap_or_default()
        } else {
            String::new()
        };
        let start = events.iter().find_map(|e| e.start.map(|d| d.unix())).unwrap_or(0);
        let (path, etag) = if local {
            self.store.lock().unwrap().put_calendar_file(LOCAL_ACCOUNT, &calendar_id, &href, "", &answered)?;
            (href.clone(), String::new())
        } else {
            self.not_exchange(&account_id)?;
        writable(&cal)?;
            let client = self.caldav_client(&account_id).await?;
            let etag = client.put(&href, &answered, Cond::Match(&current_etag)).await?;
            let path = path_of(&href);
            self.store.lock().unwrap().put_calendar_file(&account_id, &calendar_id, &path, &etag, &answered)?;
            // A server that answers for its people has just written to the organiser: a letter of our own
            // would be the second one. Only if it says that it could not is ours sent.
            if !reply_ics.is_empty() && client.schedules_itself(&href).await {
                let refused = client.get(&href).await.is_ok_and(|f| ical::organizer_not_reached(&f.ics));
                if !refused {
                    reply_ics.clear();
                }
            }
            (path, etag)
        };
        let record = record_near(&account_id, &cal, &path, &etag, &answered, start, start + 1)?;
        Ok(InvitationAnswer { record, reply_ics, organizer_email: organizer, my_email: me })
    }

    /// Another time for an invitation, to be mailed to its organiser (`reply_ics`, an iTIP
    /// `COUNTER`). The kept event stays as it is until the organiser sends a new one.
    pub fn calendar_propose_time(
        &self,
        account_id: String,
        calendar_id: String,
        href: String,
        my_emails: Vec<String>,
        start_unix: i64,
        end_unix: i64,
        comment: String,
    ) -> Result<InvitationAnswer, MailError> {
        let store = self.store.lock().unwrap();
        let cal = store.calendar(&account_id, &calendar_id)?;
        let f = store
            .calendar_file(&account_id, &calendar_id, &href)?
            .ok_or_else(|| MailError::NotFound { what: "event".into() })?;
        drop(store);
        let events = ical::parse_events(&f.ics);
        let me = events
            .iter()
            .flat_map(|e| e.attendees.iter())
            .map(|a| a.email.clone())
            .find(|a| my_emails.iter().any(|m| m.trim().eq_ignore_ascii_case(a.trim())))
            .ok_or_else(|| MailError::Protocol { message: "none of your addresses is on this invitation".into() })?;
        let organizer = events.iter().map(|e| e.organizer_email.clone()).find(|o| !o.is_empty()).unwrap_or_default();
        let reply_ics = ical::itip_counter(&f.ics, &me, start_unix, end_unix.max(start_unix), &comment)
            .ok_or_else(|| MailError::Protocol { message: "the invitation holds no event".into() })?;
        let start = events.iter().find_map(|e| e.start.map(|d| d.unix())).unwrap_or(0);
        let record = record_near(&account_id, &cal, &href, &f.etag, &f.ics, start, start + 1)?;
        Ok(InvitationAnswer { record, reply_ics, organizer_email: organizer, my_email: me })
    }
}

impl MailEngine {
    /// Fetch a subscription again when it is older than a few hours (or `force`).
    async fn refresh_feed(&self, id: &str, force: bool) -> Result<(), MailError> {
        let cal = self.store.lock().unwrap().calendar(SUBS_ACCOUNT, id)?;
        let age = now_unix() - cal.ctag.parse::<i64>().unwrap_or(0);
        if !force && age < SUBS_REFRESH_SECS {
            return Ok(());
        }
        let ics = fetch_feed(&cal.url).await?;
        let store = self.store.lock().unwrap();
        store.put_calendar_file(SUBS_ACCOUNT, id, "feed", "", &ics)?;
        store.set_calendar_fetched(SUBS_ACCOUNT, id, now_unix())
    }

    /// Write an event of the calendar kept on the device: the same file edits as
    /// for a server, only the file is kept here and nothing is sent anywhere.
    fn local_save(&self, input: CalendarEventInput, scope: CalendarScope) -> Result<CalendarEventRecord, MailError> {
        self.store.lock().unwrap().ensure_local_calendar(LOCAL_ACCOUNT, LOCAL_CALENDAR, "Календарь", "#3478F6")?;
        let store = self.store.lock().unwrap();
        let cal = store.calendar(LOCAL_ACCOUNT, &input.calendar_id)?;
        let edit = edit_of(&input)?;
        let put = |href: &str, ics: &str| store.put_calendar_file(LOCAL_ACCOUNT, &cal.id, href, "", ics);

        if input.href.trim().is_empty() {
            let uid = if input.uid.trim().is_empty() { new_uid() } else { input.uid.trim().to_string() };
            let ics = ical::new_resource(&uid, &edit);
            let href = format!("local/{}", file_name(&uid));
            put(&href, &ics)?;
            return record_near(LOCAL_ACCOUNT, &cal, &href, "", &ics, edit.start, edit.end);
        }

        let href = input.href.clone();
        let current = store
            .calendar_file(LOCAL_ACCOUNT, &cal.id, &href)?
            .ok_or_else(|| MailError::NotFound { what: "event".into() })?;
        let events = ical::parse_events(&current.ics);
        let repeating = is_repeating(&events);
        let master = || events.iter().find(|e| e.recurrence_id.is_none()).cloned().unwrap_or_default();
        let (new_ics, near) = match (scope, input.recurrence_id_unix, repeating) {
            (CalendarScope::ThisOne, Some(slot), true) => {
                (ical::edit_occurrence(&current.ics, slot, &edit).map_err(MailError::protocol)?, edit.start)
            }
            (CalendarScope::ThisAndFuture, Some(slot), true) => {
                let uid = new_uid();
                let (older, fresh) = ical::split_series(&current.ics, slot, &edit, &uid).map_err(MailError::protocol)?;
                if let Some(older) = older {
                    let new_href = format!("local/{}", file_name(&uid));
                    put(&href, &older)?;
                    put(&new_href, &fresh)?;
                    return record_near(LOCAL_ACCOUNT, &cal, &new_href, "", &fresh, edit.start, edit.end);
                }
                let shifted = shifted_to_series(&master(), slot, &edit);
                (ical::edit_series(&current.ics, &shifted).map_err(MailError::protocol)?, shifted.start)
            }
            (_, Some(slot), true) => {
                let shifted = shifted_to_series(&master(), slot, &edit);
                (ical::edit_series(&current.ics, &shifted).map_err(MailError::protocol)?, shifted.start)
            }
            _ => (ical::edit_series(&current.ics, &edit).map_err(MailError::protocol)?, edit.start),
        };
        put(&href, &new_ics)?;
        record_near(LOCAL_ACCOUNT, &cal, &href, "", &new_ics, near, near + (edit.end - edit.start).max(1))
    }

    fn local_delete(&self, calendar_id: &str, href: &str, recurrence_id_unix: Option<i64>, scope: CalendarScope) -> Result<(), MailError> {
        let store = self.store.lock().unwrap();
        let Some(current) = store.calendar_file(LOCAL_ACCOUNT, calendar_id, href)? else { return Ok(()) };
        let Some(slot) = recurrence_id_unix.filter(|_| scope != CalendarScope::AllEvents) else {
            return store.delete_calendar_file(LOCAL_ACCOUNT, calendar_id, href);
        };
        if !is_repeating(&ical::parse_events(&current.ics)) {
            return store.delete_calendar_file(LOCAL_ACCOUNT, calendar_id, href);
        }
        let new_ics = match scope {
            CalendarScope::ThisOne => Some(ical::exclude_occurrence(&current.ics, slot).map_err(MailError::protocol)?),
            _ => ical::truncate_series(&current.ics, slot).map_err(MailError::protocol)?,
        };
        match new_ics {
            Some(ics) => store.put_calendar_file(LOCAL_ACCOUNT, calendar_id, href, "", &ics),
            None => store.delete_calendar_file(LOCAL_ACCOUNT, calendar_id, href),
        }
    }

    /// Invitations are filed and answered over CalDAV; an Exchange calendar is not one.
    fn not_exchange(&self, account_id: &str) -> Result<(), MailError> {
        if self.graph_client(account_id)?.is_some() {
            return Err(MailError::Protocol { message: "a Microsoft calendar takes invitations from Microsoft itself, not from the app".into() });
        }
        if self.store.lock().unwrap().calendar_home(account_id)?.is_some_and(|h| h.starts_with(EWS_HOME)) {
            return Err(MailError::Protocol { message: "this Exchange calendar takes invitations from Exchange itself, not from the app".into() });
        }
        Ok(())
    }

    /// The Exchange client for an account whose calendar was found through EWS
    /// (its remembered home starts with `ews:`); none for any other account.
    pub(crate) async fn ews_client(&self, account_id: &str) -> Result<Option<crate::ews::Client>, MailError> {
        let Some(home) = self.store.lock().unwrap().calendar_home(account_id)? else { return Ok(None) };
        let Some(rest) = home.strip_prefix(EWS_HOME) else { return Ok(None) };
        let (url, login) = match rest.split_once(EWS_LOGIN_SEP) {
            Some((u, l)) => (u, Some(l)),
            None => (rest, None),
        };
        let (mut config, password) = self.calendar_credentials(account_id)?;
        if let Some(l) = login {
            config.login = l.to_string();
        }
        Ok(Some(crate::ews::Client::connect_at(&config, &password, url).await?))
    }

    /// The client for an account's calendar server: the one in use, or one for
    /// the home found last time, or — the first time — one that looks for it.
    async fn caldav_client(&self, account_id: &str) -> Result<Arc<caldav::Client>, MailError> {
        if let Some(c) = self.caldav_clients.lock().unwrap().get(account_id) {
            return Ok(c.clone());
        }
        let (config, password) = self.calendar_credentials(account_id)?;
        let home = self.store.lock().unwrap().calendar_home(account_id)?;
        let client = match home {
            Some(home) => caldav::Client::with_home(&config, &password, &home)?,
            None => self.caldav_find(account_id, &config, &password).await?,
        };
        let client = Arc::new(client);
        self.caldav_clients.lock().unwrap().insert(account_id.to_string(), client.clone());
        Ok(client)
    }

    async fn caldav_find(&self, account_id: &str, config: &AccountConfig, password: &str) -> Result<caldav::Client, MailError> {
        let server = Some(config.calendar_server.as_str()).filter(|s| !s.trim().is_empty());
        let client = caldav::Client::discover(config, password, server).await?;
        self.store.lock().unwrap().set_calendar_home(account_id, &client.home())?;
        Ok(client)
    }

    /// The server's calendars. A home remembered from before that no longer
    /// answers is looked for again once.
    /// An Exchange mailbox's calendars to store. When the request for the other calendars
    /// did not answer (Exchange throttles; it happens), the ones already known stay: taking
    /// the short list as the truth dropped them and every event in them until the next good
    /// answer, so a month showed its events one time and not the next.
    pub(crate) async fn ews_list(&self, account_id: &str, ews: &crate::ews::Client) -> Result<Vec<caldav::RemoteCalendar>, MailError> {
        let (list, complete) = ews_calendars(ews).await?;
        if complete {
            return Ok(list);
        }
        let known = self.store.lock().unwrap().calendars(account_id)?;
        Ok(keep_known(list, &known))
    }

    async fn caldav_list(&self, account_id: &str) -> Result<Vec<caldav::RemoteCalendar>, MailError> {
        if let Some((graph, _)) = self.graph_client(account_id)? {
            return self.graph_list(account_id, &graph).await;
        }
        if let Some(ews) = self.ews_client(account_id).await? {
            return self.ews_list(account_id, &ews).await;
        }
        let client = match self.caldav_client(account_id).await {
            Ok(c) => c,
            // First time, and the server turns out to be Exchange: read it through EWS and remember that.
            Err(e) if is_exchange_error(&e) => {
                let (config, password) = self.calendar_credentials(account_id)?;
                let (ews, url, login) = ews_find(&config, &password).await?;
                self.store.lock().unwrap().set_calendar_home(account_id, &ews_home(&url, &login))?;
                return self.ews_list(account_id, &ews).await;
            }
            Err(e) => return Err(e),
        };
        match client.calendars().await {
            Err(MailError::NotFound { .. }) | Err(MailError::Protocol { .. }) => {
                self.caldav_clients.lock().unwrap().remove(account_id);
                self.store.lock().unwrap().forget_calendar_home(account_id)?;
                self.caldav_client(account_id).await?.calendars().await
            }
            other => other,
        }
    }

    /// The event file as the server has it now, checked against the version
    /// the caller was looking at. A file that is gone is forgotten here too.
    async fn caldav_current(
        &self,
        client: &caldav::Client,
        account_id: &str,
        calendar_id: &str,
        href: &str,
        known_etag: &str,
    ) -> Result<caldav::Resource, MailError> {
        let current = match client.get(href).await {
            Ok(c) => c,
            Err(e @ MailError::NotFound { .. }) => {
                self.store.lock().unwrap().delete_calendar_file(account_id, calendar_id, &path_of(href))?;
                return Err(e);
            }
            Err(e) => return Err(e),
        };
        if !known_etag.trim().is_empty() && !current.etag.is_empty() && !same_etag(known_etag, &current.etag) {
            return Err(conflict());
        }
        Ok(current)
    }

    /// "This and the following": the old series is cut short and the new one
    /// written beside it; if the second write fails the first is put back.
    #[allow(clippy::too_many_arguments)]
    async fn caldav_split(
        &self,
        client: &caldav::Client,
        account_id: &str,
        cal: &StoredCalendar,
        current: &caldav::Resource,
        older: &str,
        fresh: &str,
        new_uid: &str,
        edit: &Edit,
    ) -> Result<CalendarEventRecord, MailError> {
        let old_href = current.href.clone();
        let cut_etag = client.put(&old_href, older, Cond::Match(&current.etag)).await?;
        let url = format!("{}/{}", cal.url.trim_end_matches('/'), file_name(new_uid));
        match client.put(&url, fresh, Cond::Create).await {
            Ok(etag) => {
                let new_href = path_of(&url);
                let store = self.store.lock().unwrap();
                store.put_calendar_file(account_id, &cal.id, &old_href, &cut_etag, older)?;
                store.put_calendar_file(account_id, &cal.id, &new_href, &etag, fresh)?;
                drop(store);
                record_near(account_id, cal, &new_href, &etag, fresh, edit.start, edit.end)
            }
            Err(e) => {
                // Put the old series back as it was; the error is the one the person needs.
                let _ = client.put(&old_href, &current.ics, Cond::Match(&cut_etag)).await;
                Err(e)
            }
        }
    }
}

#[cfg(test)]
mod account_tests {
    use super::*;

    #[test]
    fn the_calendar_signs_in_with_its_own_login_when_it_has_one() {
        let mut c = AccountConfig { login: "me@mail.org".into(), email: "me@mail.org".into(), ..Default::default() };
        assert_eq!(calendar_account(&c).login, "me@mail.org");
        c.calendar_login = "  cal-user ".into();
        assert_eq!(calendar_account(&c).login, "cal-user");
        // The mail side is left as it was.
        assert_eq!(c.login, "me@mail.org");
    }

    #[test]
    fn a_calendar_address_of_its_own_is_the_only_place_looked_at() {
        let c = AccountConfig { email: "me@mail.org".into(), imap_host: "imap.mail.org".into(), ..Default::default() };
        let own = caldav::candidates(&c, Some("https://cal.other.net/dav"));
        assert_eq!(own.len(), 1);
        assert_eq!(own[0].host_str(), Some("cal.other.net"));
    }
}

#[cfg(test)]
mod local_tests {
    use super::*;

    fn input(title: &str, start: i64) -> CalendarEventInput {
        CalendarEventInput {
            calendar_id: "main".into(),
            href: String::new(),
            etag: String::new(),
            uid: String::new(),
            title: title.into(),
            location: String::new(),
            notes: String::new(),
            url: String::new(),
            start_unix: start,
            end_unix: start + 3600,
            all_day: false,
            time_zone: "Europe/Berlin".into(),
            rrule: None,
            recurrence_id_unix: None,
            alarm_minutes: None,
            travel_minutes: None,
            attachments_add: vec![],
            attachments_remove: vec![], shows_free: None, alarm2_minutes: None, is_private: None,
        }
    }

    #[tokio::test]
    async fn an_event_whose_zone_is_only_an_offset_is_saved() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let input = CalendarEventInput { calendar_id: "main".into(), start_unix: 1_798_000_000, end_unix: 1_798_003_600, time_zone: "GMT+0200".into(), rrule: Some("FREQ=WEEKLY;COUNT=3".into()), ..input("Train", 0) };
        let saved = engine.calendar_save_event(LOCAL_ACCOUNT.into(), input, CalendarScope::AllEvents).await.unwrap();
        assert_eq!((saved.start_unix, saved.end_unix), (1_798_000_000, 1_798_003_600));
        let all = engine.calendar_cached_events(LOCAL_ACCOUNT.into(), vec!["main".into()], 0, 4_000_000_000).unwrap();
        assert_eq!(all.iter().map(|e| e.start_unix).collect::<Vec<_>>(), [0, 1, 2].map(|w| 1_798_000_000 + w * 7 * 86_400));
    }

    #[tokio::test]
    async fn the_calendar_of_the_app_works_with_no_account_and_no_server() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let list = engine.calendar_cached_calendars(LOCAL_ACCOUNT.into()).unwrap();
        assert_eq!(list.len(), 1);
        let t = 1_800_000_000;
        let saved = engine.calendar_save_event(LOCAL_ACCOUNT.into(), input("Dentist", t), CalendarScope::AllEvents).await.unwrap();
        let found = engine.calendar_sync_events(LOCAL_ACCOUNT.into(), vec!["main".into()], t - 100, t + 86400).await.unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].title, "Dentist");

        // A change keeps one event, moved.
        let mut edit = input("Dentist 2", t + 7200);
        edit.href = saved.href.clone();
        edit.uid = saved.uid.clone();
        engine.calendar_save_event(LOCAL_ACCOUNT.into(), edit, CalendarScope::AllEvents).await.unwrap();
        let found = engine.calendar_cached_events(LOCAL_ACCOUNT.into(), vec!["main".into()], t - 100, t + 86400).unwrap();
        assert_eq!((found.len(), found[0].title.as_str(), found[0].start_unix), (1, "Dentist 2", t + 7200));

        engine
            .calendar_delete_event(LOCAL_ACCOUNT.into(), "main".into(), saved.href, String::new(), None, CalendarScope::AllEvents)
            .await
            .unwrap();
        assert!(engine.calendar_cached_events(LOCAL_ACCOUNT.into(), vec!["main".into()], t - 100, t + 86400).unwrap().is_empty());
    }

    /// An Exchange booking invitation (a Bookings appointment): `RSVP=FALSE`, a Windows time zone name,
    /// a long `X-MICROSOFT-LOCATIONS` line. It must be kept in the calendar like any other.
    #[tokio::test]
    async fn an_exchange_booking_invitation_is_kept() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let ics = include_str!("testdata/exchange_booking_request.ics");
        let kept = engine.calendar_import_invitation(LOCAL_ACCOUNT.into(), "main".into(), ics.into()).await.unwrap();
        assert!(kept.title.starts_with("Büro Musterstadt"), "{}", kept.title);
        let found = engine.calendar_cached_events(LOCAL_ACCOUNT.into(), vec!["main".into()], 0, 4_000_000_000).unwrap();
        assert_eq!(found.len(), 1);
    }

    #[tokio::test]
    async fn an_invitation_by_mail_is_kept_answered_and_replied_to() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let invite = |seq: i32, title: &str, method: &str| {
            format!("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nMETHOD:{method}\r\nBEGIN:VEVENT\r\nUID:inv-9\r\nSEQUENCE:{seq}\r\nSUMMARY:{title}\r\nDTSTART:20270105T100000Z\r\nDTEND:20270105T110000Z\r\nORGANIZER;CN=Ann:mailto:ann@x.org\r\nATTENDEE;CN=Me;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:me@y.org\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")
        };
        let kept = engine.calendar_import_invitation(LOCAL_ACCOUNT.into(), "main".into(), invite(1, "Sync", "REQUEST")).await.unwrap();
        assert_eq!(kept.title, "Sync");
        assert!(kept.reply_by_mail);
        assert_eq!(kept.attendees[0].status, "NEEDS-ACTION");
        assert_eq!(kept.organizer_email, "ann@x.org");

        let answer = engine
            .calendar_respond(LOCAL_ACCOUNT.into(), "main".into(), kept.href.clone(), vec!["ME@y.org".into()], "accepted".into(), "See you".into())
            .await
            .unwrap();
        assert_eq!(answer.record.attendees[0].status, "ACCEPTED");
        assert_eq!(answer.organizer_email, "ann@x.org");
        assert!(answer.reply_ics.contains("METHOD:REPLY") && answer.reply_ics.contains("PARTSTAT=ACCEPTED"));

        assert!(answer.reply_ics.contains("COMMENT:See you"));
        assert_eq!(answer.record.my_comment, "See you");
        let other = engine
            .calendar_propose_time(LOCAL_ACCOUNT.into(), "main".into(), kept.href.clone(), vec!["me@y.org".into()], 1_799_143_200, 1_799_146_800, String::new())
            .unwrap();
        assert!(other.reply_ics.contains("METHOD:COUNTER"));
        assert_eq!((other.organizer_email.as_str(), other.record.start_unix), ("ann@x.org", kept.start_unix));

        // An older letter does not undo a newer one; a newer one replaces it in the same place.
        let old = engine.calendar_import_invitation(LOCAL_ACCOUNT.into(), "main".into(), invite(0, "Old", "REQUEST")).await.unwrap();
        assert_eq!(old.title, "Sync");
        let again = engine.calendar_import_invitation(LOCAL_ACCOUNT.into(), "main".into(), invite(1, "Sync", "REQUEST")).await.unwrap();
        assert_eq!(again.attendees[0].status, "ACCEPTED");
        let newer = engine.calendar_import_invitation(LOCAL_ACCOUNT.into(), "main".into(), invite(2, "Sync moved", "REQUEST")).await.unwrap();
        assert_eq!((newer.title.as_str(), newer.href.as_str()), ("Sync moved", kept.href.as_str()));
        let all = engine.calendar_cached_events(LOCAL_ACCOUNT.into(), vec!["main".into()], 1_798_000_000, 1_800_000_000).unwrap();
        assert_eq!(all.len(), 1);

        let cancelled = engine.calendar_import_invitation(LOCAL_ACCOUNT.into(), "main".into(), invite(2, "Sync moved", "CANCEL")).await.unwrap();
        assert_eq!(cancelled.status, "CANCELLED");
    }

    #[tokio::test]
    async fn a_repeating_local_event_can_lose_one_turn() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let t = 1_800_000_000;
        let mut weekly = input("Class", t);
        weekly.rrule = Some("FREQ=WEEKLY".into());
        let saved = engine.calendar_save_event(LOCAL_ACCOUNT.into(), weekly, CalendarScope::AllEvents).await.unwrap();
        let all = engine.calendar_cached_events(LOCAL_ACCOUNT.into(), vec!["main".into()], t - 100, t + 21 * 86400).unwrap();
        assert!(all.len() >= 3, "{}", all.len());
        engine
            .calendar_delete_event(LOCAL_ACCOUNT.into(), "main".into(), saved.href, String::new(), Some(t + 7 * 86400), CalendarScope::ThisOne)
            .await
            .unwrap();
        let left = engine.calendar_cached_events(LOCAL_ACCOUNT.into(), vec!["main".into()], t - 100, t + 21 * 86400).unwrap();
        assert_eq!(left.len(), all.len() - 1);
    }
}

#[cfg(test)]
mod feed_tests {
    use super::*;

    #[test]
    fn webcal_addresses_are_read_as_https_and_junk_is_refused() {
        assert_eq!(feed_url(" webcal://example.org/a.ics ").unwrap(), "https://example.org/a.ics");
        assert_eq!(feed_url("WEBCALS://example.org/a.ics").unwrap(), "https://example.org/a.ics");
        assert_eq!(feed_url("https://example.org/a.ics").unwrap(), "https://example.org/a.ics");
        assert!(feed_url("example.org/a.ics").is_err());
        assert!(feed_url("file:///etc/passwd").is_err());
    }

    #[test]
    fn a_feed_names_itself_and_its_events_are_read_from_the_cache() {
        let ics = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nX-WR-CALNAME:Holidays\\, Germany\r\nBEGIN:VEVENT\r\nUID:a@x\r\nDTSTART;VALUE=DATE:20270101\r\nDTEND;VALUE=DATE:20270102\r\nSUMMARY:New Year\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:b@x\r\nDTSTART;VALUE=DATE:20270106\r\nDTEND;VALUE=DATE:20270107\r\nSUMMARY:Epiphany\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
        assert_eq!(feed_name(ics).as_deref(), Some("Holidays, Germany"));
        let engine = MailEngine::new(":memory:".into()).unwrap();
        {
            let s = engine.store.lock().unwrap();
            s.put_subscription(SUBS_ACCOUNT, "f1", "https://example.org/a.ics", "Holidays", "#34C759").unwrap();
            s.put_calendar_file(SUBS_ACCOUNT, "f1", "feed", "", ics).unwrap();
        }
        let list = engine.calendar_cached_calendars(SUBS_ACCOUNT.into()).unwrap();
        assert_eq!((list.len(), list[0].read_only), (1, true));
        let from = 1_798_000_000; // late December 2026
        let events = engine.calendar_cached_events(SUBS_ACCOUNT.into(), vec!["f1".into()], from, from + 30 * 86400).unwrap();
        assert_eq!(events.iter().map(|e| e.title.as_str()).collect::<Vec<_>>(), ["New Year", "Epiphany"]);
        // Two events of one day, and the same day in another feed: four events, not one.
        {
            let s = engine.store.lock().unwrap();
            s.put_subscription(SUBS_ACCOUNT, "f2", "https://example.org/b.ics", "Sport", "#34C759").unwrap();
            for id in ["f1", "f2"] {
                s.put_calendar_file(SUBS_ACCOUNT, id, "feed", "", &ics.replace("20270106", "20270101").replace("20270107", "20270102")).unwrap();
            }
        }
        let events = engine.calendar_cached_events(SUBS_ACCOUNT.into(), vec!["f1".into(), "f2".into()], from, from + 30 * 86400).unwrap();
        assert_eq!(events.iter().map(|e| e.id.as_str()).collect::<std::collections::HashSet<_>>().len(), 4);
        engine.calendar_unsubscribe("f2".into()).unwrap();
        engine.calendar_unsubscribe("f1".into()).unwrap();
        assert!(engine.calendar_cached_calendars(SUBS_ACCOUNT.into()).unwrap().is_empty());
    }
}

#[cfg(test)]
mod exchange_list_tests {
    use super::*;

    fn stored(id: &str, events: bool) -> StoredCalendar {
        StoredCalendar {
            id: id.into(),
            url: id.into(),
            name: id.into(),
            color: String::new(),
            read_only: true,
            ctag: String::new(),
            position: 0,
            covered_from: 0,
            covered_to: 0,
            events,
            todos: !events,
        }
    }

    fn remote(id: &str) -> caldav::RemoteCalendar {
        caldav::RemoteCalendar {
            id: id.into(),
            url: id.into(),
            name: id.into(),
            color: String::new(),
            read_only: true,
            ctag: String::new(),
            sync_token: String::new(),
            order: 0,
            events: true,
            todos: false,
        }
    }

    /// A school mailbox: "Kalender" always answers, the four others only when
    /// Exchange is not throttling. A short answer must not drop them (and their events).
    #[test]
    fn a_short_exchange_list_keeps_the_calendars_already_known() {
        let known = [stored("Kalender", true), stored("Vorlesungen", true), stored("Klausuren", true), stored("Tasks", false)];
        let list = keep_known(vec![remote("Kalender")], &known);
        let ids: Vec<&str> = list.iter().map(|c| c.id.as_str()).collect();
        assert_eq!(ids, ["Kalender", "Vorlesungen", "Klausuren"]);
        assert!(list.iter().all(|c| c.events));
    }

    #[test]
    fn a_calendar_listed_again_is_not_doubled() {
        let known = [stored("Kalender", true), stored("Vorlesungen", true)];
        let list = keep_known(vec![remote("Kalender"), remote("Vorlesungen")], &known);
        assert_eq!(list.len(), 2);
    }
}
