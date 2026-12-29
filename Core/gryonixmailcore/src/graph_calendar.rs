//! The calendars of a Microsoft mailbox and its Microsoft To Do lists, through
//! Microsoft Graph. The other half of `graph.rs`, with a sign-in of its own: the
//! person allows calendar and tasks apart from mail, so a mailbox whose
//! organisation refuses one keeps the other.
//!
//! Events come out as small iCalendar files, one per occurrence (Graph expands
//! repeats itself), as they do for Exchange (`ews.rs`); tasks come out as `VTODO`.
//! What To Do has no field for is said, not dropped in silence.

use std::time::Duration;

use chrono::{Datelike, NaiveDate, NaiveDateTime};
use chrono_tz::Tz;
use serde_json::{json, Map, Value};

use crate::caldav::{RemoteCalendar, Resource};
use crate::error::MailError;
use crate::ews::RecurrenceEnd;
use crate::graph::Client;
use crate::ical::todo::{self, TodoEdit};
use crate::ical::{instant, wall_in, Zone};
use crate::jmap::{escape, parse_rfc3339};

/// Between a task's id and the id of a step in it, in the `href` of the step.
const STEP: &str = "/c/";
const EVENT_FIELDS: &str = "id,iCalUId,subject,body,location,start,end,isAllDay,isCancelled,isOrganizer,isReminderOn,\
reminderMinutesBeforeStart,showAs,sensitivity,type,seriesMasterId,organizer,attendees,responseStatus,onlineMeeting,originalStartTimeZone,recurrence";
/// Graph refuses a longer stretch than five years in one question.
const VIEW_SPAN: i64 = 2 * 366 * 86_400;

pub(crate) fn text(v: &Value, k: &str) -> String {
    v.get(k).and_then(Value::as_str).unwrap_or("").to_string()
}

fn flag(v: &Value, k: &str) -> bool {
    v.get(k).and_then(Value::as_bool).unwrap_or(false)
}

fn list(v: &Value) -> Vec<Value> {
    v.get("value").and_then(Value::as_array).cloned().unwrap_or_default()
}

fn protocol(message: &str) -> MailError {
    MailError::Protocol { message: message.to_string() }
}

/// A `dateTimeTimeZone`: the wall clock it names, and in which zone.
fn wall(v: Option<&Value>) -> Option<(NaiveDateTime, Zone)> {
    let v = v?;
    let at = NaiveDateTime::parse_from_str(v.get("dateTime")?.as_str()?.get(..19)?, "%Y-%m-%dT%H:%M:%S").ok()?;
    let zone = match v.get("timeZone").and_then(Value::as_str).unwrap_or("UTC") {
        "" | "UTC" => Zone::Utc,
        name => zone_named(name).map(Zone::Named).unwrap_or(Zone::Utc),
    };
    Some((at, zone))
}

fn zone_named(name: &str) -> Option<Tz> {
    crate::ical::zone_by_name(name)
}

/// An instant as Graph is told it, on the clock of `tz` (UTC without one).
fn moment(unix: i64, all_day: bool, tz: Option<Tz>) -> Value {
    let zone = tz.map(|t| crate::ews::windows_zone(t.name()).unwrap_or(t.name())).unwrap_or("UTC");
    if all_day {
        json!({ "dateTime": wall_in(unix, Zone::Floating).format("%Y-%m-%dT00:00:00").to_string(), "timeZone": zone })
    } else {
        let at = wall_in(unix, tz.map(Zone::Named).unwrap_or(Zone::Utc));
        json!({ "dateTime": at.format("%Y-%m-%dT%H:%M:%S").to_string(), "timeZone": zone })
    }
}

fn day_text(d: NaiveDate) -> String {
    d.format("%Y-%m-%d").to_string()
}

/// The text of a body, whichever of the two forms it came in.
fn body_text(v: &Value) -> String {
    let body = v.get("body").unwrap_or(&Value::Null);
    let content = text(body, "content");
    let plain = if text(body, "contentType").eq_ignore_ascii_case("html") {
        crate::mime::html_to_text(&content)
    } else {
        content
    };
    plain.replace("\r\n", "\n").trim().to_string()
}

// MARK: - Repeats

const DAYS: [(&str, &str); 7] = [
    ("MO", "monday"),
    ("TU", "tuesday"),
    ("WE", "wednesday"),
    ("TH", "thursday"),
    ("FR", "friday"),
    ("SA", "saturday"),
    ("SU", "sunday"),
];
const INDEXES: [(i32, &str); 5] = [(1, "first"), (2, "second"), (3, "third"), (4, "fourth"), (-1, "last")];

