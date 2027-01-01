//! Reminders: the same account, the same server and the same files as the
//! calendar, only `VTODO` instead of `VEVENT`. The device's own lists (no
//! account needed) live under the account `local`; a server's under its own.

use super::*;
use crate::ical::todo::{self, TodoEdit, Vtodo};

const LOCAL_LIST: &str = "reminders";

/// One reminder as the app draws it.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ReminderRecord {
    /// Unique among everything on screen: account, list and file.
    pub id: String,
    pub account_id: String,
    pub list_id: String,
    pub uid: String,
    pub href: String,
    pub etag: String,
    pub title: String,
    pub notes: String,
    pub url: String,
    pub has_due: bool,
    pub due_unix: i64,
    /// Only a day is due, no time of it.
    pub due_all_day: bool,
    pub completed: bool,
    pub completed_unix: i64,
    /// RFC 5545: 0 none, 1 high, 5 medium, 9 low.
    pub priority: u32,
    pub rrule: String,
    pub tags: Vec<String>,
    /// The uid of the reminder this is a sub-task of; empty for a top one.
    pub parent_uid: String,
    pub flagged: bool,
    /// Minutes before the due time the alert goes off; -1 for none.
    pub alarm_minutes: i32,
    pub time_zone: String,
    /// When it was made; 0 when the file does not say.
    pub created_unix: i64,
    /// Apple's hand-made order in the list; 0: none.
    pub sort_order: i64,
    /// An alarm on arriving at a place or leaving it.
    pub has_place: bool,
    pub place_title: String,
    pub place_latitude: f64,
    pub place_longitude: f64,
    pub place_radius: f64,
    pub place_leaving: bool,
    /// The person of a shared list it is given to; empty: nobody.
    pub assignee: String,
    pub assignee_name: String,
}

/// What the editor holds for a reminder.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ReminderInput {
    pub list_id: String,
    /// Empty for a new reminder.
    pub href: String,
    pub etag: String,
    pub uid: String,
    pub title: String,
    pub notes: String,
    pub url: String,
    pub has_due: bool,
    pub due_unix: i64,
    pub due_all_day: bool,
    pub time_zone: String,
    pub completed: bool,
    pub priority: u32,
    pub rrule: String,
    pub tags: Vec<String>,
    pub parent_uid: String,
    pub flagged: bool,
    pub alarm_minutes: i32,
    pub sort_order: i64,
    pub has_place: bool,
    pub place_title: String,
    pub place_latitude: f64,
    pub place_longitude: f64,
    pub place_radius: f64,
    pub place_leaving: bool,
    /// The person of a shared list it is given to; empty: nobody.
    pub assignee: String,
    pub assignee_name: String,
    /// When it was ticked off; 0: now. Only for a completed one.
    #[uniffi(default = 0)]
    pub completed_unix: i64,
    /// When a new reminder was made, for one that comes from somewhere else; 0: now.
    #[uniffi(default = 0)]
    pub created_unix: i64,
}

fn zone_name(t: &Vtodo) -> String {
    match t.due.map(|d| d.zone) {
        Some(Zone::Named(tz)) => tz.name().to_string(),
        _ => String::new(),
    }
}

fn record_of(account_id: &str, list: &StoredCalendar, href: &str, etag: &str, t: &Vtodo) -> ReminderRecord {
    ReminderRecord {
        id: format!("{account_id}|{}|{href}", list.id),
        account_id: account_id.to_string(),
        list_id: list.id.clone(),
        uid: t.uid.clone(),
        href: href.to_string(),
        etag: etag.to_string(),
        title: t.summary.clone(),
        notes: t.description.clone(),
        url: t.url.clone(),
        has_due: t.due.is_some(),
        due_unix: t.due.map(|d| d.unix()).unwrap_or(0),
        due_all_day: t.due.is_some_and(|d| d.all_day),
        completed: t.completed,
        completed_unix: t.completed_unix,
        priority: t.priority as u32,
        rrule: t.rrule.clone(),
        tags: t.tags.clone(),
        parent_uid: t.parent.clone(),
        flagged: t.flagged,
        alarm_minutes: t.alarm_minutes.map(|m| m as i32).unwrap_or(-1),
        time_zone: zone_name(t),
        created_unix: t.created_unix,
        sort_order: t.sort_order,
        has_place: t.place.is_some(),
        place_title: t.place.as_ref().map(|p| p.title.clone()).unwrap_or_default(),
        place_latitude: t.place.as_ref().map(|p| p.latitude).unwrap_or(0.0),
        place_longitude: t.place.as_ref().map(|p| p.longitude).unwrap_or(0.0),
        place_radius: t.place.as_ref().map(|p| p.radius).unwrap_or(0.0),
        place_leaving: t.place.as_ref().is_some_and(|p| p.leaving),
        assignee: t.assignee.clone(),
        assignee_name: t.assignee_name.clone(),
    }
}

