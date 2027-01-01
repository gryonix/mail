//! iCalendar (RFC 5545), as much of it as showing and writing events needs:
//! `VEVENT`s with their times (UTC, a time zone, floating, or a whole day),
//! text, the common repeat rules (expanded here, because a cache that keeps the
//! master event can answer any month offline), exceptions (`EXDATE`) and
//! changed single occurrences (`RECURRENCE-ID`).
//!
//! Reading never fails: a line or a component this does not understand is
//! skipped, never an error, because a calendar is full of other people's
//! software. Writing never rebuilds an event it did not make: an edit patches
//! the lines it owns (title, time, place, notes, link, repeat) and leaves
//! everything else — alarms, attendees, `X-` properties, time zone
//! definitions — exactly as the server had it.

use std::collections::HashMap;

use chrono::{DateTime, Datelike, Duration, Local, LocalResult, NaiveDate, NaiveDateTime, NaiveTime, TimeZone, Utc, Weekday};
use chrono_tz::Tz;

pub mod todo;

// MARK: - Times

/// Where a wall-clock time is.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Zone {
    Utc,
    Named(Tz),
    /// No zone given: the time on the person's own clock.
    Floating,
}

/// A date or a date and time, as written in the file.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Dt {
    pub wall: NaiveDateTime,
    pub zone: Zone,
    pub all_day: bool,
}

/// The instant a wall-clock time is in `tz`. A time that happens twice (the
/// clocks go back) is the first of them; one that never happens (the clocks go
/// forward) is read with the offset from before the gap, as RFC 5545 says.
fn resolve<Z: TimeZone>(tz: &Z, wall: NaiveDateTime) -> i64 {
    match tz.from_local_datetime(&wall) {
        LocalResult::Single(d) => d.timestamp(),
        LocalResult::Ambiguous(first, _) => first.timestamp(),
        LocalResult::None => wall
            .checked_add_signed(Duration::hours(1))
            .and_then(|later| tz.from_local_datetime(&later).earliest())
            .map(|d| d.timestamp())
            .unwrap_or_else(|| wall.and_utc().timestamp()),
    }
}

/// The widest range of seconds chrono can hold dates for.
const REACH: i64 = 8_000_000_000_000;

/// The wall-clock time of an instant, in `zone`.
pub fn wall_in(unix: i64, zone: Zone) -> NaiveDateTime {
    let utc = DateTime::<Utc>::from_timestamp(unix.clamp(-REACH, REACH), 0).unwrap_or_default();
    match zone {
        Zone::Utc => utc.naive_utc(),
        Zone::Named(tz) => utc.with_timezone(&tz).naive_local(),
        Zone::Floating => utc.with_timezone(&Local).naive_local(),
    }
}

/// An instant for a wall-clock time in `zone`.
pub fn instant(wall: NaiveDateTime, zone: Zone) -> i64 {
    match zone {
        Zone::Utc => wall.and_utc().timestamp(),
        Zone::Named(tz) => resolve(&tz, wall),
        Zone::Floating => resolve(&Local, wall),
    }
}

impl Dt {
    /// Seconds since 1970. A whole day, or a time with no zone, is on the
    /// person's own clock: the start of that day where they are.
    pub fn unix(&self) -> i64 {
        if self.all_day {
            return instant(self.wall, Zone::Floating);
        }
        instant(self.wall, self.zone)
    }

    pub fn date(&self) -> NaiveDate {
        self.wall.date()
    }

    fn with_wall(self, wall: NaiveDateTime) -> Self {
        Self { wall, ..self }
    }
}

/// A zone by any name an event can carry: IANA's, Windows', or a bare distance from UTC. The last is
/// what Apple calls the zone of an event whose sender only gave an offset (`GMT+0200`).
pub(crate) fn zone_by_name(name: &str) -> Option<Tz> {
    let name = name.trim();
    name.parse().ok().or_else(|| windows_zone(name)).or_else(|| offset_zone(name))
}

fn offset_zone(name: &str) -> Option<Tz> {
    let rest = name.strip_prefix("GMT").or_else(|| name.strip_prefix("UTC"))?;
    let west = match rest.chars().next()? {
        '+' => false,
        '-' => true,
        _ => return None,
    };
    let digits: String = rest[1..].chars().filter(|c| *c != ':').collect();
    if digits.is_empty() || digits.len() > 4 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let (hours, minutes) = if digits.len() <= 2 { (digits.as_str(), "0") } else { digits.split_at(digits.len() - 2) };
    let (hours, minutes): (u32, u32) = (hours.parse().ok()?, minutes.parse().ok()?);
    // `Etc/GMT-2` is two hours EAST of Greenwich: the sign is turned round there.
    let whole = if hours == 0 { "Etc/GMT".to_string() } else { format!("Etc/GMT{}{hours}", if west { '+' } else { '-' }) };
    match (west, hours, minutes) {
        (_, _, 0) => whole.parse().ok(),
        // The offsets between the hours have no zone of that kind: a place that keeps to them all year.
        (false, 3, 30) => Some(Tz::Asia__Tehran),
        (false, 4, 30) => Some(Tz::Asia__Kabul),
        (false, 5, 30) => Some(Tz::Asia__Kolkata),
        (false, 5, 45) => Some(Tz::Asia__Kathmandu),
        (false, 6, 30) => Some(Tz::Asia__Yangon),
        (false, 8, 45) => Some(Tz::Australia__Eucla),
        (false, 9, 30) => Some(Tz::Australia__Darwin),
        (true, 9, 30) => Some(Tz::Pacific__Marquesas),
        _ => None,
    }
}

/// Windows zone names (Outlook writes these) and the IANA zones they stand for.
pub(crate) fn windows_zone(name: &str) -> Option<Tz> {
    let iana = match name {
        "UTC" => "UTC",
        "GMT Standard Time" => "Europe/London",
        "Greenwich Standard Time" => "Atlantic/Reykjavik",
        "W. Europe Standard Time" => "Europe/Berlin",
        "Central Europe Standard Time" => "Europe/Budapest",
        "Central European Standard Time" => "Europe/Warsaw",
        "Romance Standard Time" => "Europe/Paris",
        "E. Europe Standard Time" => "Europe/Chisinau",
        "FLE Standard Time" => "Europe/Kiev",
        "GTB Standard Time" => "Europe/Bucharest",
        "Russian Standard Time" => "Europe/Moscow",
        "Belarus Standard Time" => "Europe/Minsk",
        "Turkey Standard Time" => "Europe/Istanbul",
        "Israel Standard Time" => "Asia/Jerusalem",
        "Egypt Standard Time" => "Africa/Cairo",
        "South Africa Standard Time" => "Africa/Johannesburg",
        "Arabian Standard Time" => "Asia/Dubai",
        "Ekaterinburg Standard Time" => "Asia/Yekaterinburg",
        "Pakistan Standard Time" => "Asia/Karachi",
        "India Standard Time" => "Asia/Kolkata",
        "SE Asia Standard Time" => "Asia/Bangkok",
        "China Standard Time" => "Asia/Shanghai",
        "Taipei Standard Time" => "Asia/Taipei",
        "Singapore Standard Time" => "Asia/Singapore",
        "Tokyo Standard Time" => "Asia/Tokyo",
        "Korea Standard Time" => "Asia/Seoul",
        "AUS Eastern Standard Time" => "Australia/Sydney",
        "New Zealand Standard Time" => "Pacific/Auckland",
        "Hawaiian Standard Time" => "Pacific/Honolulu",
        "Alaskan Standard Time" => "America/Anchorage",
        "Pacific Standard Time" => "America/Los_Angeles",
        "Mountain Standard Time" => "America/Denver",
        "Central Standard Time" => "America/Chicago",
        "Eastern Standard Time" => "America/New_York",
        "Atlantic Standard Time" => "America/Halifax",
        "E. South America Standard Time" => "America/Sao_Paulo",
        _ => return None,
    };
    iana.parse().ok()
}

/// The time zones a file defines for itself: `VTIMEZONE`s whose own name is not
/// an IANA one but which say where they are (`X-LIC-LOCATION`).
struct Zones(HashMap<String, Tz>);

impl Zones {
    fn of(lines: &[String]) -> Self {
        let mut map = HashMap::new();
        let mut inside = false;
        let mut id = String::new();
        for raw in lines {
            let Some(line) = parse_line(raw) else { continue };
            match (line.name.as_str(), line.value.to_ascii_uppercase().as_str()) {
                ("BEGIN", "VTIMEZONE") => {
                    inside = true;
                    id.clear();
                }
                ("END", "VTIMEZONE") => inside = false,
                ("TZID", _) if inside => id = line.value.trim().to_string(),
                ("X-LIC-LOCATION", _) if inside && !id.is_empty() => {
                    if let Ok(tz) = line.value.trim().parse::<Tz>() {
                        map.insert(id.clone(), tz);
                    }
                }
                _ => {}
            }
        }
        Self(map)
    }

    fn named(&self, tzid: &str) -> Zone {
        let tzid = tzid.trim();
        if tzid.eq_ignore_ascii_case("UTC") || tzid.eq_ignore_ascii_case("GMT") || tzid.eq_ignore_ascii_case("Z") {
            return Zone::Utc;
        }
        if let Some(tz) = self.0.get(tzid) {
            return Zone::Named(*tz);
        }
        if let Some(tz) = zone_by_name(tzid) {
            return Zone::Named(tz);
        }
        // Some programs write a path in front of the name:
        // `/mozilla.org/20070129_1/Europe/Berlin`.
        let parts: Vec<&str> = tzid.split('/').filter(|p| !p.is_empty()).collect();
        for skip in 1..parts.len() {
            if let Ok(tz) = parts[skip..].join("/").parse::<Tz>() {
                return Zone::Named(tz);
            }
        }
        // Not a zone anyone here knows: the person's own clock is the best guess.
        Zone::Floating
    }
}

// MARK: - Lines

/// One content line: name, parameters, value.
struct Line {
    name: String,
    params: Vec<(String, String)>,
    value: String,
}

impl Line {
    fn param(&self, name: &str) -> Option<&str> {
        self.params.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }
}

/// Lines with their folds (a line break followed by a space or tab) undone.
fn unfold(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for raw in text.replace("\r\n", "\n").replace('\r', "\n").split('\n') {
        if (raw.starts_with(' ') || raw.starts_with('\t')) && !out.is_empty() {
            out.last_mut().unwrap().push_str(&raw[1..]);
        } else if !raw.is_empty() {
            out.push(raw.to_string());
        }
    }
    out
}

/// Fold a line at 75 bytes, never inside a character, and end it with CRLF.
fn fold_into(out: &mut String, line: &str) {
    let mut rest = line;
    let mut limit = 75;
    while rest.len() > limit {
        let mut cut = limit;
        while !rest.is_char_boundary(cut) {
            cut -= 1;
        }
        out.push_str(&rest[..cut]);
        out.push_str("\r\n ");
        rest = &rest[cut..];
        // The space that starts the continuation counts as one of its bytes.
        limit = 74;
    }
    out.push_str(rest);
    out.push_str("\r\n");
}

fn render(lines: &[String]) -> String {
    let mut out = String::new();
    for l in lines {
        fold_into(&mut out, l);
    }
    out
}

/// The lines of a file, put together again where they were folded; and a file of such lines.
pub fn lines_of(ics: &str) -> Vec<String> {
    unfold(ics)
}
pub fn file_of(lines: &[String]) -> String {
    render(lines)
}

fn parse_line(line: &str) -> Option<Line> {
    // The first colon outside quotes ends the name and parameters.
    let mut in_quotes = false;
    let mut colon = None;
    for (i, c) in line.char_indices() {
        match c {
            '"' => in_quotes = !in_quotes,
            ':' if !in_quotes => {
                colon = Some(i);
                break;
            }
            _ => {}
        }
    }
    let colon = colon?;
    let (head, value) = (&line[..colon], &line[colon + 1..]);
    // Parameters are split on semicolons outside quotes as well.
    let mut parts: Vec<String> = vec![String::new()];
    let mut quoted = false;
    for c in head.chars() {
        match c {
            '"' => {
                quoted = !quoted;
                parts.last_mut().unwrap().push(c);
            }
            ';' if !quoted => parts.push(String::new()),
            _ => parts.last_mut().unwrap().push(c),
        }
    }
    let name = parts.remove(0).trim().to_ascii_uppercase();
    if name.is_empty() {
        return None;
    }
    let params = parts
        .iter()
        .filter_map(|p| p.split_once('='))
        .map(|(k, v)| (k.trim().to_ascii_uppercase(), v.trim().trim_matches('"').to_string()))
        .collect();
    Some(Line { name, params, value: value.to_string() })
}

/// TEXT values: `\n`, `\,`, `\;` and `\\`.
fn unescape(v: &str) -> String {
    let mut out = String::with_capacity(v.len());
    let mut chars = v.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('n') | Some('N') => out.push('\n'),
                Some(other) => out.push(other),
                None => {}
            }
        } else {
            out.push(c);
        }
    }
    out
}

pub(crate) fn escape(v: &str) -> String {
    v.replace('\\', "\\\\")
        .replace(';', "\\;")
        .replace(',', "\\,")
        .replace("\r\n", "\\n")
        .replace(['\n', '\r'], "\\n")
}

fn parse_dt(line: &Line, zones: &Zones) -> Option<Dt> {
    let v = line.value.trim();
    let all_day = line.param("VALUE").is_some_and(|x| x.eq_ignore_ascii_case("DATE")) || (v.len() == 8 && !v.contains('T'));
    if all_day {
        let d = NaiveDate::parse_from_str(v.get(..8)?, "%Y%m%d").ok()?;
        return Some(Dt { wall: d.and_time(NaiveTime::MIN), zone: Zone::Floating, all_day: true });
    }
    let utc = v.ends_with('Z') || v.ends_with('z');
    let body = v.trim_end_matches(['Z', 'z']);
    let wall = NaiveDateTime::parse_from_str(body, "%Y%m%dT%H%M%S")
        .or_else(|_| NaiveDateTime::parse_from_str(body, "%Y%m%dT%H%M"))
        .ok()?;
    let zone = if utc {
        Zone::Utc
    } else if let Some(tzid) = line.param("TZID") {
        zones.named(tzid)
    } else {
        Zone::Floating
    };
    Some(Dt { wall, zone, all_day: false })
}