/// A repeat rule as Graph's `patternedRecurrence`, starting on `first`.
pub fn recurrence_of(rule: &str, first: NaiveDate) -> Result<Value, MailError> {
    let bad = || MailError::Protocol { message: format!("Microsoft cannot repeat like this: {rule}") };
    let mut parts = std::collections::HashMap::new();
    for part in rule.trim().trim_start_matches("RRULE:").split(';') {
        if let Some((k, v)) = part.split_once('=') {
            parts.insert(k.trim().to_ascii_uppercase(), v.trim().to_ascii_uppercase());
        }
    }
    // Parts with no counterpart would quietly become another repeat.
    if parts.keys().any(|k| !["FREQ", "INTERVAL", "COUNT", "UNTIL", "BYDAY", "BYMONTHDAY", "BYMONTH", "BYSETPOS", "WKST"].contains(&k.as_str())) {
        return Err(bad());
    }
    let one = |k: &str| -> Result<Option<i32>, MailError> { parts.get(k).map(|v| v.parse::<i32>().map_err(|_| bad())).transpose() };
    let interval = one("INTERVAL")?.unwrap_or(1).max(1);
    let mut days = Vec::new();
    let mut nth: Option<i32> = one("BYSETPOS")?;
    for d in parts.get("BYDAY").map(|s| s.split(',').collect::<Vec<_>>()).unwrap_or_default() {
        let (n, code) = d.split_at_checked(d.len().saturating_sub(2)).ok_or_else(bad)?;
        days.push(DAYS.iter().find(|(c, _)| *c == code).ok_or_else(bad)?.1);
        if !n.is_empty() {
            let n = n.trim_start_matches('+').parse::<i32>().map_err(|_| bad())?;
            if nth.is_some_and(|m| m != n) {
                return Err(bad());
            }
            nth = Some(n);
        }
    }
    let today = DAYS[first.weekday().num_days_from_monday() as usize].1;
    let freq = parts.get("FREQ").map(String::as_str).unwrap_or("");
    let pattern = match freq {
        "DAILY" if days.is_empty() => json!({ "type": "daily", "interval": interval }),
        // "Every weekday", said as a daily repeat.
        "DAILY" if interval == 1 => json!({ "type": "weekly", "interval": 1, "daysOfWeek": days, "firstDayOfWeek": "monday" }),
        "WEEKLY" => {
            if days.is_empty() {
                days.push(today);
            }
            json!({ "type": "weekly", "interval": interval, "daysOfWeek": days, "firstDayOfWeek": "monday" })
        }
        "MONTHLY" | "YEARLY" => {
            let yearly = freq == "YEARLY";
            let mut p = if days.is_empty() {
                let day = one("BYMONTHDAY")?.unwrap_or(first.day() as i32);
                if !(1..=31).contains(&day) {
                    return Err(bad());
                }
                json!({ "type": if yearly { "absoluteYearly" } else { "absoluteMonthly" }, "interval": interval, "dayOfMonth": day })
            } else {
                let index = INDEXES.iter().find(|(n, _)| Some(*n) == nth).ok_or_else(bad)?.1;
                json!({ "type": if yearly { "relativeYearly" } else { "relativeMonthly" }, "interval": interval, "daysOfWeek": days, "index": index })
            };
            if yearly {
                p["month"] = json!(one("BYMONTH")?.unwrap_or(first.month() as i32));
            } else if parts.contains_key("BYMONTH") {
                return Err(bad());
            }
            p
        }
        _ => return Err(bad()),
    };
    let until = parts.get("UNTIL").and_then(|u| NaiveDate::parse_from_str(u.get(..8)?, "%Y%m%d").ok());
    let end = match (one("COUNT")?, until) {
        (Some(n), _) if n > 0 => RecurrenceEnd::Count(n as u32),
        (_, Some(d)) => RecurrenceEnd::Until(day_text(d)),
        _ => RecurrenceEnd::Never,
    };
    Ok(json!({ "pattern": pattern, "range": range(first, &end) }))
}

fn range(first: NaiveDate, end: &RecurrenceEnd) -> Value {
    match end {
        RecurrenceEnd::Never => json!({ "type": "noEnd", "startDate": day_text(first) }),
        RecurrenceEnd::Until(d) => json!({ "type": "endDate", "startDate": day_text(first), "endDate": d }),
        RecurrenceEnd::Count(n) => json!({ "type": "numbered", "startDate": day_text(first), "numberOfOccurrences": n }),
    }
}