fn records_in(account_id: &str, list: &StoredCalendar, files: &[caldav::Resource]) -> Vec<ReminderRecord> {
    let mut out = Vec::new();
    for f in files {
        if let Some(t) = todo::parse_todos(&f.ics).first() {
            out.push(record_of(account_id, list, &f.href, &f.etag, t));
        }
    }
    out
}

fn sort(list: &mut [ReminderRecord]) {
    list.sort_by(|a, b| {
        (a.completed, !a.has_due, a.due_unix, a.title.to_lowercase()).cmp(&(b.completed, !b.has_due, b.due_unix, b.title.to_lowercase()))
    });
}

fn edit_of(i: &ReminderInput) -> Result<TodoEdit, MailError> {
    let tz = match i.time_zone.trim() {
        "" => None,
        name => Some(ical::zone_by_name(name).ok_or_else(|| MailError::Protocol { message: format!("not a time zone: {name}") })?),
    };
    if !i.rrule.trim().is_empty() && ical::rule_summary(&i.rrule).0.is_empty() {
        return Err(MailError::Protocol { message: format!("not a repeat rule: {}", i.rrule) });
    }
    Ok(TodoEdit {
        title: i.title.clone(),
        notes: i.notes.clone(),
        url: i.url.clone(),
        due: i.has_due.then_some(i.due_unix),
        due_all_day: i.has_due && i.due_all_day,
        tz,
        completed: i.completed,
        completed_at: i.completed_unix.max(0),
        created_at: i.created_unix.max(0),
        priority: i.priority.min(9) as u8,
        rrule: i.rrule.clone(),
        tags: i.tags.iter().map(|t| t.trim().to_string()).filter(|t| !t.is_empty()).collect(),
        parent: i.parent_uid.clone(),
        flagged: i.flagged,
        alarm_minutes: (i.alarm_minutes >= 0).then_some(i.alarm_minutes as i64),
        sort_order: i.sort_order,
        place: i.has_place.then(|| todo::TodoPlace {
            title: i.place_title.clone(),
            latitude: i.place_latitude,
            longitude: i.place_longitude,
            radius: if i.place_radius > 0.0 { i.place_radius } else { 100.0 },
            leaving: i.place_leaving,
        }),
        assignee: i.assignee.trim().to_string(),
        assignee_name: i.assignee_name.trim().to_string(),
    })
}

/// The whole of a reminder as an edit, to change one thing and write it back.
pub(super) fn edit_from(t: &Vtodo) -> TodoEdit {
    TodoEdit {
        title: t.summary.clone(),
        notes: t.description.clone(),
        url: t.url.clone(),
        due: t.due.map(|d| d.unix()),
        due_all_day: t.due.is_some_and(|d| d.all_day),
        tz: match t.due.map(|d| d.zone) {
            Some(Zone::Named(tz)) => Some(tz),
            _ => None,
        },
        completed: t.completed,
        completed_at: t.completed_unix,
        created_at: t.created_unix,
        priority: t.priority,
        rrule: t.rrule.clone(),
        tags: t.tags.clone(),
        parent: t.parent.clone(),
        flagged: t.flagged,
        alarm_minutes: t.alarm_minutes,
        sort_order: t.sort_order,
        place: t.place.clone(),
        assignee: t.assignee.clone(),
        assignee_name: t.assignee_name.clone(),
    }
}