fn parse_duration(v: &str) -> Option<i64> {
    let v = v.trim();
    let (neg, v) = match v.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, v.strip_prefix('+').unwrap_or(v)),
    };
    let v = v.strip_prefix('P')?;
    let mut secs = 0i64;
    let mut num = String::new();
    let mut in_time = false;
    for c in v.chars() {
        match c {
            'T' => in_time = true,
            '0'..='9' => num.push(c),
            'W' => {
                secs += num.parse::<i64>().ok()? * 7 * 86400;
                num.clear();
            }
            'D' => {
                secs += num.parse::<i64>().ok()? * 86400;
                num.clear();
            }
            'H' if in_time => {
                secs += num.parse::<i64>().ok()? * 3600;
                num.clear();
            }
            'M' if in_time => {
                secs += num.parse::<i64>().ok()? * 60;
                num.clear();
            }
            'S' if in_time => {
                secs += num.parse::<i64>().ok()?;
                num.clear();
            }
            _ => return None,
        }
    }
    Some(if neg { -secs } else { secs })
}

// MARK: - Reading events

/// What a calendar file says about one event.
#[derive(Debug, Clone, Default)]
pub struct Vevent {
    pub uid: String,
    pub summary: String,
    pub description: String,
    pub location: String,
    pub url: String,
    pub organizer: String,
    pub status: String,
    pub sequence: i32,
    pub start: Option<Dt>,
    pub end: Option<Dt>,
    /// Seconds, when the event has a length instead of an end.
    pub duration: Option<i64>,
    pub rrule: Option<String>,
    pub exdates: Vec<Dt>,
    pub rdates: Vec<Dt>,
    pub recurrence_id: Option<Dt>,
    /// Minutes before the start the first alert goes off; `None` for no alert
    /// (or one that is not a plain "so long before the start").
    pub alarm_minutes: Option<i64>,
    /// The second alert, read the same way.
    pub alarm2_minutes: Option<i64>,
    /// `CLASS:PRIVATE` or `CONFIDENTIAL`: others see only that the time is taken.
    pub private: bool,
    /// What the person wrote to the organiser with their answer (kept here only).
    pub my_comment: String,
    /// Minutes of travel before the start (`X-APPLE-TRAVEL-DURATION`).
    pub travel_minutes: i64,
    pub attachments: Vec<Attached>,
    /// The people asked to it (`ATTENDEE`).
    pub attendees: Vec<Invitee>,
    /// The organiser's address, without `mailto:`.
    pub organizer_email: String,
    /// `TRANSPARENT` when the event leaves the time free; else empty or `OPAQUE`.
    pub transp: String,
    /// It came as an invitation by mail, so a reply to it goes back by mail.
    pub reply_by_mail: bool,
    /// One of a series kept on an Exchange server (`X-GM-REPEAT`): saved and deleted by that server's series.
    pub ews_repeat: bool,
}

/// Someone asked to an event, as its `ATTENDEE` line names them.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Invitee {
    pub name: String,
    /// The address, without `mailto:`.
    pub email: String,
    /// `NEEDS-ACTION`, `ACCEPTED`, `DECLINED`, `TENTATIVE`, `DELEGATED`; empty when not said.
    pub status: String,
    /// `REQ-PARTICIPANT`, `OPT-PARTICIPANT`, `CHAIR`, `NON-PARTICIPANT`; empty when not said.
    pub role: String,
}

/// The address of a `mailto:` value.
fn address_of(value: &str) -> String {
    let v = value.trim();
    v.get(..7).filter(|p| p.eq_ignore_ascii_case("mailto:")).map(|_| &v[7..]).unwrap_or(v).trim().to_string()
}

/// A file an event carries.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Attached {
    pub name: String,
    pub mime: String,
    /// Bytes of an inline file; 0 for a link.
    pub size: u64,
}

/// A file to put on an event.
#[derive(Debug, Clone)]
pub struct Attach {
    pub name: String,
    pub mime: String,
    pub data: Vec<u8>,
}

/// Which lines of one event are its own: what is inside an alarm (which has a
/// `DESCRIPTION` and more of its own) is not the event's.
fn top_level(event: &[String]) -> Vec<bool> {
    let mut depth = 0usize;
    event
        .iter()
        .enumerate()
        .map(|(i, l)| {
            let upper = l.trim_start().to_ascii_uppercase();
            if upper.starts_with("BEGIN:") {
                if i > 0 {
                    depth += 1;
                }
                false
            } else if upper.starts_with("END:") {
                depth = depth.saturating_sub(1);
                false
            } else {
                depth == 0
            }
        })
        .collect()
}

fn read_event(lines: &[String], zones: &Zones) -> Vevent {
    let mut e = Vevent::default();
    let top = top_level(lines);
    for (raw, is_top) in lines.iter().zip(top) {
        if !is_top {
            continue;
        }
        let Some(line) = parse_line(raw) else { continue };
        match line.name.as_str() {
            "UID" => e.uid = line.value.trim().to_string(),
            "SUMMARY" => e.summary = unescape(&line.value),
            "DESCRIPTION" => e.description = unescape(&line.value),
            "LOCATION" => e.location = unescape(&line.value),
            "URL" => e.url = line.value.trim().to_string(),
            "STATUS" => e.status = line.value.trim().to_ascii_uppercase(),
            "SEQUENCE" => e.sequence = line.value.trim().parse().unwrap_or(0),
            "ORGANIZER" => {
                let address = address_of(&line.value);
                e.organizer = line.param("CN").filter(|c| !c.is_empty()).map(str::to_string).unwrap_or_else(|| address.clone());
                e.organizer_email = address;
            }
            "ATTENDEE" => e.attendees.push(Invitee {
                name: line.param("CN").unwrap_or("").to_string(),
                email: address_of(&line.value),
                status: line.param("PARTSTAT").unwrap_or("").to_ascii_uppercase(),
                role: line.param("ROLE").unwrap_or("").to_ascii_uppercase(),
            }),
            "TRANSP" => e.transp = line.value.trim().to_ascii_uppercase(),
            "CLASS" => e.private = !line.value.trim().is_empty() && !line.value.trim().eq_ignore_ascii_case("PUBLIC"),
            "X-GRYONIX-MY-COMMENT" => e.my_comment = unescape(&line.value),
            "X-GM-REPEAT" => e.ews_repeat = true,
            "X-GRYONIX-REPLY-BY-MAIL" => e.reply_by_mail = line.value.trim().eq_ignore_ascii_case("TRUE"),
            "DTSTART" => e.start = parse_dt(&line, zones),
            "DTEND" | "DUE" => e.end = parse_dt(&line, zones),
            "DURATION" => e.duration = parse_duration(&line.value),
            "RRULE" => e.rrule = Some(line.value.trim().to_string()),
            "EXDATE" | "RDATE" => {
                for part in line.value.split(',') {
                    // `RDATE;VALUE=PERIOD` carries a start/end pair: the start is what counts.
                    let part = part.split('/').next().unwrap_or(part);
                    let l = Line { name: line.name.clone(), params: line.params.clone(), value: part.to_string() };
                    if let Some(d) = parse_dt(&l, zones) {
                        if line.name == "EXDATE" {
                            e.exdates.push(d);
                        } else {
                            e.rdates.push(d);
                        }
                    }
                }
            }
            "RECURRENCE-ID" => e.recurrence_id = parse_dt(&line, zones),
            "X-APPLE-TRAVEL-DURATION" => e.travel_minutes = parse_duration(&line.value).map(|s| s / 60).unwrap_or(0).max(0),
            "ATTACH" => e.attachments.push(attached_of(&line)),
            _ => {}
        }
    }
    let mut alerts = alarms(lines).into_iter();
    e.alarm_minutes = alerts.next();
    e.alarm2_minutes = alerts.next();
    e
}

/// The name, type and size of a file an `ATTACH` line carries or points to.
fn attached_of(line: &Line) -> Attached {
    let inline = line.params.iter().any(|(k, v)| k == "ENCODING" && v.eq_ignore_ascii_case("BASE64"));
    let from_link = || {
        let v = line.value.trim();
        v.split(['?', '#']).next().unwrap_or(v).rsplit('/').next().unwrap_or(v).to_string()
    };
    let name = line
        .param("FILENAME")
        .or_else(|| line.param("X-LABEL"))
        .filter(|n| !n.is_empty())
        .map(str::to_string)
        .unwrap_or_else(from_link);
    let size = if inline {
        let n = line.value.trim().trim_end_matches('=').len() as u64;
        n * 3 / 4
    } else {
        0
    };
    Attached { name, mime: line.param("FMTTYPE").unwrap_or("").to_string(), size }
}

/// What an event's file is when it is opened: its bytes (kept in the event) or the link it points to.
#[derive(Debug, Clone, PartialEq)]
pub enum AttachmentBody {
    Inline { mime: String, data: Vec<u8> },
    Link(String),
}

/// The file named `name` on the first event of `ics` that has one by that name.
pub fn attachment_body(ics: &str, name: &str) -> Option<AttachmentBody> {
    use base64::Engine as _;
    let lines = unfold(ics);
    for (s, e) in event_ranges(&lines) {
        let event = &lines[s..=e];
        let top = top_level(event);
        for (l, is_top) in event.iter().zip(top) {
            if !is_top || property_name(l) != "ATTACH" {
                continue;
            }
            let Some(line) = parse_line(l) else { continue };
            if attached_of(&line).name != name {
                continue;
            }
            let inline = line.params.iter().any(|(k, v)| k == "ENCODING" && v.eq_ignore_ascii_case("BASE64"));
            if inline {
                let clean: String = line.value.chars().filter(|c| !c.is_whitespace()).collect();
                let data = base64::engine::general_purpose::STANDARD.decode(clean.as_bytes())
                    .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(clean.trim_end_matches('=').as_bytes()))
                    .ok()?;
                return Some(AttachmentBody::Inline { mime: line.param("FMTTYPE").unwrap_or("").to_string(), data });
            }
            return Some(AttachmentBody::Link(line.value.trim().to_string()));
        }
    }
    None
}

/// The alerts of an event that go off a set time before it starts, in minutes, in the file's order.
fn alarms(lines: &[String]) -> Vec<i64> {
    let mut out = Vec::new();
    let mut inside = false;
    for raw in lines {
        let upper = raw.trim().to_ascii_uppercase();
        if upper == "BEGIN:VALARM" {
            inside = true;
        } else if upper == "END:VALARM" {
            inside = false;
        } else if inside {
            if let Some(l) = parse_line(raw) {
                if l.name == "TRIGGER" && l.param("VALUE").map_or(true, |v| v.eq_ignore_ascii_case("DURATION")) && l.param("RELATED").map_or(true, |r| r.eq_ignore_ascii_case("START")) {
                    if let Some(secs) = parse_duration(&l.value) {
                        if secs <= 0 && !out.contains(&(-secs / 60)) {
                            out.push(-secs / 60);
                        }
                    }
                }
            }
        }
    }
    out
}

/// Where the top-level events of a file are: `(first line, last line)` of each.
fn event_ranges(lines: &[String]) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut open: Option<usize> = None;
    for (i, l) in lines.iter().enumerate() {
        let upper = l.trim().to_ascii_uppercase();
        if upper == "BEGIN:VEVENT" && open.is_none() {
            open = Some(i);
        } else if upper == "END:VEVENT" {
            if let Some(s) = open.take() {
                out.push((s, i));
            }
        }
    }
    out
}

/// Every `VEVENT` of a calendar file.
pub fn parse_events(text: &str) -> Vec<Vevent> {
    let lines = unfold(text);
    let zones = Zones::of(&lines);
    event_ranges(&lines).into_iter().map(|(s, e)| read_event(&lines[s..=e], &zones)).collect()
}

// MARK: - Occurrences

/// One occurrence as the app shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct Occurrence {
    pub start: i64,
    pub end: i64,
    pub all_day: bool,
}

fn touches(o: &Occurrence, from: i64, to: i64) -> bool {
    (o.end > from && o.start < to) || (o.start == o.end && o.start >= from && o.start < to)
}

impl Vevent {
    /// Whole days of an all-day event (at least one).
    fn days(&self) -> i64 {
        let Some(start) = self.start else { return 1 };
        if let Some(end) = self.end {
            return (end.date() - start.date()).num_days().max(1);
        }
        match self.duration {
            Some(d) => (d / 86400).max(1),
            None => 1,
        }
    }

    /// Length in seconds of a timed event.
    fn length(&self) -> i64 {
        let Some(start) = self.start else { return 0 };
        if let Some(end) = self.end {
            return (end.unix() - start.unix()).max(0);
        }
        self.duration.unwrap_or(0).max(0)
    }

    fn occurrence_at(&self, dt: Dt) -> Occurrence {
        let start = dt.unix();
        if dt.all_day {
            // The same number of days on the person's own clock, whatever the
            // clocks did in between.
            let last = dt.wall.checked_add_signed(Duration::days(self.days())).unwrap_or(dt.wall);
            return Occurrence { start, end: instant(last, Zone::Floating).max(start), all_day: true };
        }
        Occurrence { start, end: start + self.length(), all_day: false }
    }

    /// The first occurrence, wherever it is.
    pub fn first(&self) -> Option<Occurrence> {
        self.start.map(|s| self.occurrence_at(s))
    }

    /// The occurrences that touch `from..to` (seconds since 1970), with the
    /// event's own repeat rule, extra dates and exceptions applied. An event
    /// that repeats by a rule this does not know is shown once.
    pub fn occurrences(&self, from: i64, to: i64) -> Vec<Occurrence> {
        let Some(start) = self.start else { return Vec::new() };
        let excluded = |o: &Occurrence, wall: NaiveDateTime| {
            self.exdates.iter().any(|x| if x.all_day { x.date() == wall.date() } else { x.unix() == o.start })
        };
        let mut out = Vec::new();
        match self.rrule.as_deref().and_then(Rule::parse) {
            None => {
                let o = self.occurrence_at(start);
                if touches(&o, from, to) {
                    out.push(o);
                }
            }
            Some(rule) => {
                // Looking this far back finds an event that began before the
                // window and is still going; two days is the most a zone can shift.
                let back = if start.all_day { self.days().saturating_mul(86400) } else { self.length() }.saturating_add(2 * 86400);
                let lo = wall_in(from.saturating_sub(back), Zone::Utc);
                let hi = wall_in(to.saturating_add(2 * 86400), Zone::Utc);
                let until = rule.until.map(|u| until_wall(u, start));
                for wall in rule.walls(start.wall, lo, hi, until) {
                    let o = self.occurrence_at(start.with_wall(wall));
                    if touches(&o, from, to) && !excluded(&o, wall) {
                        out.push(o);
                    }
                }
            }
        }
        for extra in &self.rdates {
            let o = self.occurrence_at(*extra);
            if touches(&o, from, to) && !excluded(&o, extra.wall) && !out.contains(&o) {
                out.push(o);
            }
        }
        out.sort_by_key(|o| o.start);
        out
    }
}