/// Graph's repeat as a rule; empty when there is none.
pub fn rule_of(r: &Value) -> String {
    let Some(p) = r.get("pattern").filter(|p| p.is_object()) else { return String::new() };
    let num = |k: &str| p.get(k).and_then(Value::as_i64).unwrap_or(0);
    let kind = text(p, "type");
    let days: Vec<&str> = p
        .get("daysOfWeek")
        .and_then(Value::as_array)
        .map(|l| l.iter().filter_map(|d| DAYS.iter().find(|(_, n)| d.as_str().is_some_and(|d| d.eq_ignore_ascii_case(n))).map(|(c, _)| *c)).collect())
        .unwrap_or_default();
    let mut out = match kind.as_str() {
        "daily" => "FREQ=DAILY".to_string(),
        "weekly" => "FREQ=WEEKLY".to_string(),
        "absoluteMonthly" | "relativeMonthly" => "FREQ=MONTHLY".to_string(),
        "absoluteYearly" | "relativeYearly" => "FREQ=YEARLY".to_string(),
        _ => return String::new(),
    };
    if num("interval") > 1 {
        out.push_str(&format!(";INTERVAL={}", num("interval")));
    }
    if kind.ends_with("Yearly") && num("month") > 0 {
        out.push_str(&format!(";BYMONTH={}", num("month")));
    }
    if kind.starts_with("absolute") && num("dayOfMonth") > 0 {
        out.push_str(&format!(";BYMONTHDAY={}", num("dayOfMonth")));
    }
    if !days.is_empty() && kind != "daily" {
        if kind.starts_with("relative") {
            let index = text(p, "index");
            let n = INDEXES.iter().find(|(_, name)| *name == index).map(|(n, _)| *n).unwrap_or(1);
            if days.len() == 1 {
                out.push_str(&format!(";BYDAY={n}{}", days[0]));
            } else {
                out.push_str(&format!(";BYDAY={};BYSETPOS={n}", days.join(",")));
            }
        } else {
            out.push_str(&format!(";BYDAY={}", days.join(",")));
        }
    }
    let range = r.get("range").unwrap_or(&Value::Null);
    match text(range, "type").as_str() {
        "endDate" => out.push_str(&format!(";UNTIL={}", text(range, "endDate").replace('-', ""))),
        "numbered" => out.push_str(&format!(";COUNT={}", range.get("numberOfOccurrences").and_then(Value::as_i64).unwrap_or(1))),
        _ => {}
    }
    out
}

/// A series' repeat after the whole of it was moved by `days`: it starts that much later, and
/// what names a day moves along.
pub fn moved(recurrence: &Value, first: NaiveDate, days: i64) -> Value {
    let mut r = recurrence.clone();
    r["range"]["startDate"] = json!(day_text(first));
    if days == 0 {
        return r;
    }
    match text(&r["pattern"], "type").as_str() {
        "weekly" => {
            if let Some(l) = r["pattern"]["daysOfWeek"].as_array() {
                let next: Vec<&str> = l
                    .iter()
                    .filter_map(|d| DAYS.iter().position(|(_, n)| d.as_str().is_some_and(|d| d.eq_ignore_ascii_case(n))))
                    .map(|i| DAYS[(i as i64 + days).rem_euclid(7) as usize].1)
                    .collect();
                r["pattern"]["daysOfWeek"] = json!(next);
            }
        }
        "absoluteMonthly" => r["pattern"]["dayOfMonth"] = json!(first.day()),
        "absoluteYearly" => {
            r["pattern"]["dayOfMonth"] = json!(first.day());
            r["pattern"]["month"] = json!(first.month());
        }
        kind @ ("relativeMonthly" | "relativeYearly") => {
            let week = (first.day() as i32 - 1) / 7 + 1;
            r["pattern"]["index"] = json!(INDEXES.iter().find(|(n, _)| *n == week).map(|(_, n)| *n).unwrap_or("last"));
            r["pattern"]["daysOfWeek"] = json!([DAYS[first.weekday().num_days_from_monday() as usize].1]);
            if kind == "relativeYearly" {
                r["pattern"]["month"] = json!(first.month());
            }
        }
        _ => {}
    }
    r
}

// MARK: - Events

/// The start and end of an event, in seconds since 1970; a whole day from its own midnight here.
pub fn span(v: &Value) -> Option<(i64, i64)> {
    let all_day = flag(v, "isAllDay");
    let at = |k: &str| wall(v.get(k)).map(|(w, z)| instant(w, if all_day { Zone::Floating } else { z }));
    Some((at("start")?, at("end")?))
}

fn safe(s: &str) -> String {
    crate::ical::escape(s)
}

fn answer(response: &str) -> &'static str {
    match response {
        "accepted" | "organizer" => "ACCEPTED",
        "tentativelyAccepted" => "TENTATIVE",
        "declined" => "DECLINED",
        _ => "NEEDS-ACTION",
    }
}

