//! Calendars and reminders of a Microsoft mailbox: the engine's side of `graph_calendar.rs`.

use serde_json::{json, Map, Value};

use super::*;
use crate::graph::Client;
use crate::graph_calendar as ms;
use crate::ical::todo::TodoEdit;

fn day_of(unix: i64, all_day: bool, tz: Option<Tz>) -> chrono::NaiveDate {
    let zone = if all_day { Zone::Floating } else { tz.map(Zone::Named).unwrap_or(Zone::Floating) };
    ical::wall_in(unix, zone).date()
}

/// `unix` moved as far as `from` → `to` is, on the wall clock of the event.
fn moved_by(unix: i64, from: i64, to: i64, all_day: bool, tz: Option<Tz>) -> i64 {
    let zone = if all_day { Zone::Floating } else { tz.map(Zone::Named).unwrap_or(Zone::Floating) };
    let by = ical::wall_in(to, zone) - ical::wall_in(from, zone);
    ical::instant(ical::wall_in(unix, zone) + by, zone)
}

impl MailEngine {
    /// The Microsoft client for an account whose calendar was allowed by a Microsoft sign-in.
    /// None: the account's calendar is of another kind.
    pub(super) fn graph_client(&self, account_id: &str) -> Result<Option<(Client, String)>, MailError> {
        if is_local(account_id) || is_subs(account_id) {
            return Ok(None);
        }
        let own = self.creds.read().unwrap().get(&format!("cal:{account_id}")).cloned().unwrap_or_default();
        let config = self.store.lock().unwrap().account(account_id)?;
        let microsoft = config.protocol == crate::model::MailProtocol::Graph;
        if crate::auth::oauth_token(&own).is_none() {
            if microsoft {
                return Err(MailError::Auth { message: "allow the calendar and reminders of this Microsoft mailbox first".into() });
            }
            return Ok(None);
        }
        let base = if microsoft { config.jmap_url.trim() } else { "" };
        Ok(Some((Client::for_calendar(&own, base)?, config.email.clone())))
    }

    /// The calendars and lists; a colour Microsoft does not have is the one chosen here.
    pub(super) async fn graph_list(&self, account_id: &str, graph: &Client) -> Result<Vec<caldav::RemoteCalendar>, MailError> {
        let mut found = graph.calendars_and_lists().await?;
        let known = self.store.lock().unwrap().calendars(account_id)?;
        for c in found.iter_mut().filter(|c| c.color.is_empty()) {
            if let Some(k) = known.iter().find(|k| k.id == c.id) {
                c.color = k.color.clone();
            }
        }
        Ok(found)
    }

    pub(super) async fn graph_sync_events(&self, account_id: &str, graph: &Client, me: &str, ids: Vec<String>, from: i64, to: i64) -> Result<Vec<CalendarEventRecord>, MailError> {
        let remote = self.graph_list(account_id, graph).await?;
        self.store.lock().unwrap().replace_calendars(account_id, &remote)?;
        for id in ids.iter().filter(|id| remote.iter().any(|c| &c.id == *id && c.events)) {
            let files = graph.events(id, from, to, me).await?;
            self.store.lock().unwrap().store_calendar_window(account_id, id, (from, to), "", &files)?;
        }
        self.calendar_cached_events(account_id.to_string(), ids, from, to)
    }

    /// Keep an event as the server gave it, and hand it to the app.
    fn graph_keep(&self, account_id: &str, cal: &StoredCalendar, v: &Value, me: &str) -> Result<CalendarEventRecord, MailError> {
        let ics = ms::event_ics(v, me).ok_or_else(|| MailError::Protocol { message: "Microsoft sent an event without a time".into() })?;
        let href = v["id"].as_str().unwrap_or_default();
        let (start, end) = ms::span(v).unwrap_or((0, 1));
        self.store.lock().unwrap().put_calendar_file(account_id, &cal.id, href, "", &ics)?;
        record_near(account_id, cal, href, "", &ics, start, end)
    }

