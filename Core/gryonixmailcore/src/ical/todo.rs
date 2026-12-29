//! Reminders as calendar files: one `VTODO` with its alarm, repeat rule, tags
//! and parent. Reads what Apple's Reminders, Radicale, Nextcloud and the like
//! write, and writes the same back, keeping every line it does not know.

use super::*;

/// One reminder as the file says it is.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Vtodo {
    pub uid: String,
    pub summary: String,
    pub description: String,
    pub url: String,
    pub completed: bool,
    pub completed_unix: i64,
    pub due: Option<Dt>,
    pub start: Option<Dt>,
    /// RFC 5545: 0 none, 1 high, 5 medium, 9 low.
    pub priority: u8,
    pub rrule: String,
    pub tags: Vec<String>,
    /// The uid of the reminder this one is a sub-task of.
    pub parent: String,
    pub flagged: bool,
    /// Minutes before the due time the alarm goes off; `None`: no alarm.
    pub alarm_minutes: Option<i64>,
    /// When it was made (`CREATED`); 0 when the file does not say.
    pub created_unix: i64,
    /// Apple's hand-made order in its list (`X-APPLE-SORT-ORDER`); 0: none.
    pub sort_order: i64,
    /// An alarm that goes off on arriving at a place or leaving it.
    pub place: Option<TodoPlace>,
    /// The person of a shared list it is given to (`X-GRYONIX-ASSIGNEE`): their address and name.
    pub assignee: String,
    pub assignee_name: String,
}

/// Where a reminder goes off, as Apple's Reminders writes it in an alarm:
/// `X-APPLE-PROXIMITY` and `X-APPLE-STRUCTURED-LOCATION`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct TodoPlace {
    pub title: String,
    pub latitude: f64,
    pub longitude: f64,
    /// Metres around the place.
    pub radius: f64,
    /// On leaving it, not on arriving.
    pub leaving: bool,
}

/// The place of an alarm, when it is one.
fn place_of(alarm: &[Line]) -> Option<TodoPlace> {
    let proximity = alarm.iter().find(|l| l.name == "X-APPLE-PROXIMITY")?.value.trim().to_ascii_uppercase();
    if proximity != "ARRIVE" && proximity != "DEPART" {
        return None;
    }
    let loc = alarm.iter().find(|l| l.name == "X-APPLE-STRUCTURED-LOCATION")?;
    let geo = loc.value.trim();
    let geo = geo.strip_prefix("geo:").or_else(|| geo.strip_prefix("GEO:")).unwrap_or(geo);
    let mut parts = geo.split([',', ';']);
    let latitude: f64 = parts.next()?.trim().parse().ok()?;
    let longitude: f64 = parts.next()?.trim().parse().ok()?;
    Some(TodoPlace {
        title: loc.param("X-TITLE").map(unescape).unwrap_or_default(),
        latitude,
        longitude,
        radius: loc.param("X-APPLE-RADIUS").and_then(|r| r.trim().parse().ok()).unwrap_or(100.0),
        leaving: proximity == "DEPART",
    })
}

fn todo_ranges(lines: &[String]) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut open: Option<usize> = None;
    for (i, l) in lines.iter().enumerate() {
        let upper = l.trim().to_ascii_uppercase();
        if upper == "BEGIN:VTODO" && open.is_none() {
            open = Some(i);
        } else if upper == "END:VTODO" {
            if let Some(s) = open.take() {
                out.push((s, i));
            }
        }
    }
    out
}