/// One event (or one occurrence) as an iCalendar file. `me` is the mailbox's address: Graph
/// keeps its owner's answer apart from the list of the people asked.
pub fn event_ics(v: &Value, me: &str) -> Option<String> {
    let id = text(v, "id");
    let all_day = flag(v, "isAllDay");
    let (start, start_zone) = wall(v.get("start"))?;
    let (end, end_zone) = wall(v.get("end"))?;
    let mut out = vec!["BEGIN:VCALENDAR".to_string(), "VERSION:2.0".into(), "PRODID:-//gryonixMail//Graph//EN".into(), "BEGIN:VEVENT".into()];
    let uid = text(v, "iCalUId");
    out.push(format!("UID:{}", safe(if uid.is_empty() { &id } else { &uid })));
    if all_day {
        out.push(format!("DTSTART;VALUE=DATE:{}", start.format("%Y%m%d")));
        out.push(format!("DTEND;VALUE=DATE:{}", end.format("%Y%m%d")));
    } else {
        let (a, b) = (instant(start, start_zone), instant(end, end_zone));
        match zone_named(&text(v, "originalStartTimeZone")).filter(|z| z.name() != "UTC") {
            Some(z) => {
                out.push(format!("DTSTART;TZID={}:{}", z.name(), wall_in(a, Zone::Named(z)).format("%Y%m%dT%H%M%S")));
                out.push(format!("DTEND;TZID={}:{}", z.name(), wall_in(b, Zone::Named(z)).format("%Y%m%dT%H%M%S")));
            }
            None => {
                out.push(format!("DTSTART:{}Z", wall_in(a, Zone::Utc).format("%Y%m%dT%H%M%S")));
                out.push(format!("DTEND:{}Z", wall_in(b, Zone::Utc).format("%Y%m%dT%H%M%S")));
            }
        }
    }
    out.push(format!("SUMMARY:{}", safe(&text(v, "subject"))));
    let place = v.pointer("/location/displayName").and_then(Value::as_str).unwrap_or("");
    if !place.is_empty() {
        out.push(format!("LOCATION:{}", safe(place)));
    }
    let notes = body_text(v);
    if !notes.is_empty() {
        out.push(format!("DESCRIPTION:{}", safe(&notes)));
    }
    if let Some(join) = v.pointer("/onlineMeeting/joinUrl").and_then(Value::as_str).filter(|u| !u.is_empty()) {
        out.push(format!("URL:{}", join.replace(['\r', '\n'], "")));
    }
    if matches!(text(v, "showAs").as_str(), "free" | "workingElsewhere") {
        out.push("TRANSP:TRANSPARENT".into());
    }
    if matches!(text(v, "sensitivity").as_str(), "private" | "confidential" | "personal") {
        out.push("CLASS:PRIVATE".into());
    }
    if flag(v, "isCancelled") {
        out.push("STATUS:CANCELLED".into());
    }
    let asked = v.get("attendees").and_then(Value::as_array).cloned().unwrap_or_default();
    let mine = v.pointer("/responseStatus/response").and_then(Value::as_str).unwrap_or("none");
    let guest = !flag(v, "isOrganizer") && !matches!(mine, "none" | "organizer");
    if !asked.is_empty() || guest {
        let person = |p: &Value| (text(&p["emailAddress"], "name").replace(['"', '\r', '\n'], ""), text(&p["emailAddress"], "address").replace(['\r', '\n'], ""));
        let (name, address) = person(v.get("organizer").unwrap_or(&Value::Null));
        if !address.is_empty() {
            out.push(format!("ORGANIZER;CN=\"{name}\":mailto:{address}"));
        }
        let mut listed = false;
        for a in &asked {
            let (name, address) = person(a);
            let own = address.eq_ignore_ascii_case(me);
            listed |= own;
            let status = answer(if own && guest { mine } else { a.pointer("/status/response").and_then(Value::as_str).unwrap_or("") });
            let role = if text(a, "type") == "optional" { "OPT-PARTICIPANT" } else { "REQ-PARTICIPANT" };
            out.push(format!("ATTENDEE;CN=\"{name}\";ROLE={role};PARTSTAT={status}:mailto:{address}"));
        }
        // Asked through a group or another of their addresses: the answer is still theirs to give.
        if guest && !listed {
            out.push(format!("ATTENDEE;PARTSTAT={}:mailto:{me}", answer(mine)));
        }
    }
    if flag(v, "isReminderOn") {
        let m = v.get("reminderMinutesBeforeStart").and_then(Value::as_i64).unwrap_or(0).max(0);
        out.extend(["BEGIN:VALARM".to_string(), "ACTION:DISPLAY".into(), "DESCRIPTION:Reminder".into(), format!("TRIGGER:-PT{m}M"), "END:VALARM".into()]);
    }
    if text(v, "type") != "singleInstance" && !text(v, "type").is_empty() {
        out.push("X-GM-REPEAT:1".into());
    }
    out.extend(["END:VEVENT".to_string(), "END:VCALENDAR".into()]);
    Some(out.join("\r\n") + "\r\n")
}

fn event_file(v: &Value, me: &str) -> Option<Resource> {
    Some(Resource { href: v.get("id")?.as_str()?.to_string(), etag: String::new(), ics: event_ics(v, me)? })
}

/// Start, end and "whole day", which Graph wants together.
pub fn put_times(m: &mut Map<String, Value>, start: i64, end: i64, all_day: bool, tz: Option<Tz>) {
    m.insert("isAllDay".into(), json!(all_day));
    m.insert("start".into(), moment(start, all_day, tz));
    // At least one day: 25 hours on is the next date, whatever the clocks do.
    m.insert("end".into(), moment(if all_day { end.max(start + 90_000) } else { end.max(start) }, all_day, tz));
}

// MARK: - Tasks