    pub(super) async fn graph_save(&self, account_id: &str, graph: &Client, me: &str, input: CalendarEventInput, scope: CalendarScope) -> Result<CalendarEventRecord, MailError> {
        let cal = self.store.lock().unwrap().calendar(account_id, &input.calendar_id)?;
        writable(&cal)?;
        if !input.attachments_add.is_empty() || !input.attachments_remove.is_empty() {
            return Err(MailError::Protocol { message: "a Microsoft calendar does not take files from this app".into() });
        }
        if input.alarm2_minutes.is_some_and(|n| n >= 0) {
            return Err(MailError::Protocol { message: "a Microsoft calendar takes one alert".into() });
        }
        let edit = edit_of(&input)?;
        let (tz, all_day) = (edit.tz, edit.all_day);
        let rule = input.rrule.as_deref().map(str::trim);

        // What the person was looking at: only what they changed is sent.
        let seen = if input.href.is_empty() {
            None
        } else {
            let file = self.store.lock().unwrap().calendar_file(account_id, &cal.id, &input.href)?;
            file.and_then(|f| ical::parse_events(&f.ics).into_iter().next())
        };
        let mut body = Map::new();
        let changed = |new: &str, old: Option<&String>| old.map(|o| o != new).unwrap_or(true);
        if changed(&input.title, seen.as_ref().map(|s| &s.summary)) {
            body.insert("subject".into(), json!(input.title));
        }
        if changed(&input.location, seen.as_ref().map(|s| &s.location)) {
            body.insert("location".into(), json!({ "displayName": input.location }));
        }
        // No field for a link either: it goes under the notes. A meeting's own link is not one to write.
        let link = input.url.trim();
        let new_link = !link.is_empty() && !input.notes.contains(link) && changed(link, seen.as_ref().map(|s| &s.url));
        if new_link || changed(input.notes.trim(), seen.as_ref().map(|s| &s.description)) {
            let notes = if new_link { format!("{}\n{link}", input.notes).trim().to_string() } else { input.notes.clone() };
            body.insert("body".into(), json!({ "contentType": "text", "content": notes }));
        }
        if let Some(free) = input.shows_free.filter(|f| seen.as_ref().is_none_or(|s| (s.transp == "TRANSPARENT") != *f)) {
            body.insert("showAs".into(), json!(if free { "free" } else { "busy" }));
        }
        if let Some(private) = input.is_private.filter(|p| seen.as_ref().is_none_or(|s| s.private != *p)) {
            body.insert("sensitivity".into(), json!(if private { "private" } else { "normal" }));
        }
        if let Some(minutes) = input.alarm_minutes {
            body.insert("isReminderOn".into(), json!(minutes >= 0));
            if minutes >= 0 {
                body.insert("reminderMinutesBeforeStart".into(), json!(minutes));
            }
        }
        let repeat = |start: i64| -> Result<Option<Value>, MailError> {
            match rule {
                Some(r) if !r.is_empty() => Ok(Some(ms::recurrence_of(r, day_of(start, all_day, tz))?)),
                _ => Ok(None),
            }
        };

        if input.href.trim().is_empty() {
            ms::put_times(&mut body, input.start_unix, input.end_unix, all_day, tz);
            if let Some(r) = repeat(input.start_unix)? {
                body.insert("recurrence".into(), r);
            }
            let made = graph.create_event(&cal.url, body).await?;
            return self.graph_keep(account_id, &cal, &made, me);
        }

        let same_time = seen
            .as_ref()
            .and_then(|s| s.first())
            .is_some_and(|o| (o.start, o.end, o.all_day) == (input.start_unix, input.end_unix, all_day));
        let series = match (scope, input.recurrence_id_unix) {
            (CalendarScope::ThisOne, _) | (_, None) => None,
            (_, Some(slot)) => graph.series(&input.href).await?.map(|m| (m, slot)),
        };
        let Some((master, slot)) = series else {
            if !same_time {
                ms::put_times(&mut body, input.start_unix, input.end_unix, all_day, tz);
            }
            if input.recurrence_id_unix.is_none() {
                if let Some(r) = repeat(input.start_unix)? {
                    body.insert("recurrence".into(), r);
                    ms::put_times(&mut body, input.start_unix, input.end_unix, all_day, tz);
                }
            }
            let v = if body.is_empty() { graph.event(&input.href).await? } else { graph.change_event(&input.href, body).await? };
            return self.graph_keep(account_id, &cal, &v, me);
        };

        let master_id = master["id"].as_str().unwrap_or_default().to_string();
        let (first, _) = ms::span(&master).ok_or_else(|| MailError::Protocol { message: "Microsoft sent a series without a time".into() })?;
        let old = &master["recurrence"];
        if scope == CalendarScope::ThisAndFuture && day_of(slot, all_day, tz) > day_of(first, all_day, tz) {
            let fresh = match repeat(input.start_unix)? {
                Some(r) => Some(r),
                None if rule == Some("") => None,
                None if old["range"]["type"] == "numbered" => {
                    return Err(MailError::Protocol { message: "Microsoft: a series with a fixed number of repeats can only be changed as a whole".into() });
                }
                None => {
                    let to = day_of(input.start_unix, all_day, tz);
                    Some(ms::moved(old, to, (to - day_of(slot, all_day, tz)).num_days()))
                }
            };
            // The new series is a copy of the old one with the changes in it.
            let mut whole = Map::new();
            for k in ["subject", "body", "location", "showAs", "sensitivity", "isReminderOn", "reminderMinutesBeforeStart"] {
                if let Some(v) = body.get(k).or_else(|| master.get(k)).filter(|v| !v.is_null()) {
                    whole.insert(k.into(), v.clone());
                }
            }
            // The people of a meeting would be asked anew by a second series; that is theirs to decide.
            if master["attendees"].as_array().is_some_and(|l| !l.is_empty()) {
                return Err(MailError::Protocol { message: "Microsoft: a meeting with other people can be changed one at a time or as a whole".into() });
            }
            ms::put_times(&mut whole, input.start_unix, input.end_unix, all_day, tz);
            if let Some(r) = fresh {
                whole.insert("recurrence".into(), r);
            }
            let made = graph.create_event(&cal.url, whole).await?;
            if let Err(e) = self.graph_cut(graph, &master_id, old, day_of(slot, all_day, tz)).await {
                // Both series side by side would double every later event.
                let _ = graph.remove_event(made["id"].as_str().unwrap_or_default()).await;
                return Err(e);
            }
            return self.graph_keep(account_id, &cal, &made, me);
        }

        // The whole series keeps its first day and moves by what this occurrence moved.
        let start = moved_by(first, slot, input.start_unix, all_day, tz);
        if rule == Some("") {
            body.insert("recurrence".into(), Value::Null);
        } else if let Some(r) = repeat(start)? {
            body.insert("recurrence".into(), r);
        }
        if !same_time || body.contains_key("recurrence") {
            ms::put_times(&mut body, start, start + (input.end_unix - input.start_unix).max(0), all_day, tz);
            if !body.contains_key("recurrence") {
                let days = (day_of(start, all_day, tz) - day_of(first, all_day, tz)).num_days();
                body.insert("recurrence".into(), ms::moved(old, day_of(start, all_day, tz), days));
            }
        }
        let after = if body.is_empty() { master } else { graph.change_event(&master_id, body).await? };
        // The occurrence they changed, as it is now; if the series was laid out anew it has another id.
        match graph.event(&input.href).await {
            Ok(v) => self.graph_keep(account_id, &cal, &v, me),
            Err(_) => {
                self.store.lock().unwrap().delete_calendar_file(account_id, &cal.id, &input.href)?;
                self.graph_keep(account_id, &cal, &after, me)
            }
        }
    }