/// The turn that is put off, as a reminder of its own, and the repeating one without it.
fn put_off(old: &TodoEdit, until: i64, now: i64) -> (Option<TodoEdit>, TodoEdit) {
    let mut next = None;
    if let (Some(due), false) = (old.due, old.rrule.trim().is_empty()) {
        // Turns nobody answered are over as well: the next one is still to come.
        let mut at = due;
        for _ in 0..2000 {
            next = todo::next_due(at, old.due_all_day, old.tz, &old.rrule);
            match next {
                Some(n) if n <= now => at = n,
                _ => break,
            }
        }
    }
    let turn = TodoEdit { due: Some(until), due_all_day: false, rrule: String::new(), alarm_minutes: None, completed: false, completed_at: 0, ..old.clone() };
    match next {
        Some(next) => {
            let series = TodoEdit { due: Some(next), ..old.clone() };
            let same = !old.due_all_day && (until - next).abs() < 60;
            ((!same).then_some(TodoEdit { place: None, created_at: 0, ..turn }), series)
        }
        None => (None, TodoEdit { alarm_minutes: old.alarm_minutes, ..turn }),
    }
}

fn is_conflict_error(e: &MailError) -> bool {
    matches!(e, MailError::Protocol { message } if calendar_is_conflict(message.clone()))
}

fn file_for(uid: &str) -> String {
    file_name(uid)
}

impl MailEngine {
    /// A kept reminder as an edit: what the person was looking at.
    pub(super) fn kept_edit(&self, account_id: &str, list_id: &str, href: &str) -> Result<TodoEdit, MailError> {
        let file = self.store.lock().unwrap().calendar_file(account_id, list_id, href)?;
        file.and_then(|f| todo::parse_todos(&f.ics).first().map(edit_from)).ok_or_else(|| MailError::NotFound { what: "reminder".into() })
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// The reminders of the given lists as last fetched. No network.
    pub fn reminder_cached(&self, account_id: String, list_ids: Vec<String>) -> Result<Vec<ReminderRecord>, MailError> {
        let store = self.store.lock().unwrap();
        if is_local(&account_id) {
            store.ensure_local_list(LOCAL_ACCOUNT, LOCAL_LIST, "Напоминания", "#007AFF")?;
        }
        let mut out = Vec::new();
        for id in list_ids {
            let Ok(list) = store.calendar(&account_id, &id) else { continue };
            out.extend(records_in(&account_id, &list, &store.calendar_all_files(&account_id, &id)?));
        }
        sort(&mut out);
        Ok(out)
    }

    /// Bring the lists up to date from the server (a list the server says has
    /// not changed is not asked again) and return their reminders.
    pub async fn reminder_sync(&self, account_id: String, list_ids: Vec<String>) -> Result<Vec<ReminderRecord>, MailError> {
        if is_local(&account_id) || is_subs(&account_id) {
            return self.reminder_cached(account_id, list_ids);
        }
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            self.graph_sync_tasks(&account_id, &graph, &list_ids).await?;
            return self.reminder_cached(account_id, list_ids);
        }
        let remote = self.caldav_list(&account_id).await?;
        self.store.lock().unwrap().replace_calendars(&account_id, &remote)?;
        let client = self.caldav_client(&account_id).await?;
        for id in &list_ids {
            let Some(rc) = remote.iter().find(|c| &c.id == id && c.todos) else { continue };
            let cal = self.store.lock().unwrap().calendar(&account_id, id)?;
            let unchanged = !rc.ctag.is_empty() && rc.ctag == cal.ctag && cal.covered_to > cal.covered_from;
            if !unchanged {
                let files = client.query_todos(&cal.url).await?;
                self.store.lock().unwrap().replace_todo_files(&account_id, id, &rc.ctag, &files)?;
            }
        }
        self.reminder_cached(account_id, list_ids)
    }