/// A task as an edit of a `VTODO`. To Do keeps a due day without a time and an alert with one:
/// an alert on that day (or with no day set) is the reminder's moment.
fn task_edit(v: &Value) -> TodoEdit {
    // A due day is written as a midnight somewhere: that of UTC, or the person's own said in UTC.
    let due_day = wall(v.get("dueDateTime")).map(|(w, z)| {
        if w.time() == chrono::NaiveTime::MIN { w.date() } else { wall_in(instant(w, z), Zone::Floating).date() }
    });
    let rings = Some(v).filter(|v| flag(v, "isReminderOn")).and_then(|v| wall(v.get("reminderDateTime"))).map(|(w, z)| instant(w, z));
    let midnight = |d: NaiveDate| instant(d.and_time(chrono::NaiveTime::MIN), Zone::Floating);
    let (due, due_all_day, alarm_minutes) = match (due_day, rings) {
        (None, None) => (None, false, None),
        (Some(d), None) => (Some(midnight(d)), true, None),
        (None, Some(r)) => (Some(r), false, Some(0)),
        (Some(d), Some(r)) if wall_in(r, Zone::Floating).date() == d => (Some(r), false, Some(0)),
        (Some(d), Some(r)) => (Some(midnight(d)), true, Some((midnight(d) - r) / 60).filter(|m| *m >= 0)),
    };
    TodoEdit {
        title: text(v, "title"),
        notes: body_text(v),
        due,
        due_all_day,
        completed: text(v, "status") == "completed",
        completed_at: wall(v.get("completedDateTime")).map(|(w, z)| instant(w, z)).unwrap_or(0),
        created_at: parse_rfc3339(&text(v, "createdDateTime")),
        priority: match text(v, "importance").as_str() {
            "high" => 1,
            "low" => 9,
            _ => 0,
        },
        rrule: rule_of(v.get("recurrence").unwrap_or(&Value::Null)),
        tags: v.get("categories").and_then(Value::as_array).map(|l| l.iter().filter_map(|c| c.as_str().map(str::to_string)).collect()).unwrap_or_default(),
        alarm_minutes,
        ..Default::default()
    }
}

/// The task and, after it, its steps as sub-tasks.
fn task_files(v: &Value) -> Vec<Resource> {
    let id = text(v, "id");
    if id.is_empty() {
        return Vec::new();
    }
    let mut out = vec![Resource { href: id.clone(), etag: String::new(), ics: todo::new_todo(&id, &task_edit(v)) }];
    for s in v.get("checklistItems").and_then(Value::as_array).cloned().unwrap_or_default() {
        out.push(step_file(&id, &s));
    }
    out
}

fn step_file(task: &str, s: &Value) -> Resource {
    let id = text(s, "id");
    let edit = TodoEdit {
        title: text(s, "displayName"),
        completed: flag(s, "isChecked"),
        completed_at: parse_rfc3339(&text(s, "checkedDateTime")),
        created_at: parse_rfc3339(&text(s, "createdDateTime")),
        parent: task.to_string(),
        ..Default::default()
    };
    Resource { href: format!("{task}{STEP}{id}"), etag: String::new(), ics: todo::new_todo(&id, &edit) }
}

/// What of `e` differs from `old`, as Graph's fields. A new task is compared with an empty one.
fn task_changes(e: &TodoEdit, old: &TodoEdit) -> Result<Map<String, Value>, MailError> {
    if e.place.is_some() && e.place != old.place {
        return Err(protocol("Microsoft To Do has no alerts at a place"));
    }
    if e.flagged && !old.flagged {
        return Err(protocol("Microsoft To Do has no flags; use the priority"));
    }
    if !e.assignee.is_empty() && e.assignee != old.assignee {
        return Err(protocol("Microsoft To Do does not let this app give a reminder to someone"));
    }
    let mut m = Map::new();
    if e.title != old.title {
        m.insert("title".into(), json!(e.title));
    }
    // There is no field for a link: it goes under the notes.
    let link = e.url.trim();
    let notes = if link.is_empty() || link == old.url.trim() || e.notes.contains(link) {
        e.notes.clone()
    } else {
        format!("{}\n{link}", e.notes).trim().to_string()
    };
    if notes != old.notes {
        m.insert("body".into(), json!({ "content": notes, "contentType": "text" }));
    }
    let importance = |p: u8| match p {
        1..=4 => "high",
        6..=9 => "low",
        _ => "normal",
    };
    if importance(e.priority) != importance(old.priority) {
        m.insert("importance".into(), json!(importance(e.priority)));
    }
    if e.tags != old.tags {
        m.insert("categories".into(), json!(e.tags));
    }
    if e.completed != old.completed {
        m.insert("status".into(), json!(if e.completed { "completed" } else { "notStarted" }));
        if e.completed && e.completed_at > 0 {
            m.insert("completedDateTime".into(), moment(e.completed_at, false, None));
        }
    }
    let zone = if e.due_all_day { Zone::Floating } else { e.tz.map(Zone::Named).unwrap_or(Zone::Floating) };
    let day = e.due.map(|d| wall_in(d, zone).date());
    let whole_day = |d: Option<i64>| d.map(|d| wall_in(d, Zone::Floating).date());
    let due_changed = e.due_all_day != old.due_all_day || if e.due_all_day { whole_day(e.due) != whole_day(old.due) } else { e.due != old.due };
    if due_changed {
        m.insert("dueDateTime".into(), day.map(|d| json!({ "dateTime": format!("{}T00:00:00", day_text(d)), "timeZone": "UTC" })).unwrap_or(Value::Null));
    }
    if due_changed || e.alarm_minutes != old.alarm_minutes {
        match (e.due, e.alarm_minutes) {
            (Some(due), Some(before)) => {
                m.insert("isReminderOn".into(), json!(true));
                m.insert("reminderDateTime".into(), moment(due - before.max(0) * 60, false, None));
            }
            _ => {
                m.insert("isReminderOn".into(), json!(false));
            }
        }
    }
    if e.rrule.trim() != old.rrule.trim() || (due_changed && !e.rrule.trim().is_empty()) {
        let repeat = match (e.rrule.trim(), day) {
            ("", _) => Value::Null,
            (_, None) => return Err(protocol("a repeating reminder needs a day")),
            (rule, Some(d)) => recurrence_of(rule, d)?,
        };
        m.insert("recurrence".into(), repeat);
    }
    Ok(m)
}