/// An `UNTIL` as the last wall-clock moment, in the event's own zone, that may still occur.
fn until_wall(until: Dt, start: Dt) -> NaiveDateTime {
    if until.all_day {
        return until.wall.date().and_hms_opt(23, 59, 59).unwrap_or(until.wall);
    }
    if start.all_day {
        return wall_in(until.unix(), Zone::Utc).date().and_hms_opt(23, 59, 59).unwrap_or(until.wall);
    }
    match (until.zone, start.zone) {
        // Floating on one side: the moment is the same on the person's clock.
        (Zone::Floating, _) => until.wall,
        (_, zone) => wall_in(until.unix(), zone),
    }
}

/// One thing to draw: which event of the file it comes from, and when.
#[derive(Debug, Clone, PartialEq)]
pub struct Instance {
    /// Index into the slice given to [`expand`]: the event whose text it shows.
    pub event: usize,
    pub start: i64,
    pub end: i64,
    pub all_day: bool,
    /// Where this occurrence stood in its series before anyone moved it. `Some`
    /// for every occurrence of a repeating event, and for a single occurrence
    /// the server sent on its own; it is what "this one" means to an edit.
    pub recurrence: Option<i64>,
    /// Whether the event repeats.
    pub repeats: bool,
}

/// What to draw for `events` (the events of one file, or of several) in `from..to`:
/// repeats expanded, exceptions removed, changed occurrences in the place of
/// the ones they change.
pub fn expand(events: &[Vevent], from: i64, to: i64) -> Vec<Instance> {
    let mut groups: HashMap<&str, Vec<usize>> = HashMap::new();
    let mut loose: Vec<usize> = Vec::new();
    for (i, e) in events.iter().enumerate() {
        if e.uid.is_empty() {
            loose.push(i);
        } else {
            groups.entry(e.uid.as_str()).or_default().push(i);
        }
    }
    let mut out = Vec::new();
    let mut handle = |members: &[usize]| {
        let overrides: Vec<usize> = members.iter().copied().filter(|&i| events[i].recurrence_id.is_some()).collect();
        let moved: Vec<Dt> = overrides.iter().filter_map(|&i| events[i].recurrence_id).collect();
        for &i in members.iter().filter(|&&i| events[i].recurrence_id.is_none()) {
            let e = &events[i];
            let repeats = e.rrule.is_some() || !e.rdates.is_empty();
            for o in e.occurrences(from, to) {
                // The slot of an occurrence that was changed is the changed one's.
                if repeats && moved.iter().any(|r| same_slot(r, o.start)) {
                    continue;
                }
                out.push(Instance { event: i, start: o.start, end: o.end, all_day: o.all_day, recurrence: repeats.then_some(o.start), repeats });
            }
        }
        for &i in &overrides {
            let e = &events[i];
            // A cancelled occurrence is one that does not happen.
            if e.status == "CANCELLED" {
                continue;
            }
            if let Some(o) = e.first().filter(|o| touches(o, from, to)) {
                out.push(Instance {
                    event: i,
                    start: o.start,
                    end: o.end,
                    all_day: o.all_day,
                    recurrence: e.recurrence_id.map(|r| r.unix()),
                    repeats: true,
                });
            }
        }
    };
    let mut keys: Vec<&&str> = groups.keys().collect();
    keys.sort();
    for k in keys {
        handle(&groups[*k]);
    }
    for i in loose {
        handle(&[i]);
    }
    out.sort_by_key(|i| (i.start, i.end, i.event));
    out
}

/// The first start and the last end an event file can reach, for deciding
/// whether a window touches it at all. A rule that never ends reaches `i64::MAX`.
pub fn bounds(events: &[Vevent]) -> (i64, i64) {
    let mut first = i64::MAX;
    let mut last = i64::MIN;
    for e in events {
        let Some(o) = e.first() else { continue };
        first = first.min(o.start);
        last = last.max(o.end);
        if let Some(r) = e.rrule.as_deref() {
            let upper = r.to_ascii_uppercase();
            if !(upper.contains("COUNT=") || upper.contains("UNTIL=")) {
                last = i64::MAX;
            } else {
                // Bounded: look a long way out for the last one.
                let far = o.start.saturating_add(100 * 366 * 86400);
                if let Some(l) = e.occurrences(o.start - 1, far).last() {
                    last = last.max(l.end);
                }
            }
        }
        for r in &e.rdates {
            last = last.max(e.occurrence_at(*r).end);
        }
    }
    if first == i64::MAX {
        (0, 0)
    } else {
        (first, last)
    }
}

/// `FREQ` (lower case) and `INTERVAL` of a repeat rule, for the app to word.
pub fn rule_summary(rrule: &str) -> (String, u32) {
    let mut freq = String::new();
    let mut interval = 1;
    for part in rrule.split(';') {
        if let Some((k, v)) = part.split_once('=') {
            match k.trim().to_ascii_uppercase().as_str() {
                "FREQ" => freq = v.trim().to_ascii_lowercase(),
                "INTERVAL" => interval = v.trim().parse().unwrap_or(1).max(1),
                _ => {}
            }
        }
    }
    (freq, interval)
}

/// Whether the rule is one this expands itself.
pub fn rule_supported(rrule: &str) -> bool {
    Rule::parse(rrule).is_some()
}

// MARK: - Repeat rules

#[derive(Debug, Clone, Copy, PartialEq)]
enum Freq {
    Daily,
    Weekly,
    Monthly,
    Yearly,
}

#[derive(Debug, Clone)]
struct Rule {
    freq: Freq,
    interval: i64,
    count: Option<usize>,
    until: Option<Dt>,
    by_day: Vec<(Option<i32>, Weekday)>,
    by_month_day: Vec<i32>,
    by_month: Vec<u32>,
    by_set_pos: Vec<i32>,
    week_start: Weekday,
}

fn weekday(s: &str) -> Option<Weekday> {
    Some(match s {
        "MO" => Weekday::Mon,
        "TU" => Weekday::Tue,
        "WE" => Weekday::Wed,
        "TH" => Weekday::Thu,
        "FR" => Weekday::Fri,
        "SA" => Weekday::Sat,
        "SU" => Weekday::Sun,
        _ => return None,
    })
}

fn last_day(year: i32, month: u32) -> Option<NaiveDate> {
    let (y, m) = if month == 12 { (year + 1, 1) } else { (year, month + 1) };
    NaiveDate::from_ymd_opt(y, m, 1).map(|d| d - Duration::days(1))
}

/// The nth weekday of a month (`-1`: the last).
fn nth_weekday(year: i32, month: u32, n: i32, w: Weekday) -> Option<NaiveDate> {
    match n {
        0 => None,
        n if n > 0 => {
            let first = NaiveDate::from_ymd_opt(year, month, 1)?;
            let shift = (7 + w.num_days_from_monday() as i64 - first.weekday().num_days_from_monday() as i64) % 7;
            let d = first + Duration::days(shift + 7 * (n as i64 - 1));
            (d.month() == month).then_some(d)
        }
        n => {
            let last = last_day(year, month)?;
            let shift = (7 + last.weekday().num_days_from_monday() as i64 - w.num_days_from_monday() as i64) % 7;
            let d = last - Duration::days(shift + 7 * (-n as i64 - 1));
            (d.month() == month).then_some(d)
        }
    }
}

fn add_months(year: i32, month: u32, n: i64) -> (i32, u32) {
    let total = year as i64 * 12 + (month as i64 - 1) + n;
    (total.div_euclid(12) as i32, total.rem_euclid(12) as u32 + 1)
}

impl Rule {
    fn parse(text: &str) -> Option<Rule> {
        let mut rule = Rule {
            freq: Freq::Daily,
            interval: 1,
            count: None,
            until: None,
            by_day: vec![],
            by_month_day: vec![],
            by_month: vec![],
            by_set_pos: vec![],
            week_start: Weekday::Mon,
        };
        let mut has_freq = false;
        for part in text.split(';') {
            if part.trim().is_empty() {
                continue;
            }
            let (k, v) = part.split_once('=')?;
            match k.trim().to_ascii_uppercase().as_str() {
                "FREQ" => {
                    rule.freq = match v.trim().to_ascii_uppercase().as_str() {
                        "DAILY" => Freq::Daily,
                        "WEEKLY" => Freq::Weekly,
                        "MONTHLY" => Freq::Monthly,
                        "YEARLY" => Freq::Yearly,
                        // Hourly and finer repeats are not what a calendar view is for.
                        _ => return None,
                    };
                    has_freq = true;
                }
                "INTERVAL" => rule.interval = v.trim().parse::<i64>().ok()?.max(1),
                "COUNT" => rule.count = Some(v.trim().parse().ok()?),
                "UNTIL" => {
                    let l = Line { name: "UNTIL".into(), params: vec![], value: v.trim().to_string() };
                    rule.until = parse_dt(&l, &Zones(HashMap::new()));
                }
                "WKST" => rule.week_start = weekday(&v.trim().to_ascii_uppercase())?,
                "BYDAY" => {
                    for d in v.split(',') {
                        let d = d.trim().to_ascii_uppercase();
                        if d.len() < 2 || !d.is_char_boundary(d.len() - 2) {
                            continue;
                        }
                        let (num, name) = d.split_at(d.len() - 2);
                        // No more than a year has: a number without end would count past the last date there is.
                        let n = if num.is_empty() { None } else { Some(num.parse::<i32>().ok().filter(|n| (-53..=53).contains(n))?) };
                        rule.by_day.push((n, weekday(name)?));
                    }
                }
                "BYMONTHDAY" => rule.by_month_day = v.split(',').filter_map(|x| x.trim().parse().ok()).filter(|n| (-31..=31).contains(n)).collect(),
                "BYMONTH" => rule.by_month = v.split(',').filter_map(|x| x.trim().parse().ok()).filter(|n| (1..=12).contains(n)).collect(),
                "BYSETPOS" => rule.by_set_pos = v.split(',').filter_map(|x| x.trim().parse().ok()).filter(|n| (-366..=366).contains(n)).collect(),
                // Rules this does not understand are not guessed at.
                "BYYEARDAY" | "BYWEEKNO" | "BYHOUR" | "BYMINUTE" | "BYSECOND" => return None,
                _ => {}
            }
        }
        has_freq.then_some(rule)
    }

    /// The day period number `i` starts on (counted from the one holding the
    /// start), and the days of it the rule picks.
    fn period(&self, i: i64, start: NaiveDate) -> (NaiveDate, Vec<NaiveDate>) {
        let never = (NaiveDate::MAX, Vec::new());
        let step = i.saturating_mul(self.interval);
        // More days than from the first year to the last: beyond every calendar, and close to where dates end.
        if step > 3_700_000 {
            return never;
        }
        let mut dates: Vec<NaiveDate>;
        let period_start;
        match self.freq {
            Freq::Daily => {
                let Some(d) = Duration::try_days(step).and_then(|n| start.checked_add_signed(n)) else { return never };
                period_start = d;
                let ok = (self.by_month.is_empty() || self.by_month.contains(&d.month()))
                    && (self.by_day.is_empty() || self.by_day.iter().any(|(_, w)| *w == d.weekday()))
                    && (self.by_month_day.is_empty() || self.matches_month_day(d));
                dates = if ok { vec![d] } else { vec![] };
            }
            Freq::Weekly => {
                let back = (7 + start.weekday().num_days_from_monday() as i64 - self.week_start.num_days_from_monday() as i64) % 7;
                let Some(week) = Duration::try_weeks(step).and_then(|n| (start - Duration::days(back)).checked_add_signed(n)) else {
                    return never;
                };
                period_start = week;
                let days: Vec<Weekday> = if self.by_day.is_empty() { vec![start.weekday()] } else { self.by_day.iter().map(|(_, w)| *w).collect() };
                dates = days
                    .iter()
                    .map(|w| week + Duration::days((7 + w.num_days_from_monday() as i64 - self.week_start.num_days_from_monday() as i64) % 7))
                    .filter(|d| self.by_month.is_empty() || self.by_month.contains(&d.month()))
                    .collect();
            }
            Freq::Monthly => {
                let (y, m) = add_months(start.year(), start.month(), step);
                let Some(first) = NaiveDate::from_ymd_opt(y, m, 1) else { return never };
                period_start = first;
                dates = if self.by_month.is_empty() || self.by_month.contains(&m) { self.month_dates(y, m, start.day()) } else { vec![] };
            }
            Freq::Yearly => {
                let year = start.year() as i64 + step;
                let Some(first) = i32::try_from(year).ok().and_then(|y| NaiveDate::from_ymd_opt(y, 1, 1)) else { return never };
                period_start = first;
                let months: Vec<u32> = if self.by_month.is_empty() { vec![start.month()] } else { self.by_month.clone() };
                dates = months.into_iter().flat_map(|m| self.month_dates(first.year(), m, start.day())).collect();
            }
        }
        dates.sort();
        dates.dedup();
        (period_start, self.set_positions(dates))
    }

    fn matches_month_day(&self, d: NaiveDate) -> bool {
        let n = last_day(d.year(), d.month()).map(|l| l.day() as i32).unwrap_or(31);
        self.by_month_day.iter().any(|&md| if md > 0 { md == d.day() as i32 } else { n + md + 1 == d.day() as i32 })
    }

    /// The days of one month a rule picks: by day of the month, by weekday
    /// (`BYDAY=TU` is every Tuesday; `BYDAY=-1FR` the last Friday), or the
    /// day the event started on.
    fn month_dates(&self, year: i32, month: u32, start_day: u32) -> Vec<NaiveDate> {
        let mut out = Vec::new();
        let Some(last) = last_day(year, month) else { return out };
        let n = last.day();
        if !self.by_month_day.is_empty() {
            for &md in &self.by_month_day {
                let day = if md > 0 { md } else { n as i32 + md + 1 };
                if (1..=n as i32).contains(&day) {
                    out.extend(NaiveDate::from_ymd_opt(year, month, day as u32));
                }
            }
            if !self.by_day.is_empty() {
                out.retain(|d| self.by_day.iter().any(|(_, w)| *w == d.weekday()));
            }
        } else if !self.by_day.is_empty() {
            for (nth, w) in &self.by_day {
                match nth {
                    Some(k) => out.extend(nth_weekday(year, month, *k, *w)),
                    None => {
                        for day in 1..=n {
                            if let Some(d) = NaiveDate::from_ymd_opt(year, month, day) {
                                if d.weekday() == *w {
                                    out.push(d);
                                }
                            }
                        }
                    }
                }
            }
        } else if start_day <= n {
            out.extend(NaiveDate::from_ymd_opt(year, month, start_day));
        }
        out
    }