fn read_todo(lines: &[String], zones: &Zones) -> Vtodo {
    let mut t = Vtodo::default();
    let top = top_level(lines);
    let mut trigger: Option<Line> = None;
    let mut alarm: Option<Vec<Line>> = None;
    for (raw, is_top) in lines.iter().zip(top.iter()) {
        let upper = raw.trim().to_ascii_uppercase();
        if upper == "BEGIN:VALARM" {
            alarm = Some(Vec::new());
            continue;
        }
        if upper == "END:VALARM" {
            // A place alarm carries a dummy trigger in the past: it is not a time alarm.
            if let Some(a) = alarm.take() {
                if let Some(p) = place_of(&a) {
                    if t.place.is_none() {
                        t.place = Some(p);
                    }
                } else if trigger.is_none() {
                    trigger = a.into_iter().find(|l| l.name == "TRIGGER");
                }
            }
            continue;
        }
        if let Some(a) = alarm.as_mut() {
            if let Some(l) = parse_line(raw) {
                a.push(l);
            }
            continue;
        }
        if !*is_top {
            continue;
        }
        let Some(line) = parse_line(raw) else { continue };
        match line.name.as_str() {
            "UID" => t.uid = line.value.trim().to_string(),
            "SUMMARY" => t.summary = unescape(&line.value),
            "DESCRIPTION" => t.description = unescape(&line.value),
            "URL" => t.url = line.value.trim().to_string(),
            "STATUS" => {
                if line.value.trim().eq_ignore_ascii_case("COMPLETED") {
                    t.completed = true;
                }
            }
            "COMPLETED" => {
                t.completed = true;
                t.completed_unix = parse_dt(&line, zones).map(|d| d.unix()).unwrap_or(0);
            }
            "PERCENT-COMPLETE" => {
                if line.value.trim() == "100" {
                    t.completed = true;
                }
            }
            "DUE" => t.due = parse_dt(&line, zones),
            "DTSTART" => t.start = parse_dt(&line, zones),
            "PRIORITY" => t.priority = line.value.trim().parse().unwrap_or(0),
            "RRULE" => t.rrule = line.value.trim().to_string(),
            "CATEGORIES" => {
                for tag in line.value.split(',') {
                    let tag = unescape(tag).trim().to_string();
                    if !tag.is_empty() && !t.tags.contains(&tag) {
                        t.tags.push(tag);
                    }
                }
            }
            "RELATED-TO" => {
                // A sub-task names its parent; a link of another kind is not one.
                let kind = line.param("RELTYPE").unwrap_or("PARENT");
                if kind.eq_ignore_ascii_case("PARENT") {
                    t.parent = line.value.trim().to_string();
                }
            }
            "X-GRYONIX-FLAGGED" => t.flagged = line.value.trim() == "1",
            "X-GRYONIX-ASSIGNEE" => {
                let v = line.value.trim();
                t.assignee = v.strip_prefix("mailto:").or_else(|| v.strip_prefix("MAILTO:")).unwrap_or(v).to_string();
                t.assignee_name = line.param("CN").map(|n| n.trim_matches('"').to_string()).unwrap_or_default();
            }
            "CREATED" => t.created_unix = parse_dt(&line, zones).map(|d| d.unix()).unwrap_or(0),
            "X-APPLE-SORT-ORDER" => t.sort_order = line.value.trim().parse().unwrap_or(0),
            _ => {}
        }
    }
    if let Some(tr) = trigger {
        let absolute = tr.param("VALUE").is_some_and(|v| v.eq_ignore_ascii_case("DATE-TIME"));
        if absolute {
            if let (Some(at), Some(due)) = (parse_dt(&tr, zones), t.due.or(t.start)) {
                t.alarm_minutes = Some(((due.unix() - at.unix()) / 60).max(0));
            }
        } else if let Some(secs) = parse_duration(&tr.value) {
            t.alarm_minutes = Some((-secs / 60).max(0));
        }
    }
    t
}

/// Every `VTODO` of a calendar file.
pub fn parse_todos(text: &str) -> Vec<Vtodo> {
    let lines = unfold(text);
    let zones = Zones::of(&lines);
    todo_ranges(&lines).into_iter().map(|(s, e)| read_todo(&lines[s..=e], &zones)).collect()
}

/// What an edit says a reminder now is. All of it: the editor holds the whole reminder.
#[derive(Debug, Clone, Default)]
pub struct TodoEdit {
    pub title: String,
    pub notes: String,
    pub url: String,
    /// Due moment; for a whole-day due, any moment of that day.
    pub due: Option<i64>,
    pub due_all_day: bool,
    pub tz: Option<Tz>,
    pub completed: bool,
    pub completed_at: i64,
    /// When a new one was made; 0: now. A file that exists keeps what it says.
    pub created_at: i64,
    pub priority: u8,
    pub rrule: String,
    pub tags: Vec<String>,
    pub parent: String,
    pub flagged: bool,
    pub alarm_minutes: Option<i64>,
    pub sort_order: i64,
    pub place: Option<TodoPlace>,
    pub assignee: String,
    pub assignee_name: String,
}