// MARK: - The requests

impl Client {
    /// One question to Graph: the status and the JSON of the answer. A server that asks for
    /// patience is given it, twice.
    pub(crate) async fn ask(&self, method: reqwest::Method, path: &str, body: Option<&Value>) -> Result<(u16, Value), MailError> {
        let url = if path.starts_with("http") { path.to_string() } else { format!("{}{}", self.base, path) };
        // The next page's address comes from the server; the token goes nowhere but there.
        let origin = |u: &str| reqwest::Url::parse(u).map(|u| u.origin()).ok();
        if origin(&url) != origin(&self.base) {
            return Err(protocol("Microsoft answered with an address somewhere else"));
        }
        let mut tries = 0;
        loop {
            let mut req = self
                .http
                .request(method.clone(), &url)
                .header("Authorization", &self.auth)
                .header("Prefer", "outlook.timezone=\"UTC\", outlook.body-content-type=\"text\"")
                .timeout(Duration::from_secs(60));
            if let Some(b) = body {
                req = req.json(b);
            } else if method == reqwest::Method::POST {
                req = req.header("Content-Length", "0");
            }
            let resp = req.send().await.map_err(MailError::network)?;
            let status = resp.status().as_u16();
            if matches!(status, 429 | 503 | 504) && tries < 2 {
                tries += 1;
                let wait = resp.headers().get("retry-after").and_then(|v| v.to_str().ok()).and_then(|v| v.parse::<u64>().ok()).unwrap_or(2);
                tokio::time::sleep(Duration::from_secs(wait.clamp(1, 10))).await;
                continue;
            }
            let text = resp.text().await.map_err(MailError::network)?;
            return Ok((status, serde_json::from_str(&text).unwrap_or(Value::Null)));
        }
    }

    pub(crate) fn failed(status: u16, v: &Value) -> MailError {
        let why = v.pointer("/error/message").and_then(Value::as_str).unwrap_or("");
        let message = format!("Microsoft: {} {why}", status).trim().to_string();
        match status {
            401 | 403 => MailError::Auth { message },
            404 => MailError::NotFound { what: message },
            429 | 500..=599 => MailError::Network { message },
            _ => MailError::Protocol { message },
        }
    }

    pub(crate) async fn call(&self, method: reqwest::Method, path: &str, body: Option<&Value>) -> Result<Value, MailError> {
        let (status, v) = self.ask(method, path, body).await?;
        if (200..300).contains(&status) { Ok(v) } else { Err(Self::failed(status, &v)) }
    }

    /// Every page of a list. `None`: this mailbox has no such thing, or the person did not allow it.
    pub(crate) async fn pages(&self, path: String) -> Result<Option<Vec<Value>>, MailError> {
        let mut out = Vec::new();
        let mut next = Some(path);
        while let Some(p) = next.take() {
            let (status, v) = self.ask(reqwest::Method::GET, &p, None).await?;
            match status {
                200..=299 => {}
                403 | 404 if out.is_empty() => return Ok(None),
                _ => return Err(Self::failed(status, &v)),
            }
            out.extend(list(&v));
            next = v.get("@odata.nextLink").and_then(Value::as_str).map(str::to_string);
        }
        Ok(Some(out))
    }