    /// `BYSETPOS`: of the days a period came to, only the nth (`-1`: the last).
    fn set_positions(&self, dates: Vec<NaiveDate>) -> Vec<NaiveDate> {
        if self.by_set_pos.is_empty() {
            return dates;
        }
        let n = dates.len() as i32;
        let mut picked: Vec<NaiveDate> = self
            .by_set_pos
            .iter()
            .filter_map(|&p| {
                let idx = if p > 0 { p - 1 } else { n + p };
                (idx >= 0 && idx < n).then(|| dates[idx as usize])
            })
            .collect();
        picked.sort();
        picked.dedup();
        picked
    }

    /// The first period to look at when nothing before `lo` is wanted. Only
    /// valid for a rule without `COUNT`, which has to be counted from the start.
    fn first_period(&self, start: NaiveDate, lo: NaiveDate) -> i64 {
        let between = match self.freq {
            Freq::Daily => (lo - start).num_days(),
            Freq::Weekly => (lo - start).num_days() / 7,
            Freq::Monthly => (lo.year() as i64 - start.year() as i64) * 12 + lo.month() as i64 - start.month() as i64,
            Freq::Yearly => lo.year() as i64 - start.year() as i64,
        };
        (between / self.interval - 1).max(0)
    }

    /// Wall-clock starts of the occurrences, from `first` (the event's own
    /// start) while the rule goes on, up to `limit`. Only those at or after `lo`
    /// are returned; the ones before it are counted but not kept.
    fn walls(&self, first: NaiveDateTime, lo: NaiveDateTime, limit: NaiveDateTime, until: Option<NaiveDateTime>) -> Vec<NaiveDateTime> {
        let start = first.date();
        let time = first.time();
        let mut i = if self.count.is_some() { 0 } else { self.first_period(start, lo.date()) };
        let mut seen = 0usize;
        let mut out = Vec::new();
        // A rule that picks nothing for many periods in a row (the 30th of
        // February) must still end.
        for _ in 0..400_000 {
            let (period_start, dates) = self.period(i, start);
            if period_start > limit.date() {
                break;
            }
            for d in dates {
                let wall = d.and_time(time);
                if wall < first {
                    continue;
                }
                if until.is_some_and(|u| wall > u) || wall > limit {
                    return out;
                }
                seen += 1;
                if self.count.is_some_and(|c| seen > c) {
                    return out;
                }
                if wall >= lo {
                    out.push(wall);
                }
            }
            i += 1;
        }
        out
    }
}

/// A rule with its `COUNT` and `UNTIL` replaced: how a series is cut short or
/// continued.
fn rule_with_end(rrule: &str, count: Option<usize>, until: Option<&str>) -> String {
    let mut parts: Vec<String> = rrule
        .split(';')
        .filter(|p| {
            let k = p.split('=').next().unwrap_or("").trim().to_ascii_uppercase();
            !p.trim().is_empty() && k != "COUNT" && k != "UNTIL"
        })
        .map(str::to_string)
        .collect();
    if let Some(c) = count {
        parts.push(format!("COUNT={c}"));
    }
    if let Some(u) = until {
        parts.push(format!("UNTIL={u}"));
    }
    parts.join(";")
}

// MARK: - Writing

/// How a repeat rule is changed by an edit.
#[derive(Debug, Clone, PartialEq)]
pub enum RruleChange {
    /// As it was (none, for a new event).
    Keep,
    /// The event no longer repeats.
    Clear,
    Set(String),
}

/// What an edit says an event now is. Everything it does not say stays as it was.
#[derive(Debug, Clone)]
pub struct Edit {
    pub title: String,
    pub location: String,
    pub notes: String,
    pub url: String,
    pub start: i64,
    /// For a whole-day event: the start of the day after the last one.
    pub end: i64,
    pub all_day: bool,
    /// The zone times are written in. `None`: that of the event, else UTC.
    pub tz: Option<Tz>,
    pub rrule: RruleChange,
    /// `None`: the alerts stay. `Some(-1)`: none. `Some(n)`: one, n minutes before the start.
    pub alarm_minutes: Option<i32>,
    /// The second alert, the same way.
    pub alarm2_minutes: Option<i32>,
    /// `None`: stays. `Some(true)`: `CLASS:PRIVATE`.
    pub private: Option<bool>,
    /// `None`: stays. `Some(0)`: none. `Some(n)`: n minutes of travel.
    pub travel_minutes: Option<i32>,
    pub attach_add: Vec<Attach>,
    /// Names of files to take off.
    pub attach_remove: Vec<String>,
    /// `None`: stays. `Some(true)`: the time is shown as free (`TRANSP:TRANSPARENT`), `Some(false)`: busy.
    pub shows_free: Option<bool>,
}

fn stamp_now() -> String {
    Utc::now().format("%Y%m%dT%H%M%SZ").to_string()
}

fn wall_text(w: NaiveDateTime) -> String {
    w.format("%Y%m%dT%H%M%S").to_string()
}

/// A date-time property, written the way `zone` asks.
fn dt_property(name: &str, zone: Zone, all_day: bool, unix: i64) -> String {
    if all_day {
        return format!("{name};VALUE=DATE:{}", wall_in(unix, Zone::Floating).format("%Y%m%d"));
    }
    match zone {
        Zone::Utc => format!("{name}:{}Z", wall_text(wall_in(unix, Zone::Utc))),
        Zone::Named(tz) => format!("{name};TZID={}:{}", tz.name(), wall_text(wall_in(unix, zone))),
        Zone::Floating => format!("{name}:{}", wall_text(wall_in(unix, Zone::Floating))),
    }
}

/// The lines for the start and the end of an event.
fn time_lines(e: &Edit, hint: Option<Tz>) -> Vec<String> {
    if e.all_day {
        let zone = e.tz.or(hint).map(Zone::Named).unwrap_or(Zone::Floating);
        let start = wall_in(e.start, zone);
        let end = wall_in(e.end.max(e.start), zone);
        // The end of a whole-day event is the day AFTER its last. A caller that
        // names the last moment of the last day instead is understood too.
        let mut end_date = if end.time() == NaiveTime::MIN { end.date() } else { end.date() + Duration::days(1) };
        if end_date <= start.date() {
            end_date = start.date() + Duration::days(1);
        }
        return vec![
            format!("DTSTART;VALUE=DATE:{}", start.date().format("%Y%m%d")),
            format!("DTEND;VALUE=DATE:{}", end_date.format("%Y%m%d")),
        ];
    }
    let zone = e.tz.or(hint).map(Zone::Named).unwrap_or(Zone::Utc);
    vec![dt_property("DTSTART", zone, false, e.start), dt_property("DTEND", zone, false, e.end.max(e.start))]
}

fn property_name(line: &str) -> String {
    line.split([':', ';']).next().unwrap_or("").trim().to_ascii_uppercase()
}

/// Take away the first-level properties called `names` (those in an alarm are not the event's).
fn remove_props(event: &mut Vec<String>, names: &[&str]) {
    let top = top_level(event);
    let mut keep = top.iter();
    event.retain(|l| {
        let is_top = *keep.next().unwrap_or(&false);
        !(is_top && names.contains(&property_name(l).as_str()))
    });
}

fn get_line(event: &[String], name: &str) -> Option<String> {
    let top = top_level(event);
    event.iter().zip(top).find(|(l, t)| *t && property_name(l) == name).map(|(l, _)| l.clone())
}

fn get_prop(event: &[String], name: &str) -> Option<String> {
    get_line(event, name).and_then(|l| parse_line(&l)).map(|l| l.value)
}

fn push_props(event: &mut Vec<String>, lines: Vec<String>) {
    // Before the closing `END:VEVENT`.
    let at = event.len().saturating_sub(1);
    for (k, l) in lines.into_iter().enumerate() {
        event.insert(at + k, l);
    }
}

/// Set what `e` says on one event's lines, leaving the rest alone.
fn apply_edit(event: &mut Vec<String>, e: &Edit, hint: Option<Tz>) {
    let sequence = get_prop(event, "SEQUENCE").and_then(|v| v.trim().parse::<i32>().ok()).unwrap_or(0);
    // The number of an invitation is the organiser's: counted up here, their next letter would look old.
    let theirs = get_prop(event, "X-GRYONIX-REPLY-BY-MAIL").is_some_and(|v| v.trim().eq_ignore_ascii_case("TRUE"));
    let sequence = if theirs { sequence } else { sequence + 1 };
    let mut gone = vec!["SUMMARY", "LOCATION", "DESCRIPTION", "URL", "DTSTART", "DTEND", "DURATION", "DTSTAMP", "SEQUENCE", "LAST-MODIFIED"];
    match e.rrule {
        RruleChange::Keep => {}
        RruleChange::Clear => gone.extend(["RRULE", "EXDATE", "RDATE"]),
        RruleChange::Set(_) => gone.push("RRULE"),
    }
    remove_props(event, &gone);
    let mut add = vec![format!("DTSTAMP:{}", stamp_now()), format!("SEQUENCE:{sequence}")];
    add.extend(time_lines(e, hint));
    add.push(format!("SUMMARY:{}", escape(&e.title)));
    if !e.location.is_empty() {
        add.push(format!("LOCATION:{}", escape(&e.location)));
    }
    if !e.notes.is_empty() {
        add.push(format!("DESCRIPTION:{}", escape(&e.notes)));
    }
    if !e.url.is_empty() {
        add.push(format!("URL:{}", e.url.replace(['\r', '\n'], "")));
    }
    if let RruleChange::Set(rule) = &e.rrule {
        if !rule.trim().is_empty() {
            add.push(format!("RRULE:{}", rule.trim().replace(['\r', '\n'], "")));
        }
    }
    push_props(event, add);
    apply_extras(event, e);
}

/// The alert, the travel time and the files of an edit.
fn apply_extras(event: &mut Vec<String>, e: &Edit) {
    if e.alarm_minutes.is_some() || e.alarm2_minutes.is_some() {
        // One of the two changed: the other stays as it was.
        let mut had = alarms(event).into_iter().map(|m| m as i32);
        let (first, second) = (had.next().unwrap_or(-1), had.next().unwrap_or(-1));
        let mut wanted = vec![e.alarm_minutes.unwrap_or(first), e.alarm2_minutes.unwrap_or(second)];
        wanted.retain(|n| *n >= 0);
        wanted.dedup();
        let mut inside = false;
        event.retain(|l| {
            let upper = l.trim().to_ascii_uppercase();
            if upper == "BEGIN:VALARM" {
                inside = true;
                return false;
            }
            if upper == "END:VALARM" {
                inside = false;
                return false;
            }
            !inside
        });
        for n in wanted {
            let title = get_prop(event, "SUMMARY").unwrap_or_default();
            let trigger = if n == 0 { "PT0S".to_string() } else { format!("-PT{n}M") };
            push_props(event, vec![
                "BEGIN:VALARM".into(),
                "ACTION:DISPLAY".into(),
                format!("DESCRIPTION:{}", if title.is_empty() { "Reminder".to_string() } else { title }),
                format!("TRIGGER:{trigger}"),
                "END:VALARM".into(),
            ]);
        }
    }
    if let Some(n) = e.travel_minutes {
        remove_props(event, &["X-APPLE-TRAVEL-DURATION"]);
        if n > 0 {
            push_props(event, vec![format!("X-APPLE-TRAVEL-DURATION;VALUE=DURATION:PT{n}M")]);
        }
    }
    if let Some(private) = e.private {
        remove_props(event, &["CLASS"]);
        push_props(event, vec![format!("CLASS:{}", if private { "PRIVATE" } else { "PUBLIC" })]);
    }
    if let Some(free) = e.shows_free {
        remove_props(event, &["TRANSP"]);
        push_props(event, vec![format!("TRANSP:{}", if free { "TRANSPARENT" } else { "OPAQUE" })]);
    }
    if !e.attach_remove.is_empty() {
        let top = top_level(event);
        let mut keep = top.iter();
        event.retain(|l| {
            let is_top = *keep.next().unwrap_or(&false);
            if !(is_top && property_name(l) == "ATTACH") {
                return true;
            }
            let name = parse_line(l).map(|p| attached_of(&p).name).unwrap_or_default();
            !e.attach_remove.contains(&name)
        });
    }
    for a in &e.attach_add {
        use base64::Engine as _;
        let name = a.name.replace(['"', ';', ':', ',', '\r', '\n'], "_");
        let mime = if a.mime.trim().is_empty() { "application/octet-stream" } else { a.mime.trim() };
        let data = base64::engine::general_purpose::STANDARD.encode(&a.data);
        push_props(event, vec![format!("ATTACH;FMTTYPE={mime};ENCODING=BASE64;VALUE=BINARY;FILENAME=\"{name}\";X-LABEL=\"{name}\":{data}")]);
    }
}

/// A calendar file cut into what is outside its events (the header, time
/// zone definitions) and the events themselves.
struct Parts {
    outside: Vec<String>,
    events: Vec<Vec<String>>,
}

fn split(text: &str) -> Result<Parts, String> {
    let lines = unfold(text);
    let ranges = event_ranges(&lines);
    if ranges.is_empty() || !lines.iter().any(|l| l.trim().eq_ignore_ascii_case("BEGIN:VCALENDAR")) {
        return Err("the file holds no event".into());
    }
    let mut outside = Vec::new();
    let mut events = Vec::new();
    let mut next = 0;
    for (s, e) in &ranges {
        outside.extend_from_slice(&lines[next..*s]);
        events.push(lines[*s..=*e].to_vec());
        next = e + 1;
    }
    outside.extend_from_slice(&lines[next..]);
    // The closing line goes last again, after the events.
    if let Some(p) = outside.iter().rposition(|l| l.trim().eq_ignore_ascii_case("END:VCALENDAR")) {
        outside.remove(p);
    }
    Ok(Parts { outside, events })
}