const REPLACED: &[&str] = &[
    "SUMMARY", "DESCRIPTION", "URL", "DUE", "PRIORITY", "RRULE", "CATEGORIES", "RELATED-TO", "X-GRYONIX-FLAGGED", "STATUS",
    "COMPLETED", "PERCENT-COMPLETE", "LAST-MODIFIED", "DTSTAMP", "X-APPLE-SORT-ORDER", "X-GRYONIX-ASSIGNEE",
];

fn drop_alarms(todo: &mut Vec<String>) {
    let mut depth = 0;
    todo.retain(|l| {
        let upper = l.trim().to_ascii_uppercase();
        if upper == "BEGIN:VALARM" {
            depth += 1;
            return false;
        }
        if upper == "END:VALARM" {
            depth -= 1;
            return false;
        }
        depth == 0
    });
}

fn apply_todo(todo: &mut Vec<String>, e: &TodoEdit) {
    remove_props(todo, REPLACED);
    drop_alarms(todo);
    let now = stamp_now();
    let mut add = vec![format!("DTSTAMP:{now}"), format!("LAST-MODIFIED:{now}"), format!("SUMMARY:{}", escape(&e.title))];
    if !e.notes.is_empty() {
        add.push(format!("DESCRIPTION:{}", escape(&e.notes)));
    }
    if !e.url.trim().is_empty() {
        add.push(format!("URL:{}", e.url.trim().replace(['\r', '\n'], "")));
    }
    if let Some(due) = e.due {
        let zone = if e.due_all_day { Zone::Floating } else { e.tz.map(Zone::Named).unwrap_or(Zone::Utc) };
        add.push(dt_property("DUE", zone, e.due_all_day, due));
    }
    if e.priority > 0 {
        add.push(format!("PRIORITY:{}", e.priority.min(9)));
    }
    if !e.rrule.trim().is_empty() {
        add.push(format!("RRULE:{}", e.rrule.trim()));
    }
    if !e.tags.is_empty() {
        add.push(format!("CATEGORIES:{}", e.tags.iter().map(|t| escape(t)).collect::<Vec<_>>().join(",")));
    }
    if !e.parent.is_empty() {
        add.push(format!("RELATED-TO;RELTYPE=PARENT:{}", e.parent.replace(['\r', '\n'], "")));
    }
    if e.flagged {
        add.push("X-GRYONIX-FLAGGED:1".to_string());
    }
    let who = e.assignee.trim().replace(['\r', '\n'], "");
    if !who.is_empty() {
        let name = e.assignee_name.replace(['\r', '\n', '"'], "");
        if name.trim().is_empty() {
            add.push(format!("X-GRYONIX-ASSIGNEE:mailto:{who}"));
        } else {
            add.push(format!("X-GRYONIX-ASSIGNEE;CN=\"{}\":mailto:{who}", name.trim()));
        }
    }
    if e.completed {
        add.push("STATUS:COMPLETED".into());
        add.push(format!("COMPLETED:{}", wall_text(wall_in(if e.completed_at > 0 { e.completed_at } else { Utc::now().timestamp() }, Zone::Utc)) + "Z"));
        add.push("PERCENT-COMPLETE:100".into());
    } else {
        add.push("STATUS:NEEDS-ACTION".into());
    }
    if let (Some(minutes), Some(_)) = (e.alarm_minutes, e.due) {
        add.push("BEGIN:VALARM".into());
        add.push("ACTION:DISPLAY".into());
        add.push("DESCRIPTION:Reminder".into());
        add.push(if minutes <= 0 { "TRIGGER:PT0S".to_string() } else { format!("TRIGGER:-PT{minutes}M") });
        add.push("END:VALARM".into());
    }
    if e.sort_order != 0 {
        add.push(format!("X-APPLE-SORT-ORDER:{}", e.sort_order));
    }
    if let Some(p) = &e.place {
        let mut loc = String::from("X-APPLE-STRUCTURED-LOCATION;VALUE=URI");
        if !p.title.trim().is_empty() {
            loc.push(';');
            loc.push_str(&param_text("X-TITLE", &p.title.replace(['\r', '\n'], " ")));
        }
        loc.push_str(&format!(";X-APPLE-RADIUS={}:geo:{},{}", p.radius.max(1.0).round() as i64, p.latitude, p.longitude));
        add.push("BEGIN:VALARM".into());
        add.push("ACTION:DISPLAY".into());
        add.push("DESCRIPTION:Reminder".into());
        add.push("TRIGGER;VALUE=DATE-TIME:19760401T005545Z".into());
        add.push(format!("X-APPLE-PROXIMITY:{}", if p.leaving { "DEPART" } else { "ARRIVE" }));
        add.push(loc);
        add.push("END:VALARM".into());
    }
    push_props(todo, add);
}