    /// The mailbox's calendars, then its To Do lists.
    pub async fn calendars_and_lists(&self) -> Result<Vec<RemoteCalendar>, MailError> {
        let (calendars, lists) = tokio::try_join!(self.pages("/me/calendars?$top=100".into()), self.pages("/me/todo/lists?$top=100".into()))?;
        if calendars.is_none() && lists.is_none() {
            return Err(MailError::Auth { message: "Microsoft does not allow the calendar and the tasks of this mailbox".into() });
        }
        let mut out = Vec::new();
        let mut add = |v: &Value, name: &str, events: bool, read_only: bool| {
            let id = text(v, "id");
            if !id.is_empty() {
                out.push(RemoteCalendar {
                    url: id.clone(),
                    id,
                    name: text(v, name),
                    color: text(v, "hexColor").to_uppercase(),
                    read_only,
                    ctag: String::new(),
                    sync_token: String::new(),
                    order: 0,
                    events,
                    todos: !events,
                });
            }
        };
        let mut calendars = calendars.unwrap_or_default();
        calendars.sort_by_key(|c| !flag(c, "isDefaultCalendar"));
        for c in &calendars {
            add(c, "name", true, !c.get("canEdit").and_then(Value::as_bool).unwrap_or(true));
        }
        let mut lists = lists.unwrap_or_default();
        // Flagged letters are mail, and are shown there.
        lists.retain(|l| text(l, "wellknownListName") != "flaggedEmails");
        lists.sort_by_key(|l| text(l, "wellknownListName") != "defaultList");
        for l in &lists {
            add(l, "displayName", false, false);
        }
        Ok(out)
    }

    pub async fn events(&self, calendar: &str, from: i64, to: i64, me: &str) -> Result<Vec<Resource>, MailError> {
        let iso = |t: i64| wall_in(t, Zone::Utc).format("%Y-%m-%dT%H:%M:%SZ").to_string();
        let mut out: Vec<Resource> = Vec::new();
        let mut a = from;
        while a < to {
            let b = (a + VIEW_SPAN).min(to);
            let path = format!(
                "/me/calendars/{}/calendarView?startDateTime={}&endDateTime={}&$top=200&$select={EVENT_FIELDS}",
                escape(calendar),
                iso(a),
                iso(b)
            );
            let page = self.pages(path).await?.ok_or_else(|| MailError::NotFound { what: "calendar".into() })?;
            out.extend(page.iter().filter_map(|v| event_file(v, me)));
            a = b;
        }
        Ok(out)
    }

    pub async fn event(&self, id: &str) -> Result<Value, MailError> {
        self.call(reqwest::Method::GET, &format!("/me/events/{}?$select={EVENT_FIELDS}", escape(id)), None).await
    }

    /// The series an occurrence belongs to; none for an event that does not repeat.
    pub async fn series(&self, id: &str) -> Result<Option<Value>, MailError> {
        let v = self.event(id).await?;
        if text(&v, "type") == "seriesMaster" {
            return Ok(Some(v));
        }
        match text(&v, "seriesMasterId") {
            m if m.is_empty() => Ok(None),
            m => Ok(Some(self.event(&m).await?)),
        }
    }

    pub async fn create_event(&self, calendar: &str, body: Map<String, Value>) -> Result<Value, MailError> {
        self.call(reqwest::Method::POST, &format!("/me/calendars/{}/events", escape(calendar)), Some(&Value::Object(body))).await
    }

    pub async fn change_event(&self, id: &str, body: Map<String, Value>) -> Result<Value, MailError> {
        self.call(reqwest::Method::PATCH, &format!("/me/events/{}", escape(id)), Some(&Value::Object(body))).await
    }

    /// `accept`, `tentativelyAccept` or `decline`; Microsoft writes to the organiser.
    pub async fn answer_event(&self, id: &str, how: &str, comment: &str) -> Result<(), MailError> {
        self.call(reqwest::Method::POST, &format!("/me/events/{}/{how}", escape(id)), Some(&json!({ "comment": comment, "sendResponse": true }))).await?;
        Ok(())
    }

    /// Removing what is already gone is not an error.
    async fn remove(&self, path: &str) -> Result<(), MailError> {
        match self.call(reqwest::Method::DELETE, path, None).await {
            Ok(_) | Err(MailError::NotFound { .. }) => Ok(()),
            Err(e) => Err(e),
        }
    }

    pub async fn remove_event(&self, id: &str) -> Result<(), MailError> {
        self.remove(&format!("/me/events/{}", escape(id))).await
    }

    /// A new calendar, or a new list of tasks. Returns its id.
    pub async fn make_list(&self, name: &str, todos: bool) -> Result<String, MailError> {
        let (path, field) = if todos { ("/me/todo/lists", "displayName") } else { ("/me/calendars", "name") };
        let v = self.call(reqwest::Method::POST, path, Some(&json!({ field: name }))).await?;
        Ok(text(&v, "id"))
    }

    pub async fn rename_calendar(&self, id: &str, name: &str) -> Result<(), MailError> {
        self.call(reqwest::Method::PATCH, &format!("/me/calendars/{}", escape(id)), Some(&json!({ "name": name }))).await?;
        Ok(())
    }