impl Parts {
    fn zones(&self) -> Zones {
        Zones::of(&self.outside)
    }

    fn join(self) -> String {
        let mut lines = self.outside;
        for e in self.events {
            lines.extend(e);
        }
        lines.push("END:VCALENDAR".into());
        render(&lines)
    }

    fn read(&self, i: usize) -> Vevent {
        read_event(&self.events[i], &self.zones())
    }

    /// The event that is the series itself: the one with no `RECURRENCE-ID`.
    fn master(&self) -> Option<usize> {
        let zones = self.zones();
        (0..self.events.len()).find(|&i| read_event(&self.events[i], &zones).recurrence_id.is_none())
    }

    /// The events that change single occurrences, with the slot each changes.
    fn overrides(&self) -> Vec<(usize, Dt)> {
        let zones = self.zones();
        (0..self.events.len()).filter_map(|i| read_event(&self.events[i], &zones).recurrence_id.map(|r| (i, r))).collect()
    }

    fn drop_events(&mut self, doomed: &[usize]) {
        let mut i = 0;
        self.events.retain(|_| {
            let keep = !doomed.contains(&i);
            i += 1;
            keep
        });
    }
}

/// Whether `recurrence` (a `RECURRENCE-ID` or `EXDATE`) names the slot at `unix`.
fn same_slot(recurrence: &Dt, unix: i64) -> bool {
    recurrence.unix() == unix || (recurrence.all_day && recurrence.date() == wall_in(unix, Zone::Floating).date())
}

fn zone_of(start: &Dt) -> Zone {
    if start.all_day { Zone::Floating } else { start.zone }
}

fn named_zone(start: &Dt) -> Option<Tz> {
    match start.zone {
        Zone::Named(tz) if !start.all_day => Some(tz),
        _ => None,
    }
}

/// A new calendar file holding one event.
pub fn new_resource(uid: &str, e: &Edit) -> String {
    let mut event = vec!["BEGIN:VEVENT".to_string(), format!("UID:{}", uid.replace(['\r', '\n'], "")), "END:VEVENT".to_string()];
    apply_edit(&mut event, e, None);
    let mut lines = vec!["BEGIN:VCALENDAR".to_string(), "VERSION:2.0".into(), "PRODID:-//gryonixMail//EN".into(), "CALSCALE:GREGORIAN".into()];
    lines.extend(event);
    lines.push("END:VCALENDAR".into());
    render(&lines)
}

/// Change the event (a repeating one: all of it) in a calendar file.
pub fn edit_series(ics: &str, e: &Edit) -> Result<String, String> {
    let mut parts = split(ics)?;
    let i = parts.master().unwrap_or(0);
    let hint = parts.read(i).start.as_ref().and_then(named_zone);
    apply_edit(&mut parts.events[i], e, hint);
    if e.rrule == RruleChange::Clear {
        let doomed: Vec<usize> = parts.overrides().into_iter().map(|(k, _)| k).collect();
        parts.drop_events(&doomed);
    }
    Ok(parts.join())
}

/// Change one occurrence of a repeating event: a copy of the event for that
/// slot is written (`RECURRENCE-ID`), the rest of the series stays as it was.
pub fn edit_occurrence(ics: &str, slot: i64, e: &Edit) -> Result<String, String> {
    let mut parts = split(ics)?;
    let master = parts.master().ok_or("the file holds no repeating event")?;
    let master_start = parts.read(master).start.ok_or("the event has no start")?;
    let existing = parts.overrides().into_iter().find(|(_, r)| same_slot(r, slot));
    let mut event = match &existing {
        Some((i, _)) => parts.events[*i].clone(),
        None => parts.events[master].clone(),
    };
    let old_id = existing.as_ref().and_then(|(i, _)| get_line(&parts.events[*i], "RECURRENCE-ID"));
    remove_props(&mut event, &["RRULE", "RDATE", "EXDATE", "RECURRENCE-ID"]);
    let mut single = e.clone();
    single.rrule = RruleChange::Keep;
    apply_edit(&mut event, &single, named_zone(&master_start));
    let id = old_id.unwrap_or_else(|| dt_property("RECURRENCE-ID", zone_of(&master_start), master_start.all_day, slot));
    push_props(&mut event, vec![id]);
    match existing {
        Some((i, _)) => parts.events[i] = event,
        None => parts.events.push(event),
    }
    Ok(parts.join())
}

/// Take one occurrence out of a repeating event (`EXDATE`), dropping the
/// changed copy of it if there was one.
pub fn exclude_occurrence(ics: &str, slot: i64) -> Result<String, String> {
    let mut parts = split(ics)?;
    let master = parts.master().ok_or("the file holds no repeating event")?;
    let start = parts.read(master).start.ok_or("the event has no start")?;
    let doomed: Vec<usize> = parts.overrides().into_iter().filter(|(_, r)| same_slot(r, slot)).map(|(k, _)| k).collect();
    parts.drop_events(&doomed);
    // Dropping events can move the master's place in the list.
    let master = parts.master().ok_or("the file holds no repeating event")?;
    push_props(&mut parts.events[master], vec![dt_property("EXDATE", zone_of(&start), start.all_day, slot)]);
    Ok(parts.join())
}

/// The UNTIL that ends a series just before `slot`, in the form the rule's
/// start asks for (a date for a whole-day event, UTC for a timed one).
fn until_before(start: &Dt, slot: i64) -> String {
    if start.all_day {
        (wall_in(slot, Zone::Floating).date() - Duration::days(1)).format("%Y%m%d").to_string()
    } else if start.zone == Zone::Floating {
        wall_text(wall_in(slot - 1, Zone::Floating))
    } else {
        format!("{}Z", wall_text(wall_in(slot - 1, Zone::Utc)))
    }
}

/// End a series just before `slot`: that occurrence and all after it are gone.
/// `None` when nothing is left (the slot is the first occurrence).
pub fn truncate_series(ics: &str, slot: i64) -> Result<Option<String>, String> {
    let mut parts = split(ics)?;
    let master = parts.master().ok_or("the file holds no repeating event")?;
    let m = parts.read(master);
    let start = m.start.ok_or("the event has no start")?;
    let rule = m.rrule.clone().ok_or("the event does not repeat")?;
    if slot <= start.unix() {
        return Ok(None);
    }
    let until = until_before(&start, slot);
    remove_props(&mut parts.events[master], &["RRULE"]);
    push_props(&mut parts.events[master], vec![format!("RRULE:{}", rule_with_end(&rule, None, Some(&until)))]);
    // Changed occurrences from the cut on go with it.
    let doomed: Vec<usize> = parts.overrides().into_iter().filter(|(_, r)| r.unix() >= slot).map(|(k, _)| k).collect();
    parts.drop_events(&doomed);
    Ok(Some(parts.join()))
}

/// Change this occurrence and all after it: the old series ends before it
/// (`None` when that leaves nothing, which means the whole series is edited
/// instead) and the new one — `e`'s times, the old rule — starts at it.
pub fn split_series(ics: &str, slot: i64, e: &Edit, new_uid: &str) -> Result<(Option<String>, String), String> {
    let parts = split(ics)?;
    let master = parts.master().ok_or("the file holds no repeating event")?;
    let m = parts.read(master);
    let start = m.start.ok_or("the event has no start")?;
    let rule = m.rrule.clone().ok_or("the event does not repeat")?;
    let older = truncate_series(ics, slot)?;

    // How many of a counted series are already behind the cut.
    let parsed = Rule::parse(&rule);
    let before = parsed
        .as_ref()
        .map(|r| {
            let until = r.until.map(|u| until_wall(u, start));
            let far = wall_in(slot, Zone::Utc) + Duration::days(2);
            r.walls(start.wall, start.wall, far, until).iter().filter(|w| start.with_wall(**w).unix() < slot).count()
        })
        .unwrap_or(0);
    let rule_text = match parsed.and_then(|r| r.count) {
        Some(c) => rule_with_end(&rule, Some(c.saturating_sub(before).max(1)), None),
        None => rule.clone(),
    };

    let mut fresh = Parts { outside: parts.outside.clone(), events: vec![parts.events[master].clone()] };
    let event = &mut fresh.events[0];
    remove_props(event, &["UID", "RECURRENCE-ID", "EXDATE", "RDATE"]);
    push_props(event, vec![format!("UID:{}", new_uid.replace(['\r', '\n'], ""))]);
    let mut edit = e.clone();
    edit.rrule = match &e.rrule {
        RruleChange::Keep => RruleChange::Set(rule_text),
        other => other.clone(),
    };
    apply_edit(event, &edit, named_zone(&start));
    Ok((older, fresh.join()))
}

// MARK: - Invitations

/// A parameter as written in a line: quoted when its value has a separator in it.
fn param_text(k: &str, v: &str) -> String {
    if v.contains([':', ';', ',']) {
        format!("{k}=\"{}\"", v.replace('"', "'"))
    } else {
        format!("{k}={v}")
    }
}

/// The `ATTENDEE` line of `raw` with a new `PARTSTAT` (and no `RSVP` request any more).
fn with_status(line: &Line, status: &str) -> String {
    let mut out = String::from("ATTENDEE");
    for (k, v) in &line.params {
        if k == "PARTSTAT" || k == "RSVP" {
            continue;
        }
        out.push(';');
        out.push_str(&param_text(k, v));
    }
    out.push_str(";PARTSTAT=");
    out.push_str(status);
    out.push(':');
    out.push_str(line.value.trim());
    out
}

fn is_one_of(address: &str, emails: &[String]) -> bool {
    emails.iter().any(|m| m.trim().eq_ignore_ascii_case(address.trim()))
}

/// Whether the server says that it could not reach the organiser itself (`SCHEDULE-STATUS` 3.x or 5.x).
pub fn organizer_not_reached(ics: &str) -> bool {
    let whole = ics.replace("\r\n ", "").replace("\r\n\t", "").replace("\n ", "").replace("\n\t", "").to_ascii_uppercase();
    whole.lines().filter(|l| l.starts_with("ORGANIZER")).any(|l| {
        l.split("SCHEDULE-STATUS=").nth(1).is_some_and(|v| matches!(v.trim_start_matches('"').chars().next(), Some('3' | '5')))
    })
}

/// The file of an invitation as a calendar keeps it: without its `METHOD` (a
/// stored event has none), a cancellation marked as cancelled, and, when it came
/// by mail, a mark saying the reply goes back by mail.
pub fn stored_invitation(ics: &str, reply_by_mail: bool) -> String {
    let lines = unfold(ics);
    let cancel = lines.iter().any(|l| {
        parse_line(l).is_some_and(|p| p.name == "METHOD" && p.value.trim().eq_ignore_ascii_case("CANCEL"))
    });
    let mut out = Vec::with_capacity(lines.len() + 4);
    let mut depth_event = false;
    for l in lines {
        let upper = l.trim().to_ascii_uppercase();
        if upper.starts_with("METHOD:") || upper.starts_with("X-GRYONIX-REPLY-BY-MAIL") {
            continue;
        }
        if depth_event && cancel && upper.starts_with("STATUS:") {
            continue;
        }
        if upper == "END:VEVENT" {
            depth_event = false;
        }
        let begin = upper == "BEGIN:VEVENT";
        out.push(l);
        if begin {
            depth_event = true;
            if reply_by_mail {
                out.push("X-GRYONIX-REPLY-BY-MAIL:TRUE".to_string());
            }
            if cancel {
                out.push("STATUS:CANCELLED".to_string());
            }
        }
    }
    render(&out)
}

/// The file with the reply of whichever of `emails` is asked to it set to
/// `status`, in every event of it; with the address that was found. `None` when
/// none of them is on the list.
pub fn set_partstat(ics: &str, emails: &[String], status: &str) -> Option<(String, String)> {
    let mut lines = unfold(ics);
    let mut found: Option<String> = None;
    for l in lines.iter_mut() {
        let Some(p) = parse_line(l) else { continue };
        if p.name != "ATTENDEE" {
            continue;
        }
        let address = address_of(&p.value);
        if is_one_of(&address, emails) {
            *l = with_status(&p, status);
            found.get_or_insert(address);
        }
    }
    found.map(|a| (render(&lines), a))
}

/// What goes back to the organiser by mail (iTIP `REPLY`): each event of the
/// file with only its id, time, title, organiser and the one attendee who
/// answers, and the zones those times use.
pub fn itip_reply(ics: &str, email: &str, status: &str, comment: &str) -> Option<String> {
    itip(ics, email, status, comment, None)
}

/// Another time put to the organiser (iTIP `COUNTER`): the event as they sent it, at `start`–`end`.
pub fn itip_counter(ics: &str, email: &str, start: i64, end: i64, comment: &str) -> Option<String> {
    itip(ics, email, "TENTATIVE", comment, Some((start, end)))
}

/// The person's note to the organiser, kept in the event so its page shows it again.
pub fn set_my_comment(ics: &str, comment: &str) -> String {
    let mut out = Vec::new();
    for l in unfold(ics) {
        if property_name(&l) == "X-GRYONIX-MY-COMMENT" {
            continue;
        }
        let begin = l.trim().eq_ignore_ascii_case("BEGIN:VEVENT");
        out.push(l);
        if begin && !comment.trim().is_empty() {
            out.push(format!("X-GRYONIX-MY-COMMENT:{}", escape(comment.trim())));
        }
    }
    render(&out)
}