    /// Make a reminder, or change one (`input.href` says which).
    pub async fn reminder_save(&self, account_id: String, input: ReminderInput) -> Result<ReminderRecord, MailError> {
        let edit = edit_of(&input)?;
        if is_local(&account_id) {
            let store = self.store.lock().unwrap();
            store.ensure_local_list(LOCAL_ACCOUNT, LOCAL_LIST, "Напоминания", "#007AFF")?;
            let list = store.calendar(LOCAL_ACCOUNT, &input.list_id)?;
            return if input.href.trim().is_empty() {
                let uid = if input.uid.trim().is_empty() { new_uid() } else { input.uid.trim().to_string() };
                let ics = todo::new_todo(&uid, &edit);
                let href = format!("local/{}", file_for(&uid));
                store.put_calendar_file(LOCAL_ACCOUNT, &list.id, &href, "", &ics)?;
                Ok(record_of(LOCAL_ACCOUNT, &list, &href, "", &todo::parse_todos(&ics)[0]))
            } else {
                let current = store
                    .calendar_file(LOCAL_ACCOUNT, &list.id, &input.href)?
                    .ok_or_else(|| MailError::NotFound { what: "reminder".into() })?;
                let ics = todo::edit_todo(&current.ics, &edit).map_err(MailError::protocol)?;
                store.put_calendar_file(LOCAL_ACCOUNT, &list.id, &input.href, "", &ics)?;
                Ok(record_of(LOCAL_ACCOUNT, &list, &input.href, "", &todo::parse_todos(&ics)[0]))
            };
        }
        let list = self.store.lock().unwrap().calendar(&account_id, &input.list_id)?;
        writable(&list)?;
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            let old = if input.href.trim().is_empty() { None } else { Some(self.kept_edit(&account_id, &list.id, &input.href)?) };
            let f = self.graph_save_task(&account_id, &graph, &list.id, &input.href, &edit, old.as_ref()).await?;
            return Ok(record_of(&account_id, &list, &f.href, "", &todo::parse_todos(&f.ics)[0]));
        }
        let client = self.caldav_client(&account_id).await?;
        if input.href.trim().is_empty() {
            let uid = if input.uid.trim().is_empty() { new_uid() } else { input.uid.trim().to_string() };
            let ics = todo::new_todo(&uid, &edit);
            let url = format!("{}/{}", list.url.trim_end_matches('/'), file_for(&uid));
            let etag = client.put(&url, &ics, Cond::Create).await?;
            let href = path_of(&url);
            self.store.lock().unwrap().put_calendar_file(&account_id, &list.id, &href, &etag, &ics)?;
            return Ok(record_of(&account_id, &list, &href, &etag, &todo::parse_todos(&ics)[0]));
        }
        let current = self.caldav_current(&client, &account_id, &list.id, &input.href, &input.etag).await?;
        let ics = todo::edit_todo(&current.ics, &edit).map_err(MailError::protocol)?;
        let etag = client.put(&input.href, &ics, Cond::Match(&current.etag)).await?;
        self.store.lock().unwrap().put_calendar_file(&account_id, &list.id, &path_of(&input.href), &etag, &ics)?;
        Ok(record_of(&account_id, &list, &path_of(&input.href), &etag, &todo::parse_todos(&ics)[0]))
    }

    /// Tick a reminder off, or untick it. A repeating one moves to its next turn and leaves
    /// a done one on the day it was for, as in Apple's Reminders.
    pub async fn reminder_set_done(
        &self,
        account_id: String,
        list_id: String,
        href: String,
        etag: String,
        done: bool,
    ) -> Result<ReminderRecord, MailError> {
        let local = is_local(&account_id);
        let list = self.store.lock().unwrap().calendar(&account_id, &list_id)?;
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            writable(&list)?;
            let old = self.kept_edit(&account_id, &list_id, &href)?;
            let edit = TodoEdit { completed: done, completed_at: 0, ..old.clone() };
            let f = self.graph_save_task(&account_id, &graph, &list_id, &href, &edit, Some(&old)).await?;
            if done && !old.rrule.is_empty() {
                // To Do itself puts the next turn of a repeating task beside the finished one.
                if let Ok(files) = graph.tasks(&list_id).await {
                    self.store.lock().unwrap().replace_todo_files(&account_id, &list_id, "", &files)?;
                }
            }
            return Ok(record_of(&account_id, &list, &f.href, "", &todo::parse_todos(&f.ics)[0]));
        }
        let (current, client) = if local {
            let c = self
                .store
                .lock()
                .unwrap()
                .calendar_file(LOCAL_ACCOUNT, &list_id, &href)?
                .ok_or_else(|| MailError::NotFound { what: "reminder".into() })?;
            (c, None)
        } else {
            writable(&list)?;
            let client = self.caldav_client(&account_id).await?;
            (self.caldav_current(&client, &account_id, &list_id, &href, &etag).await?, Some(client))
        };
        let t = todo::parse_todos(&current.ics).into_iter().next().ok_or_else(|| MailError::Protocol { message: "the file has no reminder".into() })?;
        let mut edit = edit_from(&t);
        let mut advanced = false;
        let turn = TodoEdit { rrule: String::new(), alarm_minutes: None, place: None, completed: true, completed_at: now_unix(), ..edit.clone() };
        if done && !t.rrule.is_empty() {
            if let Some(due) = t.due {
                if let Some(next) = todo::next_due(due.unix(), due.all_day, edit.tz, &t.rrule) {
                    edit.due = Some(next);
                    edit.completed = false;
                    advanced = true;
                }
            }
        }
        if !advanced {
            edit.completed = done;
            edit.completed_at = if done { now_unix() } else { 0 };
        }
        let ics = todo::edit_todo(&current.ics, &edit).map_err(MailError::protocol)?;
        let path = path_of(&href);
        let new_etag = match &client {
            None => String::new(),
            Some(c) => c.put(&href, &ics, Cond::Match(&current.etag)).await?,
        };
        self.store.lock().unwrap().put_calendar_file(&account_id, &list_id, &path, &new_etag, &ics)?;
        if advanced {
            // The turn that was done stays in the calendar.
            // The reminder itself has moved on by now: a server that refuses this one changes nothing about that.
            let uid = new_uid();
            let done_ics = todo::new_todo(&uid, &turn);
            let kept = match &client {
                None => Some((format!("local/{}", file_for(&uid)), String::new())),
                Some(c) => {
                    let url = format!("{}/{}", list.url.trim_end_matches('/'), file_for(&uid));
                    c.put(&url, &done_ics, Cond::Create).await.ok().map(|etag| (path_of(&url), etag))
                }
            };
            if let Some((href, etag)) = kept {
                self.store.lock().unwrap().put_calendar_file(&account_id, &list_id, &href, &etag, &done_ics)?;
            }
        }
        Ok(record_of(&account_id, &list, &path, &new_etag, &todo::parse_todos(&ics)[0]))
    }

    /// Put one turn of a repeating reminder off to `until`: that turn becomes a reminder of its own, which rings
    /// once, and the repeating one goes on with its next turn, at the time it always had. Put off to that very
    /// turn, nothing is made: the two would ring together. After the last turn the reminder itself is moved.
    /// Gives back what rings at `until`.
    pub async fn reminder_put_off_turn(&self, account_id: String, list_id: String, href: String, etag: String, until: i64) -> Result<ReminderRecord, MailError> {
        let list = self.store.lock().unwrap().calendar(&account_id, &list_id)?;
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            writable(&list)?;
            let old = self.kept_edit(&account_id, &list_id, &href)?;
            let (turn, series) = put_off(&old, until, now_unix());
            let made = match &turn {
                Some(turn) => Some(self.graph_save_task(&account_id, &graph, &list_id, "", turn, None).await?),
                None => None,
            };
            let moved = self.graph_save_task(&account_id, &graph, &list_id, &href, &series, Some(&old)).await;
            if let (Err(_), Some(m)) = (&moved, &made) {
                // Asked again later, it must not stand there twice.
                if graph.remove_task(&list_id, &m.href).await.is_ok() {
                    self.store.lock().unwrap().delete_calendar_file(&account_id, &list_id, &m.href)?;
                }
            }
            let moved = moved?;
            let f = made.unwrap_or(moved);
            return Ok(record_of(&account_id, &list, &f.href, "", &todo::parse_todos(&f.ics)[0]));
        }
        let (current, client) = if is_local(&account_id) {
            let c = self.store.lock().unwrap().calendar_file(LOCAL_ACCOUNT, &list_id, &href)?;
            (c.ok_or_else(|| MailError::NotFound { what: "reminder".into() })?, None)
        } else {
            writable(&list)?;
            let client = self.caldav_client(&account_id).await?;
            (self.caldav_current(&client, &account_id, &list_id, &href, &etag).await?, Some(client))
        };
        let t = todo::parse_todos(&current.ics).into_iter().next().ok_or_else(|| MailError::Protocol { message: "the file has no reminder".into() })?;
        let old = edit_from(&t);
        let (turn, series) = put_off(&old, until, now_unix());
        let mut made = None;
        if let Some(turn) = &turn {
            // Named after its turn: asked again because an answer got lost, it is the same file and not a second one.
            let uid = format!("{}-{}", t.uid, old.due.unwrap_or(0));
            let ics = todo::new_todo(&uid, turn);
            let (at, etag) = match &client {
                None => (format!("local/{}", file_for(&uid)), String::new()),
                Some(c) => {
                    let url = format!("{}/{}", list.url.trim_end_matches('/'), file_for(&uid));
                    let etag = match c.put(&url, &ics, Cond::Create).await {
                        Err(e) if is_conflict_error(&e) => {
                            let there = c.get(&url).await?;
                            c.put(&url, &ics, Cond::Match(&there.etag)).await?
                        }
                        r => r?,
                    };
                    (path_of(&url), etag)
                }
            };
            self.store.lock().unwrap().put_calendar_file(&account_id, &list_id, &at, &etag, &ics)?;
            made = Some(record_of(&account_id, &list, &at, &etag, &todo::parse_todos(&ics)[0]));
        }
        let ics = todo::edit_todo(&current.ics, &series).map_err(MailError::protocol)?;
        let path = path_of(&href);
        let new_etag = match &client {
            None => String::new(),
            Some(c) => c.put(&href, &ics, Cond::Match(&current.etag)).await?,
        };
        self.store.lock().unwrap().put_calendar_file(&account_id, &list_id, &path, &new_etag, &ics)?;
        Ok(made.unwrap_or_else(|| record_of(&account_id, &list, &path, &new_etag, &todo::parse_todos(&ics)[0])))
    }

    /// Remove a reminder. Removing what is already gone is not an error.
    pub async fn reminder_delete(&self, account_id: String, list_id: String, href: String, etag: String) -> Result<(), MailError> {
        let path = path_of(&href);
        if !is_local(&account_id) {
            let list = self.store.lock().unwrap().calendar(&account_id, &list_id)?;
            writable(&list)?;
            match self.graph_client(&account_id)? {
                Some((graph, _)) => graph.remove_task(&list_id, &href).await?,
                None => self.caldav_client(&account_id).await?.delete(&path, &etag).await?,
            }
        }
        self.store.lock().unwrap().delete_calendar_file(&account_id, &list_id, &path)
    }

    /// A new list. On the device (`account_id` is `local`) or on a server's account.
    pub async fn reminder_create_list(&self, account_id: String, name: String, color_hex: String) -> Result<CalendarSource, MailError> {
        let name = name.trim().to_string();
        if name.is_empty() {
            return Err(MailError::Protocol { message: "a list needs a name".into() });
        }
        if is_local(&account_id) {
            let id = hex::encode(rand::random::<[u8; 6]>());
            let store = self.store.lock().unwrap();
            store.ensure_local_list(LOCAL_ACCOUNT, &id, &name, &color_hex)?;
            return Ok(source(LOCAL_ACCOUNT, &store.calendar(LOCAL_ACCOUNT, &id)?));
        }
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            return self.graph_make(&account_id, &graph, &name, &color_hex, true).await;
        }
        let client = self.caldav_client(&account_id).await?;
        let id = client.make_calendar(&name, &color_hex, true).await?;
        let remote = self.caldav_list(&account_id).await?;
        self.store.lock().unwrap().replace_calendars(&account_id, &remote)?;
        let list = self.store.lock().unwrap().calendar(&account_id, &id).or_else(|_| {
            self.store.lock().unwrap().calendars(&account_id)?.into_iter().find(|c| c.name == name && c.todos).ok_or_else(|| MailError::NotFound { what: "list".into() })
        })?;
        Ok(source(&account_id, &list))
    }

    /// Name and colour of a list of the device.
    pub fn reminder_update_list(&self, list_id: String, name: String, color_hex: String) -> Result<(), MailError> {
        self.store.lock().unwrap().rename_calendar(LOCAL_ACCOUNT, &list_id, name.trim(), &color_hex)
    }

    /// Delete a list of the device with its reminders.
    pub fn reminder_delete_list(&self, list_id: String) -> Result<(), MailError> {
        if list_id == LOCAL_LIST {
            return Err(MailError::Protocol { message: "the first list stays".into() });
        }
        self.store.lock().unwrap().remove_calendar(LOCAL_ACCOUNT, &list_id)
    }

    /// Delete a list on a server, with everything in it.
    pub async fn reminder_delete_remote_list(&self, account_id: String, list_id: String) -> Result<(), MailError> {
        let list = self.store.lock().unwrap().calendar(&account_id, &list_id)?;
        writable(&list)?;
        match self.graph_client(&account_id)? {
            Some((graph, _)) => graph.remove_list(&list.id, true).await?,
            None => self.caldav_client(&account_id).await?.remove_calendar(&list.id).await?,
        }
        self.store.lock().unwrap().remove_calendar(&account_id, &list_id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input(title: &str) -> ReminderInput {
        ReminderInput {
            list_id: LOCAL_LIST.into(),
            href: String::new(),
            etag: String::new(),
            uid: String::new(),
            title: title.into(),
            notes: String::new(),
            url: String::new(),
            has_due: true,
            due_unix: 1_800_000_000,
            due_all_day: false,
            time_zone: "Europe/Berlin".into(),
            completed: false,
            priority: 0,
            rrule: String::new(),
            tags: vec![],
            parent_uid: String::new(),
            flagged: false,
            alarm_minutes: -1,
            sort_order: 0,
            has_place: false,
            place_title: String::new(),
            place_latitude: 0.0,
            place_longitude: 0.0,
            place_radius: 0.0,
            place_leaving: false,
            assignee: String::new(),
            assignee_name: String::new(),
            completed_unix: 0,
            created_unix: 0,
        }
    }

    /// A reminder ticked off long ago, copied from another app, keeps its days, and a later edit too.
    #[tokio::test]
    async fn a_completed_reminder_keeps_its_days() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let old = ReminderInput { completed: true, completed_unix: 1_600_000_000, created_unix: 1_500_000_000, uid: "apple-1".into(), ..input("Milk") };
        let made = engine.reminder_save(LOCAL_ACCOUNT.into(), old.clone()).await.unwrap();
        assert!(made.completed);
        assert_eq!((made.completed_unix, made.created_unix), (1_600_000_000, 1_500_000_000));
        let edit = ReminderInput { href: made.href.clone(), title: "Oat milk".into(), completed_unix: made.completed_unix, ..old };
        let edited = engine.reminder_save(LOCAL_ACCOUNT.into(), edit).await.unwrap();
        assert_eq!((edited.completed_unix, edited.created_unix), (1_600_000_000, 1_500_000_000));
    }

    #[tokio::test]
    async fn reminders_of_the_device_are_made_ticked_and_removed() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let lists = engine.calendar_cached_calendars(LOCAL_ACCOUNT.into()).unwrap();
        assert!(lists.iter().all(|l| !l.todos));
        assert!(engine.reminder_cached(LOCAL_ACCOUNT.into(), vec![LOCAL_LIST.into()]).unwrap().is_empty());
        let a = engine.reminder_save(LOCAL_ACCOUNT.into(), input("Call mum")).await.unwrap();
        let mut second = input("Pay rent");
        second.has_due = false;
        engine.reminder_save(LOCAL_ACCOUNT.into(), second).await.unwrap();
        let all = engine.reminder_cached(LOCAL_ACCOUNT.into(), vec![LOCAL_LIST.into()]).unwrap();
        // The one with a due date comes first.
        assert_eq!(all.iter().map(|r| r.title.as_str()).collect::<Vec<_>>(), ["Call mum", "Pay rent"]);

        let done = engine.reminder_set_done(LOCAL_ACCOUNT.into(), LOCAL_LIST.into(), a.href.clone(), String::new(), true).await.unwrap();
        assert!(done.completed);
        let all = engine.reminder_cached(LOCAL_ACCOUNT.into(), vec![LOCAL_LIST.into()]).unwrap();
        assert_eq!(all.last().unwrap().title, "Call mum");

        engine.reminder_delete(LOCAL_ACCOUNT.into(), LOCAL_LIST.into(), a.href, String::new()).await.unwrap();
        assert_eq!(engine.reminder_cached(LOCAL_ACCOUNT.into(), vec![LOCAL_LIST.into()]).unwrap().len(), 1);
    }

    #[tokio::test]
    async fn ticking_a_repeating_reminder_moves_it_on() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let mut weekly = input("Water plants");
        weekly.rrule = "FREQ=WEEKLY".into();
        let r = engine.reminder_save(LOCAL_ACCOUNT.into(), weekly).await.unwrap();
        let after = engine.reminder_set_done(LOCAL_ACCOUNT.into(), LOCAL_LIST.into(), r.href, String::new(), true).await.unwrap();
        assert!(!after.completed);
        assert_eq!(after.due_unix - r.due_unix, 7 * 86400);
        // What was done stays on its day, once, and does not repeat.
        let all = engine.reminder_cached(LOCAL_ACCOUNT.into(), vec![LOCAL_LIST.into()]).unwrap();
        assert_eq!(all.len(), 2);
        let done = all.iter().find(|x| x.completed).unwrap();
        assert_eq!((done.title.as_str(), done.due_unix, done.rrule.as_str(), done.alarm_minutes), ("Water plants", r.due_unix, "", -1));
        assert!(done.completed_unix > 0 && done.href != after.href);
    }

    /// a daily one put off by an hour rings tomorrow at its own time again.
    #[tokio::test]
    async fn only_one_turn_of_a_repeating_reminder_is_put_off() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let due = (now_unix() / 60 + 10) * 60;
        let daily = ReminderInput { rrule: "FREQ=DAILY".into(), alarm_minutes: 15, due_unix: due, time_zone: "UTC".into(), ..input("Pills") };
        let r = engine.reminder_save(LOCAL_ACCOUNT.into(), daily.clone()).await.unwrap();
        let off = |href: String, until: i64| engine.reminder_put_off_turn(LOCAL_ACCOUNT.into(), LOCAL_LIST.into(), href, String::new(), until);
        let all = || engine.reminder_cached(LOCAL_ACCOUNT.into(), vec![LOCAL_LIST.into()]).unwrap();
        let once = off(r.href.clone(), due + 3600).await.unwrap();
        assert_eq!((once.due_unix, once.rrule.as_str(), once.alarm_minutes, once.completed), (due + 3600, "", -1, false));
        let series = all().into_iter().find(|x| x.href == r.href).unwrap();
        assert_eq!((series.due_unix, series.rrule.as_str(), series.alarm_minutes), (due + 86400, "FREQ=DAILY", 15));
        assert_eq!(all().len(), 2);
        // The one put off ends with its tick, the repeating one stays where it is.
        engine.reminder_set_done(LOCAL_ACCOUNT.into(), LOCAL_LIST.into(), once.href, String::new(), true).await.unwrap();
        let open: Vec<_> = all().into_iter().filter(|x| !x.completed).map(|x| x.due_unix).collect();
        assert_eq!(open, [due + 86400]);
        // "Tomorrow" is the next turn itself: nothing beside it.
        let next = off(r.href.clone(), due + 2 * 86400).await.unwrap();
        assert_eq!((next.href.as_str(), next.due_unix, all().len()), (r.href.as_str(), due + 2 * 86400, 2));

        // Unanswered for days: the turns that are over do not come up one after another.
        let old = engine.reminder_save(LOCAL_ACCOUNT.into(), ReminderInput { due_unix: due - 5 * 86400, title: "Old".into(), ..daily.clone() }).await.unwrap();
        off(old.href.clone(), due + 60).await.unwrap();
        assert_eq!(all().into_iter().find(|x| x.href == old.href).unwrap().due_unix, due);
        // The last turn takes the reminder along.
        let last = engine.reminder_save(LOCAL_ACCOUNT.into(), ReminderInput { rrule: "FREQ=DAILY;COUNT=1".into(), title: "Last".into(), ..daily }).await.unwrap();
        let moved = off(last.href.clone(), due + 7200).await.unwrap();
        assert_eq!((moved.href, moved.due_unix, moved.rrule.as_str()), (last.href, due + 7200, ""));
    }

    #[tokio::test]
    async fn lists_of_the_device_can_be_added_renamed_and_removed() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        engine.reminder_cached(LOCAL_ACCOUNT.into(), vec![]).unwrap();
        let l = engine.reminder_create_list(LOCAL_ACCOUNT.into(), "Groceries".into(), "#34C759".into()).await.unwrap();
        assert!(l.todos && !l.events);
        engine.reminder_update_list(l.id.clone(), "Shopping".into(), "#FF9500".into()).unwrap();
        let lists = engine.calendar_cached_calendars(LOCAL_ACCOUNT.into()).unwrap();
        assert_eq!(lists.iter().filter(|x| x.todos).map(|x| x.name.as_str()).collect::<Vec<_>>().len(), 2);
        engine.reminder_delete_list(l.id).unwrap();
        assert!(engine.reminder_delete_list(LOCAL_LIST.into()).is_err());
    }
}