    /// End a series on the day before `day`.
    async fn graph_cut(&self, graph: &Client, master_id: &str, recurrence: &Value, day: chrono::NaiveDate) -> Result<(), MailError> {
        let mut cut = recurrence.clone();
        let last = day.pred_opt().unwrap_or(day).format("%Y-%m-%d").to_string();
        cut["range"] = json!({ "type": "endDate", "startDate": recurrence["range"]["startDate"], "endDate": last });
        if let Some(zone) = recurrence["range"].get("recurrenceTimeZone") {
            cut["range"]["recurrenceTimeZone"] = zone.clone();
        }
        let mut body = Map::new();
        body.insert("recurrence".into(), cut);
        graph.change_event(master_id, body).await.map(|_| ())
    }

    pub(super) async fn graph_delete(&self, account_id: &str, graph: &Client, calendar_id: &str, href: &str, slot: Option<i64>, scope: CalendarScope) -> Result<(), MailError> {
        let cal = self.store.lock().unwrap().calendar(account_id, calendar_id)?;
        writable(&cal)?;
        let series = match (scope, slot) {
            (CalendarScope::ThisOne, _) | (_, None) => None,
            (_, Some(slot)) => match graph.series(href).await {
                Ok(m) => m.map(|m| (m, slot)),
                // Already gone.
                Err(MailError::NotFound { .. }) => None,
                Err(e) => return Err(e),
            },
        };
        match series {
            None => graph.remove_event(href).await?,
            Some((m, slot)) => {
                let id = m["id"].as_str().unwrap_or_default();
                let all_day = m["isAllDay"].as_bool().unwrap_or(false);
                let day = day_of(slot, all_day, None);
                let first = ms::span(&m).map(|(s, _)| day_of(s, all_day, None));
                if scope == CalendarScope::ThisAndFuture && first.is_some_and(|f| day > f) {
                    self.graph_cut(graph, id, &m["recurrence"], day).await?;
                } else {
                    graph.remove_event(id).await?;
                }
            }
        }
        self.store.lock().unwrap().delete_calendar_file(account_id, &cal.id, href)
    }