/// A new reminder file.
pub fn new_todo(uid: &str, e: &TodoEdit) -> String {
    let mut todo = vec![
        "BEGIN:VTODO".to_string(),
        format!("UID:{}", uid.replace(['\r', '\n'], "")),
        format!("CREATED:{}", if e.created_at > 0 { wall_text(wall_in(e.created_at, Zone::Utc)) + "Z" } else { stamp_now() }),
        "END:VTODO".to_string(),
    ];
    apply_todo(&mut todo, e);
    let mut lines = vec!["BEGIN:VCALENDAR".to_string(), "VERSION:2.0".into(), "PRODID:-//gryonixMail//EN".into(), "CALSCALE:GREGORIAN".into()];
    lines.extend(todo);
    lines.push("END:VCALENDAR".into());
    render(&lines)
}

/// Change the reminder of a file; every other line stays as it was.
pub fn edit_todo(ics: &str, e: &TodoEdit) -> Result<String, String> {
    let lines = unfold(ics);
    let (start, end) = todo_ranges(&lines).into_iter().next().ok_or_else(|| "the file has no reminder".to_string())?;
    let mut todo: Vec<String> = lines[start..=end].to_vec();
    apply_todo(&mut todo, e);
    let mut out: Vec<String> = lines[..start].to_vec();
    out.extend(todo);
    out.extend(lines[end + 1..].iter().cloned());
    Ok(render(&out))
}