fn itip(ics: &str, email: &str, status: &str, comment: &str, times: Option<(i64, i64)>) -> Option<String> {
    let lines = unfold(ics);
    let mut events: Vec<String> = Vec::new();
    let mut zones_used: Vec<String> = Vec::new();
    for (s, e) in event_ranges(&lines) {
        let event = &lines[s..=e];
        let top = top_level(event);
        let mut keep = vec!["BEGIN:VEVENT".to_string()];
        let mut me = None;
        for (raw, is_top) in event.iter().zip(top) {
            if !is_top {
                continue;
            }
            let Some(p) = parse_line(raw) else { continue };
            match p.name.as_str() {
                "DTSTART" | "DTEND" | "DURATION" if times.is_some() => {}
                "LOCATION" if times.is_some() => keep.push(raw.clone()),
                "UID" | "SEQUENCE" | "DTSTART" | "DTEND" | "DURATION" | "RECURRENCE-ID" | "SUMMARY" | "ORGANIZER" => {
                    if let Some(tz) = p.param("TZID") {
                        if !zones_used.iter().any(|z| z == tz) {
                            zones_used.push(tz.to_string());
                        }
                    }
                    keep.push(raw.clone());
                }
                "ATTENDEE" if me.is_none() && address_of(&p.value).eq_ignore_ascii_case(email.trim()) => {
                    me = Some(with_status(&p, status));
                }
                _ => {}
            }
        }
        let Some(me) = me else { continue };
        keep.push(me);
        if let Some((start, end)) = times {
            keep.push(dt_property("DTSTART", Zone::Utc, false, start));
            keep.push(dt_property("DTEND", Zone::Utc, false, end));
        }
        if !comment.trim().is_empty() {
            keep.push(format!("COMMENT:{}", escape(comment.trim())));
        }
        keep.push(format!("DTSTAMP:{}", stamp_now()));
        keep.push("END:VEVENT".to_string());
        events.extend(keep);
    }
    if events.is_empty() {
        return None;
    }
    let mut out = vec![
        "BEGIN:VCALENDAR".to_string(),
        "VERSION:2.0".into(),
        "PRODID:-//gryonixMail//EN".into(),
        if times.is_some() { "METHOD:COUNTER".into() } else { "METHOD:REPLY".into() },
    ];
    // The zones the times are written in, as the file gave them.
    let mut i = 0;
    while i < lines.len() {
        if lines[i].trim().eq_ignore_ascii_case("BEGIN:VTIMEZONE") {
            let end = (i..lines.len()).find(|j| lines[*j].trim().eq_ignore_ascii_case("END:VTIMEZONE")).unwrap_or(lines.len() - 1);
            let id = lines[i..=end].iter().find_map(|l| parse_line(l).filter(|p| p.name == "TZID").map(|p| p.value.trim().to_string()));
            if id.is_some_and(|id| zones_used.contains(&id)) {
                out.extend_from_slice(&lines[i..=end]);
            }
            i = end + 1;
        } else {
            i += 1;
        }
    }
    out.extend(events);
    out.push("END:VCALENDAR".into());
    Some(render(&out))
}

#[cfg(test)]
mod tests {
    const INVITE: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nMETHOD:REQUEST\r\nBEGIN:VTIMEZONE\r\nTZID:Europe/Berlin\r\nBEGIN:STANDARD\r\nDTSTART:19701025T030000\r\nTZOFFSETFROM:+0200\r\nTZOFFSETTO:+0100\r\nEND:STANDARD\r\nEND:VTIMEZONE\r\nBEGIN:VEVENT\r\nUID:inv-1\r\nSEQUENCE:2\r\nSUMMARY:Planning\r\nDTSTART;TZID=Europe/Berlin:20261222T100000\r\nDTEND;TZID=Europe/Berlin:20261222T110000\r\nORGANIZER;CN=Ann:mailto:ann@x.org\r\nATTENDEE;CN=Ann;ROLE=CHAIR;PARTSTAT=ACCEPTED:mailto:ann@x.org\r\nATTENDEE;CN=\"Me, Myself\";ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:Me@Y.org\r\nTRANSP:OPAQUE\r\nBEGIN:VALARM\r\nTRIGGER:-PT15M\r\nACTION:DISPLAY\r\nDESCRIPTION:x\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

    #[test]
    fn an_invitation_names_who_is_asked_and_how_they_answered() {
        let e = &parse_events(INVITE)[0];
        assert_eq!(e.organizer_email, "ann@x.org");
        assert_eq!(e.attendees.len(), 2);
        assert_eq!(e.attendees[1].name, "Me, Myself");
        assert_eq!(e.attendees[1].email, "Me@Y.org");
        assert_eq!(e.attendees[1].status, "NEEDS-ACTION");
        assert_eq!(e.attendees[0].role, "CHAIR");
        assert!(!e.reply_by_mail);
    }

    #[test]
    fn a_stored_invitation_has_no_method_and_remembers_it_came_by_mail() {
        let stored = stored_invitation(INVITE, true);
        assert!(!stored.contains("METHOD:"));
        let e = &parse_events(&stored)[0];
        assert!(e.reply_by_mail);
        let cancel = stored_invitation(&INVITE.replace("METHOD:REQUEST", "METHOD:CANCEL"), false);
        assert_eq!(parse_events(&cancel)[0].status, "CANCELLED");
    }

    #[test]
    fn answering_changes_only_my_line_and_the_reply_holds_only_me() {
        let (answered, who) = set_partstat(INVITE, &["me@y.org".to_string()], "ACCEPTED").unwrap();
        assert_eq!(who, "Me@Y.org");
        let e = &parse_events(&answered)[0];
        assert_eq!(e.attendees[1].status, "ACCEPTED");
        assert_eq!(e.attendees[0].status, "ACCEPTED");
        assert!(!answered.contains("RSVP=TRUE"));
        assert!(set_partstat(INVITE, &["other@z.org".to_string()], "ACCEPTED").is_none());

        let reply = itip_reply(&answered, &who, "DECLINED", "").unwrap();
        assert!(!reply.contains("COMMENT"));
        assert!(reply.contains("METHOD:REPLY"));
        assert!(reply.contains("BEGIN:VTIMEZONE"));
        assert!(reply.contains("UID:inv-1"));
        assert!(reply.contains("PARTSTAT=DECLINED"));
        assert!(reply.contains("CN=\"Me, Myself\""));
        assert!(!reply.contains("ann@x.org;") && !reply.contains("ROLE=CHAIR"));
        assert!(!reply.contains("VALARM"));
        let r = &parse_events(&reply)[0];
        assert_eq!(r.attendees.len(), 1);
        assert_eq!(r.sequence, 2);
    }

    use super::*;

    fn utc(y: i32, mo: u32, d: u32, h: u32, mi: u32) -> i64 {
        Utc.with_ymd_and_hms(y, mo, d, h, mi, 0).unwrap().timestamp()
    }

    fn local(y: i32, mo: u32, d: u32, h: u32, mi: u32) -> i64 {
        instant(NaiveDate::from_ymd_opt(y, mo, d).unwrap().and_hms_opt(h, mi, 0).unwrap(), Zone::Floating)
    }

    const FOREVER: i64 = i64::MAX / 4;

    fn event(body: &str) -> Vevent {
        parse_events(&format!("BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:t\r\n{body}\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")).remove(0)
    }

    fn starts(e: &Vevent, to: i64) -> Vec<i64> {
        e.occurrences(0, to).iter().map(|o| o.start).collect()
    }

    const SAMPLE: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:a1\r\nSUMMARY:Planning\\, weekly\\; room \\\\ 4\r\nDESCRIPTION:Line one\\nLine two\r\n  that continues\r\nLOCATION:Room 4\r\nURL:https://example.org/m\r\nDTSTART;TZID=Europe/Berlin:20261215T100000\r\nDTEND;TZID=Europe/Berlin:20261215T110000\r\nORGANIZER;CN=\"Ann; B\":mailto:ann@x.org\r\nBEGIN:VALARM\r\nTRIGGER:-PT15M\r\nACTION:DISPLAY\r\nDESCRIPTION:alarm text\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

    #[test]
    fn an_event_is_read_with_text_escapes_and_folds() {
        let e = &parse_events(SAMPLE)[0];
        assert_eq!(e.uid, "a1");
        assert_eq!(e.summary, "Planning, weekly; room \\ 4");
        // The fold removes one space; the second one belongs to the text.
        assert_eq!(e.description, "Line one\nLine two that continues");
        assert_eq!(e.location, "Room 4");
        assert_eq!(e.url, "https://example.org/m");
        assert_eq!(e.organizer, "Ann; B");
    }

    #[test]
    fn an_alarm_inside_an_event_is_ignored() {
        let e = &parse_events(SAMPLE)[0];
        // The alarm's own DESCRIPTION did not replace the event's.
        assert!(e.description.starts_with("Line one"));
        assert_eq!(e.occurrences(0, FOREVER).len(), 1);
    }

    #[test]
    fn a_time_in_a_zone_utc_and_floating_become_instants() {
        let e = &parse_events(SAMPLE)[0];
        // 10:00 in Berlin in December is 09:00 UTC.
        assert_eq!(e.start.unwrap().unix(), utc(2026, 12, 15, 9, 0));
        let o = e.occurrences(0, FOREVER);
        assert_eq!(o[0].end - o[0].start, 3600);

        let z = event("DTSTART:20261215T090000Z\r\nDTEND:20261215T100000Z");
        assert_eq!(z.start.unwrap().unix(), utc(2026, 12, 15, 9, 0));

        let f = event("DTSTART:20261215T090000\r\nDURATION:PT90M");
        assert_eq!(f.start.unwrap().zone, Zone::Floating);
        let o = &f.occurrences(0, FOREVER)[0];
        assert_eq!(o.start, local(2026, 12, 15, 9, 0));
        assert_eq!(o.end - o.start, 5400);
    }

    #[test]
    fn summer_time_moves_the_instant_not_the_wall_clock() {
        let winter = event("DTSTART;TZID=America/New_York:20261215T100000\r\nDTEND;TZID=America/New_York:20261215T110000");
        let summer = event("DTSTART;TZID=America/New_York:20260715T100000\r\nDTEND;TZID=America/New_York:20260715T110000");
        assert_eq!(winter.start.unwrap().unix(), utc(2026, 12, 15, 15, 0));
        assert_eq!(summer.start.unwrap().unix(), utc(2026, 7, 15, 14, 0));
    }

    #[test]
    fn a_wall_time_that_never_happens_uses_the_offset_before_the_gap() {
        // Clocks in Berlin jump from 02:00 to 03:00 on 2026-03-29.
        let e = event("DTSTART;TZID=Europe/Berlin:20260329T023000\r\nDURATION:PT1H");
        assert_eq!(e.start.unwrap().unix(), utc(2026, 3, 29, 1, 30));
    }

    #[test]
    fn windows_zone_names_and_paths_in_front_of_names_are_understood() {
        let w = event("DTSTART;TZID=W. Europe Standard Time:20261215T100000\r\nDURATION:PT1H");
        assert_eq!(w.start.unwrap().unix(), utc(2026, 12, 15, 9, 0));
        let p = event("DTSTART;TZID=/mozilla.org/20070129_1/Europe/Berlin:20261215T100000\r\nDURATION:PT1H");
        assert_eq!(p.start.unwrap().unix(), utc(2026, 12, 15, 9, 0));
        // An unknown name falls back to the person's own clock rather than failing.
        let u = event("DTSTART;TZID=Nowhere/Land:20261215T100000\r\nDURATION:PT1H");
        assert_eq!(u.start.unwrap().zone, Zone::Floating);
    }