    /// Answer an invitation. Microsoft tells the organiser itself, so there is nothing to mail.
    pub(super) async fn graph_respond(&self, account_id: &str, graph: &Client, me: &str, calendar_id: &str, href: &str, status: &str, comment: &str) -> Result<InvitationAnswer, MailError> {
        let cal = self.store.lock().unwrap().calendar(account_id, calendar_id)?;
        let v = graph.event(href).await?;
        // An invitation to a series is answered for the series, not for the one day that was open.
        let master = v["seriesMasterId"].as_str().filter(|m| v["type"] == "occurrence" && !m.is_empty());
        let how = match status {
            "ACCEPTED" => "accept",
            "TENTATIVE" => "tentativelyAccept",
            _ => "decline",
        };
        graph.answer_event(master.unwrap_or(href), how, comment).await?;
        let mut answered = v.clone();
        answered["responseStatus"] = json!({ "response": match status { "ACCEPTED" => "accepted", "TENTATIVE" => "tentativelyAccepted", _ => "declined" } });
        let record = self.graph_keep(account_id, &cal, &answered, me)?;
        if status == "DECLINED" {
            // Microsoft takes a declined meeting out of the calendar.
            self.store.lock().unwrap().delete_calendar_file(account_id, &cal.id, href)?;
        }
        let organizer_email = record.organizer_email.clone();
        Ok(InvitationAnswer { record, reply_ics: String::new(), organizer_email, my_email: me.to_string() })
    }

    /// A new calendar or list, which then shows up in the cached ones.
    pub(super) async fn graph_make(&self, account_id: &str, graph: &Client, name: &str, color: &str, todos: bool) -> Result<CalendarSource, MailError> {
        let id = graph.make_list(name, todos).await?;
        let remote = self.graph_list(account_id, graph).await?;
        let mut store = self.store.lock().unwrap();
        store.replace_calendars(account_id, &remote)?;
        store.rename_calendar(account_id, &id, name, color)?;
        Ok(source(account_id, &store.calendar(account_id, &id)?))
    }

    // MARK: Tasks

    pub(super) async fn graph_sync_tasks(&self, account_id: &str, graph: &Client, ids: &[String]) -> Result<(), MailError> {
        let remote = self.graph_list(account_id, graph).await?;
        self.store.lock().unwrap().replace_calendars(account_id, &remote)?;
        for id in ids.iter().filter(|id| remote.iter().any(|c| &c.id == *id && c.todos)) {
            let files = graph.tasks(id).await?;
            self.store.lock().unwrap().replace_todo_files(account_id, id, "", &files)?;
        }
        Ok(())
    }

    /// Write a task; `old` is what the person was looking at, none for a new one.
    pub(super) async fn graph_save_task(&self, account_id: &str, graph: &Client, list: &str, href: &str, edit: &TodoEdit, old: Option<&TodoEdit>) -> Result<caldav::Resource, MailError> {
        let file = match old {
            None => graph.create_task(list, edit).await?,
            Some(old) => graph.change_task(list, href, edit, old).await?,
        };
        self.store.lock().unwrap().put_calendar_file(account_id, list, &file.href, "", &file.ics)?;
        Ok(file)
    }
}