/// The next due moment of a repeating reminder after `due`: what completing it moves it to.
pub fn next_due(due: i64, all_day: bool, tz: Option<Tz>, rrule: &str) -> Option<i64> {
    let zone = if all_day { Zone::Floating } else { tz.map(Zone::Named).unwrap_or(Zone::Utc) };
    let end = due + if all_day { 86400 } else { 3600 };
    let ics = format!(
        "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:x\r\n{}\r\n{}\r\nRRULE:{}\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n",
        dt_property("DTSTART", zone, all_day, due),
        dt_property("DTEND", zone, all_day, end),
        rrule.trim()
    );
    let events = parse_events(&ics);
    expand(&events, due + 1, due + 6 * 366 * 86400).into_iter().map(|i| i.start).filter(|s| *s > due).min()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn edit() -> TodoEdit {
        TodoEdit {
            title: "Buy milk, eggs".into(),
            notes: "Two litres\nand a dozen".into(),
            due: Some(1_800_000_000),
            tz: Some("Europe/Berlin".parse().unwrap()),
            priority: 1,
            tags: vec!["home".into(), "shop".into()],
            flagged: true,
            alarm_minutes: Some(15),
            ..Default::default()
        }
    }

    #[test]
    fn the_person_a_reminder_is_given_to_is_kept() {
        let e = TodoEdit { title: "Bins".into(), assignee: "anna@example.com".into(), assignee_name: "Anna K".into(), ..Default::default() };
        let t = parse_todos(&new_todo("u3@x", &e)).remove(0);
        assert_eq!((t.assignee.as_str(), t.assignee_name.as_str()), ("anna@example.com", "Anna K"));
        let mut cleared = e.clone();
        cleared.assignee.clear();
        let again = parse_todos(&edit_todo(&new_todo("u3@x", &e), &cleared).unwrap()).remove(0);
        assert!(again.assignee.is_empty());
    }

    #[test]
    fn a_reminder_written_is_read_back_as_it_was() {
        let ics = new_todo("u1@x", &edit());
        let t = parse_todos(&ics).remove(0);
        assert_eq!(t.uid, "u1@x");
        assert_eq!(t.summary, "Buy milk, eggs");
        assert_eq!(t.description, "Two litres\nand a dozen");
        assert_eq!(t.due.unwrap().unix(), 1_800_000_000);
        assert_eq!((t.priority, t.flagged, t.alarm_minutes, t.completed), (1, true, Some(15), false));
        assert_eq!(t.tags, ["home", "shop"]);
    }

    #[test]
    fn editing_keeps_other_lines_and_completing_marks_it() {
        let mut ics = new_todo("u1@x", &edit());
        ics = ics.replace("END:VTODO", "X-APPLE-OTHER:42\r\nEND:VTODO");
        let mut e = edit();
        e.completed = true;
        e.completed_at = 1_800_000_500;
        e.alarm_minutes = None;
        let out = edit_todo(&ics, &e).unwrap();
        assert!(out.contains("X-APPLE-OTHER:42"));
        assert!(!out.contains("VALARM"));
        let t = parse_todos(&out).remove(0);
        assert!(t.completed);
        assert_eq!(t.completed_unix, 1_800_000_500);
        assert_eq!(t.alarm_minutes, None);
    }

    #[test]
    fn a_whole_day_due_and_a_sub_task_are_kept() {
        let mut e = edit();
        e.due_all_day = true;
        e.parent = "parent@x".into();
        e.rrule = "FREQ=WEEKLY".into();
        let t = parse_todos(&new_todo("u2@x", &e)).remove(0);
        assert!(t.due.unwrap().all_day);
        assert_eq!(t.parent, "parent@x");
        assert_eq!(t.rrule, "FREQ=WEEKLY");
    }

    #[test]
    fn a_repeating_reminder_moves_to_its_next_turn() {
        let tz: Tz = "Europe/Berlin".parse().unwrap();
        let next = next_due(1_800_000_000, false, Some(tz), "FREQ=DAILY").unwrap();
        assert_eq!(next - 1_800_000_000, 86400);
        let week = next_due(1_800_000_000, false, Some(tz), "FREQ=WEEKLY;INTERVAL=2").unwrap();
        assert_eq!(week - 1_800_000_000, 14 * 86400);
        assert_eq!(next_due(1_800_000_000, false, Some(tz), "FREQ=DAILY;COUNT=1"), None);
    }

    #[test]
    fn a_place_alarm_is_written_and_read_as_apple_does() {
        let mut e = edit();
        e.alarm_minutes = None;
        e.sort_order = 7;
        e.place = Some(TodoPlace { title: "Home; office".into(), latitude: 52.52, longitude: 13.405, radius: 150.0, leaving: true });
        let ics = new_todo("p@x", &e);
        assert!(ics.contains("X-APPLE-PROXIMITY:DEPART"));
        let t = parse_todos(&ics).remove(0);
        assert_eq!(t.alarm_minutes, None);
        assert_eq!(t.sort_order, 7);
        assert!(t.created_unix > 0);
        let p = t.place.unwrap();
        assert_eq!((p.title.as_str(), p.latitude, p.longitude, p.radius, p.leaving), ("Home; office", 52.52, 13.405, 150.0, true));
    }

    #[test]
    fn apple_location_alarm_next_to_a_time_alarm() {
        let ics = "BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:a\r\nSUMMARY:Milk\r\nDUE:20271001T090000Z\r\nBEGIN:VALARM\r\nTRIGGER;VALUE=DATE-TIME:19760401T005545Z\r\nX-APPLE-PROXIMITY:ARRIVE\r\nX-APPLE-STRUCTURED-LOCATION;VALUE=URI;X-APPLE-RADIUS=70;X-TITLE=Shop:geo:48.1,11.5\r\nACTION:DISPLAY\r\nEND:VALARM\r\nBEGIN:VALARM\r\nTRIGGER:-PT10M\r\nACTION:DISPLAY\r\nEND:VALARM\r\nEND:VTODO\r\nEND:VCALENDAR\r\n";
        let t = parse_todos(ics).remove(0);
        assert_eq!(t.alarm_minutes, Some(10));
        let p = t.place.unwrap();
        assert_eq!((p.title.as_str(), p.radius, p.leaving), ("Shop", 70.0, false));
    }

    #[test]
    fn apple_style_alarm_and_status_are_read() {
        let ics = "BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:a\r\nSUMMARY:Call\r\nDUE;TZID=Europe/Berlin:20271001T090000\r\nSTATUS:COMPLETED\r\nBEGIN:VALARM\r\nTRIGGER;RELATED=START:-PT1H\r\nACTION:DISPLAY\r\nEND:VALARM\r\nEND:VTODO\r\nEND:VCALENDAR\r\n";
        let t = parse_todos(ics).remove(0);
        assert!(t.completed);
        assert_eq!(t.alarm_minutes, Some(60));
    }
}