    #[test]
    fn a_custom_zone_names_its_place_in_the_file() {
        let text = "BEGIN:VCALENDAR\r\nBEGIN:VTIMEZONE\r\nTZID:Customized Time Zone\r\nX-LIC-LOCATION:Europe/Berlin\r\nBEGIN:STANDARD\r\nDTSTART:19701025T030000\r\nTZOFFSETFROM:+0200\r\nTZOFFSETTO:+0100\r\nEND:STANDARD\r\nEND:VTIMEZONE\r\nBEGIN:VEVENT\r\nUID:c\r\nDTSTART;TZID=Customized Time Zone:20261215T100000\r\nDURATION:PT1H\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
        // The VTIMEZONE's own DTSTART is not an event's.
        let events = parse_events(text);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].start.unwrap().unix(), utc(2026, 12, 15, 9, 0));
    }

    #[test]
    fn a_whole_day_event_spans_its_days_on_the_local_clock() {
        let e = event("DTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261227\r\nSUMMARY:Holiday");
        let o = &e.occurrences(0, FOREVER)[0];
        assert!(o.all_day);
        assert_eq!(o.start, local(2026, 12, 24, 0, 0));
        assert_eq!(o.end, local(2026, 12, 27, 0, 0));
        // No end at all is one day.
        let one = event("DTSTART;VALUE=DATE:20261224");
        let o = &one.occurrences(0, FOREVER)[0];
        assert_eq!(o.end, local(2026, 12, 25, 0, 0));
        // A date without VALUE=DATE is still a date.
        assert!(event("DTSTART:20261224").start.unwrap().all_day);
    }

    #[test]
    fn only_what_touches_the_window_is_returned() {
        let e = event("DTSTART:20261201T090000Z\r\nDTEND:20261201T100000Z");
        let day = |d| utc(2026, 12, d, 0, 0);
        assert_eq!(e.occurrences(day(1), day(2)).len(), 1);
        assert_eq!(e.occurrences(day(2), day(3)).len(), 0);
        // Ending exactly when the window starts does not touch it.
        assert_eq!(e.occurrences(utc(2026, 12, 1, 10, 0), day(3)).len(), 0);
    }

    #[test]
    fn a_daily_rule_with_interval_count_and_until() {
        let counted = event("DTSTART:20261201T080000Z\r\nDTEND:20261201T083000Z\r\nRRULE:FREQ=DAILY;INTERVAL=2;COUNT=4");
        assert_eq!(starts(&counted, FOREVER), vec![utc(2026, 12, 1, 8, 0), utc(2026, 12, 3, 8, 0), utc(2026, 12, 5, 8, 0), utc(2026, 12, 7, 8, 0)]);
        let until = event("DTSTART:20261201T080000Z\r\nDTEND:20261201T083000Z\r\nRRULE:FREQ=DAILY;INTERVAL=2;UNTIL=20261209T080000Z");
        assert_eq!(starts(&until, FOREVER).len(), 5);
        let before = event("DTSTART:20261201T080000Z\r\nDTEND:20261201T083000Z\r\nRRULE:FREQ=DAILY;UNTIL=20261203T075959Z");
        assert_eq!(starts(&before, FOREVER).len(), 2);
    }

    #[test]
    fn a_rule_that_began_years_ago_is_still_found_in_a_window_today() {
        // Five thousand days is under fourteen years: counting from the start
        // with a cap used to lose events like this one.
        let e = event("DTSTART:20100101T090000Z\r\nDTEND:20100101T100000Z\r\nRRULE:FREQ=DAILY");
        let o = e.occurrences(utc(2026, 12, 15, 0, 0), utc(2026, 12, 17, 0, 0));
        assert_eq!(o.iter().map(|x| x.start).collect::<Vec<_>>(), vec![utc(2026, 12, 15, 9, 0), utc(2026, 12, 16, 9, 0)]);
        let weekly = event("DTSTART:20100104T090000Z\r\nDTEND:20100104T100000Z\r\nRRULE:FREQ=WEEKLY;INTERVAL=2");
        let o = weekly.occurrences(utc(2026, 12, 1, 0, 0), utc(2026, 12, 31, 0, 0));
        // 2010-01-04 plus 14-day steps: 2026-12-14 is one of them.
        assert!(o.iter().any(|x| x.start == utc(2026, 12, 14, 9, 0)));
        assert_eq!(o.len(), 2);
        let monthly = event("DTSTART:20100115T090000Z\r\nDTEND:20100115T100000Z\r\nRRULE:FREQ=MONTHLY;INTERVAL=5");
        // 2010-01 + 5k months: 2026-... 200 months = k=40 -> 2026-09, k=41 -> 2027-02.
        let o = monthly.occurrences(utc(2026, 8, 1, 0, 0), utc(2027, 3, 1, 0, 0));
        assert_eq!(o.iter().map(|x| x.start).collect::<Vec<_>>(), vec![utc(2026, 9, 15, 9, 0), utc(2027, 2, 15, 9, 0)]);
    }

    #[test]
    fn an_event_that_began_before_the_window_and_still_runs_is_found() {
        let e = event("DTSTART:20261201T230000Z\r\nDTEND:20261202T020000Z\r\nRRULE:FREQ=DAILY;COUNT=3");
        let o = e.occurrences(utc(2026, 12, 2, 0, 30), utc(2026, 12, 2, 1, 0));
        assert_eq!(o.len(), 1);
        assert_eq!(o[0].start, utc(2026, 12, 1, 23, 0));
        let endless = event("DTSTART:20261201T230000Z\r\nDTEND:20261202T020000Z\r\nRRULE:FREQ=DAILY");
        let o = endless.occurrences(utc(2026, 12, 9, 0, 30), utc(2026, 12, 9, 1, 0));
        assert_eq!(o.len(), 1);
        assert_eq!(o[0].start, utc(2026, 12, 8, 23, 0));
    }

    #[test]
    fn a_weekly_rule_with_days_exceptions_and_a_week_start() {
        let e = event("DTSTART:20261201T090000Z\r\nDTEND:20261201T100000Z\r\nRRULE:FREQ=WEEKLY;BYDAY=TU,TH;COUNT=6\r\nEXDATE:20261203T090000Z");
        // Six occurrences (Dec 1, 3, 8, 10, 15, 17); the third of December is excepted.
        assert_eq!(starts(&e, FOREVER).len(), 5);
        assert_eq!(starts(&e, FOREVER)[1], utc(2026, 12, 8, 9, 0));
        // Every other week on Monday and Sunday; weeks start on Monday, so the
        // week of Monday the 7th holds Sunday the 13th.
        let biweekly = event("DTSTART:20261207T090000Z\r\nDTEND:20261207T100000Z\r\nRRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU;COUNT=4");
        assert_eq!(starts(&biweekly, FOREVER), vec![utc(2026, 12, 7, 9, 0), utc(2026, 12, 13, 9, 0), utc(2026, 12, 21, 9, 0), utc(2026, 12, 27, 9, 0)]);
        // With weeks starting on Sunday, Sunday the 13th belongs to the NEXT week
        // and so is skipped by INTERVAL=2.
        let sunday = event("DTSTART:20261207T090000Z\r\nDTEND:20261207T100000Z\r\nRRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU;WKST=SU;COUNT=3");
        assert_eq!(starts(&sunday, FOREVER), vec![utc(2026, 12, 7, 9, 0), utc(2026, 12, 20, 9, 0), utc(2026, 12, 21, 9, 0)]);
    }

    #[test]
    fn a_weekly_rule_in_a_zone_keeps_the_wall_clock_over_the_clock_change() {
        // Weekly at 10:00 Berlin across the end of summer time (2026-10-25).
        let e = event("DTSTART;TZID=Europe/Berlin:20261019T100000\r\nDURATION:PT1H\r\nRRULE:FREQ=WEEKLY;COUNT=2");
        assert_eq!(starts(&e, FOREVER), vec![utc(2026, 10, 19, 8, 0), utc(2026, 10, 26, 9, 0)]);
    }

    #[test]
    fn monthly_rules_by_day_of_month_nth_weekday_and_set_position() {
        let last_friday = event("DTSTART:20261225T120000Z\r\nDTEND:20261225T130000Z\r\nRRULE:FREQ=MONTHLY;BYDAY=-1FR;COUNT=3");
        assert_eq!(starts(&last_friday, FOREVER), vec![utc(2026, 12, 25, 12, 0), utc(2027, 1, 29, 12, 0), utc(2027, 2, 26, 12, 0)]);
        // The 31st skips the months that have no 31st.
        let thirty_first = event("DTSTART:20270131T120000Z\r\nDTEND:20270131T130000Z\r\nRRULE:FREQ=MONTHLY;COUNT=3");
        assert_eq!(starts(&thirty_first, FOREVER), vec![utc(2027, 1, 31, 12, 0), utc(2027, 3, 31, 12, 0), utc(2027, 5, 31, 12, 0)]);
        // The last day of every month.
        let last_day = event("DTSTART:20270131T120000Z\r\nDTEND:20270131T130000Z\r\nRRULE:FREQ=MONTHLY;BYMONTHDAY=-1;COUNT=3");
        assert_eq!(starts(&last_day, FOREVER), vec![utc(2027, 1, 31, 12, 0), utc(2027, 2, 28, 12, 0), utc(2027, 3, 31, 12, 0)]);
        // The last working day.
        let working = event("DTSTART:20261231T120000Z\r\nDTEND:20261231T130000Z\r\nRRULE:FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1;COUNT=3");
        assert_eq!(starts(&working, FOREVER), vec![utc(2026, 12, 31, 12, 0), utc(2027, 1, 29, 12, 0), utc(2027, 2, 26, 12, 0)]);
        // A weekday without a number is every one of them in the month.
        let every = event("DTSTART:20261201T090000Z\r\nDTEND:20261201T100000Z\r\nRRULE:FREQ=MONTHLY;BYDAY=TU;COUNT=5");
        assert_eq!(starts(&every, FOREVER).len(), 5);
        assert_eq!(starts(&every, FOREVER)[4], utc(2026, 12, 29, 9, 0));
        // Every third month.
        let quarterly = event("DTSTART:20261215T090000Z\r\nDTEND:20261215T100000Z\r\nRRULE:FREQ=MONTHLY;INTERVAL=3;COUNT=3");
        assert_eq!(starts(&quarterly, FOREVER), vec![utc(2026, 12, 15, 9, 0), utc(2027, 3, 15, 9, 0), utc(2027, 6, 15, 9, 0)]);
    }

    #[test]
    fn yearly_rules() {
        // The 29th of February comes back only in leap years.
        let leap = event("DTSTART;VALUE=DATE:20280229\r\nRRULE:FREQ=YEARLY;COUNT=2");
        assert_eq!(starts(&leap, FOREVER), vec![local(2028, 2, 29, 0, 0), local(2032, 2, 29, 0, 0)]);
        let plain = event("DTSTART:20261215T090000Z\r\nDTEND:20261215T100000Z\r\nRRULE:FREQ=YEARLY;COUNT=3");
        assert_eq!(starts(&plain, FOREVER), vec![utc(2026, 12, 15, 9, 0), utc(2027, 12, 15, 9, 0), utc(2028, 12, 15, 9, 0)]);
        let thanksgiving = event("DTSTART:20261126T090000Z\r\nDTEND:20261126T100000Z\r\nRRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=4TH;COUNT=2");
        assert_eq!(starts(&thanksgiving, FOREVER), vec![utc(2026, 11, 26, 9, 0), utc(2027, 11, 25, 9, 0)]);
        let two = event("DTSTART:20261215T090000Z\r\nDTEND:20261215T100000Z\r\nRRULE:FREQ=YEARLY;BYMONTH=3,12;BYMONTHDAY=15;COUNT=3");
        assert_eq!(starts(&two, FOREVER), vec![utc(2026, 12, 15, 9, 0), utc(2027, 3, 15, 9, 0), utc(2027, 12, 15, 9, 0)]);
    }

    #[test]
    fn a_whole_day_series_repeats_by_date() {
        let e = event("DTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261226\r\nRRULE:FREQ=YEARLY;COUNT=2\r\nEXDATE;VALUE=DATE:20271224");
        let o = e.occurrences(0, FOREVER);
        assert_eq!(o.len(), 1);
        assert_eq!(o[0].start, local(2026, 12, 24, 0, 0));
        assert_eq!(o[0].end, local(2026, 12, 26, 0, 0));
    }

    #[test]
    fn rules_that_are_not_understood_show_the_event_once() {
        let e = event("DTSTART:20261201T090000Z\r\nDTEND:20261201T100000Z\r\nRRULE:FREQ=YEARLY;BYWEEKNO=20");
        assert!(!rule_supported("FREQ=YEARLY;BYWEEKNO=20"));
        assert!(!rule_supported("FREQ=HOURLY"));
        assert!(rule_supported("FREQ=WEEKLY;BYDAY=MO"));
        assert_eq!(starts(&e, FOREVER).len(), 1);
        // A rule picking nothing ever must end instead of running.
        let never = event("DTSTART:20260101T090000Z\r\nDTEND:20260101T100000Z\r\nRRULE:FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=30");
        assert_eq!(starts(&never, utc(2030, 1, 1, 0, 0)).len(), 0);
    }

    #[test]
    fn extra_dates_are_added_and_can_be_excepted() {
        let e = event("DTSTART:20261201T090000Z\r\nDTEND:20261201T100000Z\r\nRDATE:20261205T090000Z,20261206T090000Z\r\nEXDATE:20261206T090000Z");
        assert_eq!(starts(&e, FOREVER), vec![utc(2026, 12, 1, 9, 0), utc(2026, 12, 5, 9, 0)]);
    }

    fn series() -> Vec<Vevent> {
        parse_events(
            "BEGIN:VCALENDAR\r\n\
BEGIN:VEVENT\r\nUID:s\r\nSUMMARY:Standup\r\nDTSTART:20261201T090000Z\r\nDTEND:20261201T091500Z\r\nRRULE:FREQ=DAILY;COUNT=5\r\nEXDATE:20261203T090000Z\r\nEND:VEVENT\r\n\
BEGIN:VEVENT\r\nUID:s\r\nSUMMARY:Standup (moved)\r\nRECURRENCE-ID:20261202T090000Z\r\nDTSTART:20261202T140000Z\r\nDTEND:20261202T141500Z\r\nEND:VEVENT\r\n\
BEGIN:VEVENT\r\nUID:s\r\nSUMMARY:Standup (cancelled)\r\nSTATUS:CANCELLED\r\nRECURRENCE-ID:20261204T090000Z\r\nDTSTART:20261204T090000Z\r\nDTEND:20261204T091500Z\r\nEND:VEVENT\r\n\
END:VCALENDAR\r\n",
        )
    }

    #[test]
    fn a_changed_occurrence_takes_the_place_of_its_slot() {
        let events = series();
        let all = expand(&events, 0, FOREVER);
        let shown: Vec<(i64, &str)> = all.iter().map(|i| (i.start, events[i.event].summary.as_str())).collect();
        // Dec 1 plain; Dec 2 moved to 14:00; Dec 3 excepted; Dec 4 cancelled; Dec 5 plain.
        assert_eq!(shown, vec![(utc(2026, 12, 1, 9, 0), "Standup"), (utc(2026, 12, 2, 14, 0), "Standup (moved)"), (utc(2026, 12, 5, 9, 0), "Standup")]);
        assert!(all.iter().all(|i| i.repeats));
        // The moved one remembers the slot it came from.
        assert_eq!(all[1].recurrence, Some(utc(2026, 12, 2, 9, 0)));
        // Seen through a window that holds only the new time, it is still there.
        assert_eq!(expand(&events, utc(2026, 12, 2, 13, 0), utc(2026, 12, 2, 15, 0)).len(), 1);
        // And its old slot is empty.
        assert_eq!(expand(&events, utc(2026, 12, 2, 8, 0), utc(2026, 12, 2, 10, 0)).len(), 0);
    }

    #[test]
    fn instances_sent_by_a_server_that_expanded_them_are_plain_occurrences() {
        let events = parse_events(
            "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:x\r\nRECURRENCE-ID:20261208T090000Z\r\nDTSTART:20261208T090000Z\r\nDTEND:20261208T100000Z\r\nSUMMARY:Weekly\r\nEND:VEVENT\r\n\
BEGIN:VEVENT\r\nUID:x\r\nRECURRENCE-ID:20261215T090000Z\r\nDTSTART:20261215T090000Z\r\nDTEND:20261215T100000Z\r\nSUMMARY:Weekly\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n",
        );
        let all = expand(&events, 0, FOREVER);
        assert_eq!(all.len(), 2);
        assert_eq!(all[0].recurrence, Some(utc(2026, 12, 8, 9, 0)));
    }

    #[test]
    fn bounds_say_when_an_event_file_can_be_reached() {
        let finite = event("DTSTART:20261201T090000Z\r\nDTEND:20261201T100000Z\r\nRRULE:FREQ=DAILY;COUNT=3");
        assert_eq!(bounds(&[finite]), (utc(2026, 12, 1, 9, 0), utc(2026, 12, 3, 10, 0)));
        let endless = event("DTSTART:20261201T090000Z\r\nDTEND:20261201T100000Z\r\nRRULE:FREQ=DAILY");
        assert_eq!(bounds(&[endless]).1, i64::MAX);
        assert_eq!(rule_summary("FREQ=WEEKLY;INTERVAL=2;BYDAY=MO"), ("weekly".to_string(), 2));
    }

    #[test]
    fn broken_input_is_skipped_not_fatal() {
        assert!(parse_events("").is_empty());
        assert!(parse_events("garbage\r\nBEGIN:VEVENT\r\nEND:VEVENT").len() == 1);
        let e = event("DTSTART:notadate\r\nSUMMARY:x");
        assert!(e.start.is_none());
        assert!(e.occurrences(0, FOREVER).is_empty());
        assert_eq!(parse_duration("PT1H30M"), Some(5400));
        assert_eq!(parse_duration("-P1D"), Some(-86400));
        assert_eq!(parse_duration("1H"), None);
    }

    fn edit(title: &str, start: i64, end: i64) -> Edit {
        Edit { title: title.into(), location: String::new(), notes: String::new(), url: String::new(), start, end, all_day: false, tz: None, rrule: RruleChange::Keep, alarm_minutes: None, alarm2_minutes: None, private: None, travel_minutes: None, attach_add: vec![], attach_remove: vec![], shows_free: None }
    }

    #[test]
    fn a_written_event_reads_back_the_same_and_is_folded() {
        let start = utc(2026, 12, 20, 15, 30);
        let long = "Dinner, with; friends ".repeat(8);
        let mut e = edit(&long, start, start + 5400);
        e.location = "Café Ünï".into();
        e.notes = "Bring\nwine\r\nand \\ more".into();
        e.url = "https://example.org/dinner".into();
        let text = new_resource("u-1", &e);
        assert!(text.contains("\r\n "), "the long title is folded");
        assert!(text.split("\r\n").all(|l| l.len() <= 75));
        let parsed = &parse_events(&text)[0];
        assert_eq!(parsed.uid, "u-1");
        assert_eq!(parsed.summary, long);
        assert_eq!(parsed.location, "Café Ünï");
        assert_eq!(parsed.description, "Bring\nwine\nand \\ more");
        assert_eq!(parsed.url, "https://example.org/dinner");
        let o = &parsed.occurrences(0, FOREVER)[0];
        assert_eq!((o.start, o.end), (start, start + 5400));
    }

    #[test]
    fn alert_travel_time_and_files_are_written_read_and_changed() {
        let start = utc(2026, 12, 20, 15, 30);
        let mut e = edit("Dentist", start, start + 3600);
        e.alarm_minutes = Some(15);
        e.travel_minutes = Some(20);
        e.attach_add = vec![Attach { name: "plan.pdf".into(), mime: "application/pdf".into(), data: vec![7u8; 300] }];
        let text = new_resource("u-2", &e);
        assert!(text.split("\r\n").all(|l| l.len() <= 75));
        let read = &parse_events(&text)[0];
        assert_eq!(read.alarm_minutes, Some(15));
        assert_eq!(read.travel_minutes, 20);
        assert_eq!(read.attachments, vec![Attached { name: "plan.pdf".into(), mime: "application/pdf".into(), size: 300 }]);
        // Left alone when the edit says nothing.
        let mut same = edit("Dentist 2", start, start + 3600);
        let kept = edit_series(&text, &same).unwrap();
        let read = &parse_events(&kept)[0];
        assert_eq!((read.alarm_minutes, read.travel_minutes, read.attachments.len()), (Some(15), 20, 1));
        // Changed, and taken away.
        same.alarm_minutes = Some(0);
        same.travel_minutes = Some(0);
        assert_eq!(attachment_body(&text, "plan.pdf"), Some(AttachmentBody::Inline { mime: "application/pdf".into(), data: vec![7u8; 300] }));
        assert_eq!(attachment_body(&text, "other.pdf"), None);
        same.attach_remove = vec!["plan.pdf".into()];
        let changed = edit_series(&text, &same).unwrap();
        let read = &parse_events(&changed)[0];
        assert_eq!((read.alarm_minutes, read.travel_minutes, read.attachments.len()), (Some(0), 0, 0));
        // Free or busy, set and set back.
        same.shows_free = Some(true);
        let free = edit_series(&changed, &same).unwrap();
        assert_eq!(parse_events(&free)[0].transp, "TRANSPARENT");
        same.shows_free = Some(false);
        let busy = edit_series(&free, &same).unwrap();
        assert_eq!(parse_events(&busy)[0].transp, "OPAQUE");
        assert_eq!(busy.matches("TRANSP:").count(), 1);
        same.alarm_minutes = Some(-1);
        let none = edit_series(&changed, &same).unwrap();
        assert_eq!(parse_events(&none)[0].alarm_minutes, None);
        assert!(!none.contains("VALARM"));
    }

    #[test]
    fn a_second_alert_and_private_are_kept_and_an_invitation_keeps_its_number() {
        let mut e = edit("Office", 1_800_000_000, 1_800_003_600);
        e.alarm_minutes = Some(30);
        e.alarm2_minutes = Some(15);
        e.private = Some(true);
        let ics = new_resource("two", &e);
        let read = &parse_events(&ics)[0];
        assert_eq!((read.alarm_minutes, read.alarm2_minutes, read.private), (Some(30), Some(15), true));
        // Only the first is changed: the second and the rest stay.
        let mut same = edit("Office", 1_800_000_000, 1_800_003_600);
        same.alarm_minutes = Some(60);
        let changed = edit_series(&ics, &same).unwrap();
        let read = &parse_events(&changed)[0];
        assert_eq!((read.alarm_minutes, read.alarm2_minutes, read.private), (Some(60), Some(15), true));
        same.alarm_minutes = None;
        same.alarm2_minutes = Some(-1);
        same.private = Some(false);
        let read = &parse_events(&edit_series(&changed, &same).unwrap())[0].clone();
        assert_eq!((read.alarm_minutes, read.alarm2_minutes, read.private), (Some(60), None, false));

        let kept = stored_invitation(INVITE, true);
        let after = edit_series(&kept, &same).unwrap();
        assert_eq!(parse_events(&after)[0].sequence, 2);
    }

    #[test]
    fn a_comment_goes_with_the_answer_and_another_time_can_be_put_forward() {
        let reply = itip_reply(INVITE, "me@y.org", "ACCEPTED", "Late, sorry").unwrap();
        assert!(reply.contains("COMMENT:Late\\, sorry"), "{reply}");
        let counter = itip_counter(INVITE, "me@y.org", 1_798_100_000, 1_798_103_600, "").unwrap();
        assert!(counter.contains("METHOD:COUNTER") && counter.contains("UID:inv-1"));
        let e = &parse_events(&counter)[0];
        assert_eq!((e.start.unwrap().unix(), e.end.unwrap().unix(), e.attendees.len()), (1_798_100_000, 1_798_103_600, 1));
        let noted = set_my_comment(&set_my_comment(INVITE, "one"), "two, three");
        assert_eq!(parse_events(&noted)[0].my_comment, "two, three");
        assert_eq!(noted.matches("X-GRYONIX-MY-COMMENT").count(), 1);
        assert_eq!(parse_events(&set_my_comment(&noted, ""))[0].my_comment, "");
    }

    #[test]
    fn folds_never_cut_a_multibyte_character() {
        let mut out = String::new();
        fold_into(&mut out, &format!("SUMMARY:{}", "ж".repeat(100)));
        for l in out.split("\r\n") {
            assert!(l.len() <= 75);
        }
        assert_eq!(unfold(&out)[0], format!("SUMMARY:{}", "ж".repeat(100)));
    }

    #[test]
    fn a_whole_day_event_is_written_as_dates() {
        let mut e = edit("Holiday", local(2026, 12, 24, 0, 0), local(2026, 12, 27, 0, 0));
        e.all_day = true;
        let text = new_resource("h", &e);
        assert!(text.contains("DTSTART;VALUE=DATE:20261224"));
        assert!(text.contains("DTEND;VALUE=DATE:20261227"));
        // The last moment of the last day means the same.
        e.end = local(2026, 12, 26, 23, 59);
        assert!(new_resource("h", &e).contains("DTEND;VALUE=DATE:20261227"));
        // An end that is not after the start is one day.
        e.end = e.start;
        assert!(new_resource("h", &e).contains("DTEND;VALUE=DATE:20261225"));
    }

    #[test]
    fn a_zone_is_written_with_its_name() {
        let mut e = edit("Call", utc(2026, 12, 15, 9, 0), utc(2026, 12, 15, 10, 0));
        e.tz = Some("Europe/Berlin".parse().unwrap());
        let text = new_resource("z", &e);
        assert!(text.contains("DTSTART;TZID=Europe/Berlin:20261215T100000"));
        assert_eq!(parse_events(&text)[0].start.unwrap().unix(), utc(2026, 12, 15, 9, 0));
    }

    const FULL: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTIMEZONE\r\nTZID:Europe/Berlin\r\nEND:VTIMEZONE\r\nBEGIN:VEVENT\r\nUID:full\r\nDTSTAMP:20260101T000000Z\r\nSEQUENCE:3\r\nSUMMARY:Old\r\nDESCRIPTION:old notes\r\nDTSTART;TZID=Europe/Berlin:20261215T100000\r\nDTEND;TZID=Europe/Berlin:20261215T110000\r\nATTENDEE;CN=Bob:mailto:bob@x.org\r\nX-CUSTOM:keep me\r\nBEGIN:VALARM\r\nTRIGGER:-PT15M\r\nACTION:DISPLAY\r\nDESCRIPTION:alarm\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

    #[test]
    fn an_edit_changes_its_own_lines_and_keeps_the_rest() {
        let mut e = edit("New title", utc(2026, 12, 15, 12, 0), utc(2026, 12, 15, 13, 0));
        e.location = "Room 1".into();
        let out = edit_series(FULL, &e).unwrap();
        for kept in ["ATTENDEE;CN=Bob:mailto:bob@x.org", "X-CUSTOM:keep me", "BEGIN:VTIMEZONE", "TRIGGER:-PT15M", "DESCRIPTION:alarm"] {
            assert!(out.contains(kept), "{kept} was lost:\n{out}");
        }
        // The old notes are replaced (no notes now), but the alarm's text is not touched.
        assert!(!out.contains("old notes"));
        let p = &parse_events(&out)[0];
        assert_eq!(p.uid, "full");
        assert_eq!(p.summary, "New title");
        assert_eq!(p.location, "Room 1");
        assert_eq!(p.sequence, 4);
        // The event had a zone, so the new time is written in it.
        assert!(out.contains("DTSTART;TZID=Europe/Berlin:20261215T130000"));
        assert_eq!(p.start.unwrap().unix(), utc(2026, 12, 15, 12, 0));
        assert!(out.ends_with("END:VCALENDAR\r\n"));
    }

    fn gym() -> String {
        let mut e = edit("Gym", utc(2026, 12, 1, 18, 0), utc(2026, 12, 1, 19, 0));
        e.rrule = RruleChange::Set("FREQ=DAILY;COUNT=5".into());
        new_resource("r", &e)
    }

    #[test]
    fn one_occurrence_is_changed_excepted_or_cut_off() {
        let ics = gym();
        let slot = utc(2026, 12, 3, 18, 0);

        // Change one.
        let changed = edit_occurrence(&ics, slot, &edit("Gym (late)", utc(2026, 12, 3, 20, 0), utc(2026, 12, 3, 21, 0))).unwrap();
        let events = parse_events(&changed);
        assert_eq!(events.len(), 2);
        assert!(events[1].recurrence_id.is_some() && events[1].rrule.is_none());
        let shown = expand(&events, 0, FOREVER);
        assert_eq!(shown.len(), 5);
        assert!(shown.iter().any(|i| i.start == utc(2026, 12, 3, 20, 0) && events[i.event].summary == "Gym (late)"));
        assert!(!shown.iter().any(|i| i.start == slot));
        // Changing the same one again replaces its copy instead of adding one.
        let again = edit_occurrence(&changed, slot, &edit("Gym (later)", utc(2026, 12, 3, 21, 0), utc(2026, 12, 3, 22, 0))).unwrap();
        assert_eq!(parse_events(&again).len(), 2);

        // Except one (and drop its changed copy).
        let without = exclude_occurrence(&changed, slot).unwrap();
        let events = parse_events(&without);
        assert_eq!(events.len(), 1);
        assert_eq!(expand(&events, 0, FOREVER).len(), 4);

        // Cut the series from the third on.
        let cut = truncate_series(&ics, slot).unwrap().unwrap();
        let events = parse_events(&cut);
        assert_eq!(expand(&events, 0, FOREVER).len(), 2);
        assert!(cut.contains("UNTIL=20261203T175959Z") && !cut.contains("COUNT"));
        // Cutting from the first leaves nothing.
        assert!(truncate_series(&ics, utc(2026, 12, 1, 18, 0)).unwrap().is_none());
    }

    #[test]
    fn this_and_future_splits_a_series_in_two() {
        let ics = gym();
        let slot = utc(2026, 12, 3, 18, 0);
        let (old, new) = split_series(&ics, slot, &edit("Gym (new time)", utc(2026, 12, 3, 19, 0), utc(2026, 12, 3, 20, 0)), "r2").unwrap();
        let old = parse_events(&old.unwrap());
        assert_eq!(expand(&old, 0, FOREVER).len(), 2);
        let new = parse_events(&new);
        assert_eq!(new[0].uid, "r2");
        assert_eq!(new[0].summary, "Gym (new time)");
        // Five in all: two stayed in the old series, three go on in the new one.
        let rest = expand(&new, 0, FOREVER);
        assert_eq!(rest.len(), 3);
        assert_eq!(rest[0].start, utc(2026, 12, 3, 19, 0));
    }

    #[test]
    fn removing_the_repeat_drops_the_changed_copies_too() {
        let ics = gym();
        let changed = edit_occurrence(&ics, utc(2026, 12, 3, 18, 0), &edit("x", utc(2026, 12, 3, 20, 0), utc(2026, 12, 3, 21, 0))).unwrap();
        let mut e = edit("Gym", utc(2026, 12, 1, 18, 0), utc(2026, 12, 1, 19, 0));
        e.rrule = RruleChange::Clear;
        let single = edit_series(&changed, &e).unwrap();
        let events = parse_events(&single);
        assert_eq!(events.len(), 1);
        assert!(events[0].rrule.is_none());
    }

    #[test]
    fn a_zone_may_be_a_bare_distance_from_utc() {
        let at = |name: &str| zone_by_name(name).map(|z| instant(wall_in(0, Zone::Utc), Zone::Named(z)));
        assert_eq!(at("GMT+0200"), Some(-7200));
        assert_eq!(at("GMT-0500"), Some(5 * 3600));
        assert_eq!(at("UTC+1"), Some(-3600));
        assert_eq!(at("GMT+05:30"), Some(-19800));
        assert_eq!(at("GMT+0000"), Some(0));
        assert_eq!(zone_by_name("Europe/Berlin"), Some(Tz::Europe__Berlin));
        assert_eq!(zone_by_name("W. Europe Standard Time"), Some(Tz::Europe__Berlin));
        for none in ["", "GMT+", "GMT+2x", "GMT+99", "Somewhere"] {
            assert_eq!(zone_by_name(none), None, "{none}");
        }
    }

    #[test]
    fn editing_a_file_with_no_event_is_an_error() {
        assert!(edit_series("BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n", &edit("x", 0, 0)).is_err());
        assert!(truncate_series(FULL, 0).is_err());
    }
}