    pub async fn remove_list(&self, id: &str, todos: bool) -> Result<(), MailError> {
        self.remove(&format!("{}/{}", if todos { "/me/todo/lists" } else { "/me/calendars" }, escape(id))).await
    }

    pub async fn tasks(&self, list: &str) -> Result<Vec<Resource>, MailError> {
        let path = format!("/me/todo/lists/{}/tasks?$top=100", escape(list));
        let all = match self.pages(format!("{path}&$expand=checklistItems")).await {
            // A server that does not give the steps along still gives the tasks.
            Err(MailError::Protocol { .. }) => self.pages(path).await?,
            other => other?,
        };
        Ok(all.ok_or_else(|| MailError::NotFound { what: "list".into() })?.iter().flat_map(task_files).collect())
    }

    fn task_path(list: &str, href: &str) -> String {
        let base = format!("/me/todo/lists/{}/tasks", escape(list));
        match href.split_once(STEP) {
            Some((task, step)) => format!("{base}/{}/checklistItems/{}", escape(task), escape(step)),
            None => format!("{base}/{}", escape(href)),
        }
    }

    pub async fn create_task(&self, list: &str, e: &TodoEdit) -> Result<Resource, MailError> {
        if !e.parent.is_empty() {
            let path = format!("{}/checklistItems", Self::task_path(list, &e.parent));
            let v = self.call(reqwest::Method::POST, &path, Some(&json!({ "displayName": e.title, "isChecked": e.completed }))).await?;
            return Ok(step_file(&e.parent, &v));
        }
        let mut body = task_changes(e, &TodoEdit::default())?;
        body.entry("title").or_insert(json!(""));
        let v = self.call(reqwest::Method::POST, &format!("/me/todo/lists/{}/tasks", escape(list)), Some(&Value::Object(body))).await?;
        task_files(&v).into_iter().next().ok_or_else(|| protocol("Microsoft sent no task back"))
    }

    pub async fn change_task(&self, list: &str, href: &str, e: &TodoEdit, old: &TodoEdit) -> Result<Resource, MailError> {
        if e.parent != old.parent {
            return Err(protocol("Microsoft To Do cannot turn a task into a step of another"));
        }
        let path = Self::task_path(list, href);
        if let Some((task, _)) = href.split_once(STEP) {
            let v = self.call(reqwest::Method::PATCH, &path, Some(&json!({ "displayName": e.title, "isChecked": e.completed }))).await?;
            return Ok(step_file(task, &v));
        }
        let body = task_changes(e, old)?;
        let method = if body.is_empty() { reqwest::Method::GET } else { reqwest::Method::PATCH };
        let v = self.call(method, &path, Some(&Value::Object(body)).filter(|b| b.as_object().is_some_and(|m| !m.is_empty()))).await?;
        task_files(&v).into_iter().next().ok_or_else(|| protocol("Microsoft sent no task back"))
    }

    pub async fn remove_task(&self, list: &str, href: &str) -> Result<(), MailError> {
        self.remove(&Self::task_path(list, href)).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repeats_go_to_microsoft_and_back() {
        let tue = NaiveDate::from_ymd_opt(2026, 12, 22).unwrap();
        for rule in [
            "FREQ=DAILY",
            "FREQ=DAILY;INTERVAL=3;COUNT=5",
            "FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH;UNTIL=20270301",
            "FREQ=MONTHLY;BYMONTHDAY=22",
            "FREQ=MONTHLY;BYDAY=-1FR",
            "FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1",
            "FREQ=YEARLY;BYMONTH=12;BYMONTHDAY=22",
            "FREQ=YEARLY;BYMONTH=12;BYDAY=4TU",
        ] {
            assert_eq!(rule_of(&recurrence_of(rule, tue).unwrap()), rule);
        }
        for refused in ["FREQ=HOURLY", "FREQ=MONTHLY;BYDAY=MO", "FREQ=MONTHLY;BYMONTHDAY=1,15", "FREQ=YEARLY;BYWEEKNO=3"] {
            assert!(recurrence_of(refused, tue).is_err(), "{refused}");
        }
    }

    #[test]
    fn a_moved_series_moves_the_days_it_names() {
        let tue = NaiveDate::from_ymd_opt(2026, 12, 22).unwrap();
        let r = recurrence_of("FREQ=WEEKLY;BYDAY=TU,SU", tue).unwrap();
        let next = moved(&r, tue.succ_opt().unwrap(), 1);
        assert_eq!(rule_of(&next), "FREQ=WEEKLY;BYDAY=WE,MO");
        assert_eq!(next["range"]["startDate"], "2026-12-23");
    }

    #[test]
    fn an_html_note_is_read_as_text() {
        let v = json!({ "body": { "contentType": "html", "content": "<div>One &amp; two</div><p>Three<br>four</p>" } });
        let t = body_text(&v);
        assert!(t.starts_with("One & two") && t.contains("Three") && t.ends_with("four") && !t.contains('<'), "{t}");
    }
}
