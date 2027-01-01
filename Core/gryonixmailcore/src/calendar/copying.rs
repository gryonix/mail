//! One calendar or list kept as a copy in another account. It goes one way, file by file and with everything in it:
//! what is new is added, what changed changes there too, and nothing is ever deleted. Both must have been read before.

use super::*;
use crate::ical::todo;
use sha2::{Digest, Sha256};
use std::collections::HashSet;

/// What is known of one event or reminder that was copied.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CopyMark {
    pub uid: String,
    /// What the original looked like when it was copied last.
    pub print: String,
    /// Where the copy is. Empty: it was there before, or was deleted there; it is left alone.
    pub href: String,
}

/// One that the other server did not take.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CopyRefused {
    pub uid: String,
    pub title: String,
    pub why: String,
    pub print: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CopyStep {
    pub marks: Vec<CopyMark>,
    pub refused: Vec<CopyRefused>,
    pub total: u32,
    pub there: u32,
    /// Still to be written: call again.
    pub left: u32,
}

struct Original {
    uid: String,
    title: String,
    print: String,
    ics: String,
}

fn uid_of(ics: &str) -> Option<String> {
    let uid = ical::parse_events(ics).into_iter().map(|e| e.uid).chain(todo::parse_todos(ics).into_iter().map(|t| t.uid)).map(|u| u.trim().to_string());
    uid.into_iter().find(|u| !u.is_empty())
}

fn title_of(ics: &str) -> String {
    ical::parse_events(ics).into_iter().map(|e| e.summary).chain(todo::parse_todos(ics).into_iter().map(|t| t.summary)).next().unwrap_or_default()
}

/// The moment a file was written says nothing of what is in it.
fn print_of(ics: &str) -> String {
    let mut hash = Sha256::new();
    for l in ical::lines_of(ics) {
        if !l.to_ascii_uppercase().starts_with("DTSTAMP") {
            hash.update(l.as_bytes());
            hash.update(b"\n");
        }
    }
    hex::encode(&hash.finalize()[..12])
}

/// For another server the people of an event stay out: it would invite every one of them once more.
fn without_people(ics: &str) -> String {
    let mut out = Vec::new();
    let mut alarm: Option<Vec<String>> = None;
    for l in ical::lines_of(ics) {
        let upper = l.trim().to_ascii_uppercase();
        if upper == "BEGIN:VALARM" {
            alarm = Some(vec![l]);
            continue;
        }
        if let Some(a) = alarm.as_mut() {
            a.push(l);
            if upper == "END:VALARM" {
                let a = alarm.take().unwrap_or_default();
                // An alert by letter is one to a person.
                if !a.iter().any(|l| l.trim().eq_ignore_ascii_case("ACTION:EMAIL")) {
                    out.extend(a);
                }
            }
            continue;
        }
        let name = upper.split([':', ';']).next().unwrap_or("");
        if !matches!(name, "ATTENDEE" | "ORGANIZER" | "METHOD" | "X-GRYONIX-REPLY-BY-MAIL") {
            out.push(l);
        }
    }
    ical::file_of(&out)
}

enum Way {
    Done(String),
    /// Deleted there, or there already.
    Leave,
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// Brings what is held of a server's calendars up to date for a stretch of time, however long: nothing is handed back,
    /// so no repeat is laid out over all those years.
    pub async fn calendar_read_files(&self, account_id: String, calendar_ids: Vec<String>, from_unix: i64, to_unix: i64) -> Result<(), MailError> {
        self.not_exchange(&account_id)?;
        let remote = self.caldav_list(&account_id).await?;
        self.store.lock().unwrap().replace_calendars(&account_id, &remote)?;
        let client = self.caldav_client(&account_id).await?;
        for rc in remote.iter().filter(|c| c.events && calendar_ids.contains(&c.id)) {
            let cal = self.store.lock().unwrap().calendar(&account_id, &rc.id)?;
            let same = !rc.ctag.is_empty() && rc.ctag == cal.ctag && cal.covered_from <= from_unix && cal.covered_to >= to_unix;
            if !same {
                let files = client.query(&cal.url, from_unix, to_unix, false).await?;
                self.store.lock().unwrap().store_calendar_window(&account_id, &rc.id, (from_unix, to_unix), &rc.ctag, &files)?;
            }
        }
        Ok(())
    }

    /// Brings the copy of a calendar or list up to date, at most `most` writes at once. `marks` and `refused` are what the
    /// last call gave back. `all`: also what was deleted there or refused before. Without a connection it is an error only when
    /// nothing was written; else what was done comes back and the rest is `left`.
    #[allow(clippy::too_many_arguments)]
    pub async fn calendar_copy_step(
        &self,
        from_account: String,
        from_calendar: String,
        to_account: String,
        to_calendar: String,
        marks: Vec<CopyMark>,
        refused: Vec<CopyRefused>,
        all: bool,
        most: u32,
    ) -> Result<CopyStep, MailError> {
        if from_account == to_account {
            return Err(MailError::Protocol { message: "a copy goes into another account".into() });
        }
        let (files, target, there) = {
            let store = self.store.lock().unwrap();
            store.calendar(&from_account, &from_calendar)?;
            (store.calendar_all_files(&from_account, &from_calendar)?, store.calendar(&to_account, &to_calendar)?, store.calendar_all_files(&to_account, &to_calendar)?)
        };
        writable(&target)?;
        let graph = if is_local(&to_account) { None } else { self.graph_client(&to_account)?.map(|g| g.0) };
        if graph.is_some() && !target.todos {
            return Err(MailError::Protocol { message: "a Microsoft calendar takes no files".into() });
        }
        if graph.is_none() && !is_local(&to_account) {
            self.not_exchange(&to_account)?;
        }

        let mut seen = HashSet::new();
        let originals: Vec<Original> = files
            .into_iter()
            .filter_map(|f| {
                let uid = uid_of(&f.ics)?;
                seen.insert(uid.clone()).then(|| Original { title: title_of(&f.ics), print: print_of(&f.ics), uid, ics: f.ics })
            })
            .collect();
        // Microsoft gives every task a name of its own: there it is known by its words.
        let sign = |ics: &str| todo::parse_todos(ics).first().map(|t| (t.summary.trim().to_lowercase(), t.due.map(|d| d.unix())));
        let mut by_uid: HashMap<String, String> = HashMap::new();
        let mut by_sign = HashSet::new();
        for f in &there {
            if let Some(uid) = uid_of(&f.ics) {
                by_uid.insert(uid, f.href.clone());
            }
            if graph.is_some() {
                by_sign.extend(sign(&f.ics));
            }
        }
        let hrefs: HashSet<&str> = there.iter().map(|f| f.href.as_str()).collect();
        // The marks of what is gone from the original stay: should it come back, its copy is known.
        let mut marks: HashMap<String, CopyMark> = marks.into_iter().map(|m| (m.uid.clone(), m)).collect();
        let mut refused: HashMap<String, CopyRefused> = refused.into_iter().filter(|r| seen.contains(&r.uid)).map(|r| (r.uid.clone(), r)).collect();

        let mut todo_list: Vec<(&Original, Option<String>)> = Vec::new();
        for o in &originals {
            if !all && refused.get(&o.uid).is_some_and(|r| r.print == o.print) {
                continue;
            }
            let leave = CopyMark { uid: o.uid.clone(), print: o.print.clone(), href: String::new() };
            match marks.get(&o.uid) {
                Some(m) if !m.href.is_empty() && hrefs.contains(m.href.as_str()) => {
                    if m.print != o.print {
                        todo_list.push((o, Some(m.href.clone())));
                    }
                    continue;
                }
                Some(_) if !all => {
                    marks.insert(o.uid.clone(), leave);
                    continue;
                }
                _ => {}
            }
            if by_uid.contains_key(&o.uid) || graph.is_some() && sign(&o.ics).is_some_and(|s| by_sign.contains(&s)) {
                marks.insert(o.uid.clone(), leave);
                continue;
            }
            todo_list.push((o, None));
        }

        let (count, mut done) = (todo_list.len(), 0usize);
        for (o, href) in todo_list.into_iter().take(most as usize) {
            match self.copy_one(&to_account, &target, graph.as_ref(), o, href.as_deref()).await {
                Ok(way) => {
                    let href = match way {
                        Way::Done(h) => h,
                        Way::Leave => String::new(),
                    };
                    refused.remove(&o.uid);
                    marks.insert(o.uid.clone(), CopyMark { uid: o.uid.clone(), print: o.print.clone(), href });
                }
                Err(MailError::Protocol { message }) => {
                    refused.insert(o.uid.clone(), CopyRefused { uid: o.uid.clone(), title: o.title.clone(), why: message, print: o.print.clone() });
                }
                Err(e) if done == 0 => return Err(e),
                Err(_) => break,
            }
            done += 1;
        }
        let there = originals.iter().filter(|o| marks.contains_key(&o.uid)).count() as u32;
        let mut marks: Vec<CopyMark> = marks.into_values().collect();
        let mut refused: Vec<CopyRefused> = refused.into_values().collect();
        marks.sort_by(|a, b| a.uid.cmp(&b.uid));
        refused.sort_by(|a, b| (&a.title, &a.uid).cmp(&(&b.title, &b.uid)));
        Ok(CopyStep { marks, refused, total: originals.len() as u32, there, left: (count - done) as u32 })
    }
}

impl MailEngine {
    async fn copy_one(&self, account: &str, to: &StoredCalendar, graph: Option<&crate::graph::Client>, o: &Original, href: Option<&str>) -> Result<Way, MailError> {
        if is_local(account) {
            let href = href.map(str::to_string).unwrap_or_else(|| format!("local/{}", file_name(&o.uid)));
            self.store.lock().unwrap().put_calendar_file(LOCAL_ACCOUNT, &to.id, &href, "", &o.ics)?;
            return Ok(Way::Done(href));
        }
        if let Some(graph) = graph {
            let edit = todo::parse_todos(&o.ics).first().map(reminders::edit_from).ok_or_else(|| MailError::protocol("not a reminder"))?;
            let old = match href {
                Some(h) => Some(self.kept_edit(account, &to.id, h)?),
                None => None,
            };
            return match self.graph_save_task(account, graph, &to.id, href.unwrap_or(""), &edit, old.as_ref()).await {
                Err(MailError::NotFound { .. }) if href.is_some() => Ok(Way::Leave),
                other => other.map(|f| Way::Done(f.href)),
            };
        }
        let client = self.caldav_client(account).await?;
        let ics = without_people(&o.ics);
        let (url, etag) = match href {
            Some(h) => match client.get(h).await {
                Ok(now) => (h.to_string(), Some(now.etag)),
                Err(MailError::NotFound { .. }) => {
                    self.store.lock().unwrap().delete_calendar_file(account, &to.id, h)?;
                    return Ok(Way::Leave);
                }
                Err(e) => return Err(e),
            },
            None => (format!("{}/{}", to.url.trim_end_matches('/'), file_name(&o.uid)), None),
        };
        let put = match &etag {
            Some(e) => client.put(&url, &ics, Cond::Match(e)).await,
            None => client.put(&url, &ics, Cond::Create).await,
        };
        let etag = match put {
            // Already at that address, only not seen yet.
            Err(MailError::Protocol { message }) if etag.is_none() && calendar_is_conflict(message.clone()) => return Ok(Way::Leave),
            other => other?,
        };
        let href = path_of(&url);
        self.store.lock().unwrap().put_calendar_file(account, &to.id, &href, &etag, &ics)?;
        Ok(Way::Done(href))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const EVENT: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:a\r\nDTSTAMP:20260101T000000Z\r\nDTSTART:20260105T100000Z\r\nDTEND:20260105T110000Z\r\nSUMMARY:Tea\r\nORGANIZER:mailto:me@a.test\r\nATTENDEE;CN=Tom:mailto:tom@b.test\r\nBEGIN:VALARM\r\nACTION:DISPLAY\r\nTRIGGER:-PT5M\r\nEND:VALARM\r\nBEGIN:VALARM\r\nACTION:EMAIL\r\nATTENDEE:mailto:me@a.test\r\nTRIGGER:-PT5M\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

    fn engine() -> std::sync::Arc<MailEngine> {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let store = engine.store.lock().unwrap();
        store.ensure_local_calendar("box", "c", "Home", "#FF9500").unwrap();
        store.ensure_local_calendar(LOCAL_ACCOUNT, "t", "Home", "#FF9500").unwrap();
        store.put_calendar_file("box", "c", "/c/a.ics", "1", EVENT).unwrap();
        drop(store);
        engine
    }

    async fn step(e: &MailEngine, last: &CopyStep, all: bool) -> CopyStep {
        e.calendar_copy_step("box".into(), "c".into(), LOCAL_ACCOUNT.into(), "t".into(), last.marks.clone(), last.refused.clone(), all, 100).await.unwrap()
    }

    fn there(e: &MailEngine) -> Vec<String> {
        e.store.lock().unwrap().calendar_all_files(LOCAL_ACCOUNT, "t").unwrap().into_iter().map(|f| f.ics).collect()
    }

    fn write(e: &MailEngine, ics: &str) {
        e.store.lock().unwrap().put_calendar_file("box", "c", "/c/a.ics", "2", ics).unwrap();
    }

    #[tokio::test]
    async fn a_copy_follows_its_original_one_way() {
        let e = engine();
        let none = CopyStep { marks: vec![], refused: vec![], total: 0, there: 0, left: 0 };
        let one = step(&e, &none, false).await;
        assert_eq!((one.total, one.there, one.left), (1, 1, 0));
        assert_eq!(there(&e), [EVENT]);

        // Written anew without a change: nothing to do. With one: the same file changes.
        write(&e, &EVENT.replace("DTSTAMP:2026", "DTSTAMP:2027"));
        assert_eq!(step(&e, &one, false).await, one);
        assert_eq!(there(&e), [EVENT]);
        write(&e, &EVENT.replace("Tea", "Coffee"));
        let two = step(&e, &one, false).await;
        assert!(there(&e)[0].contains("Coffee"));
        assert_eq!(there(&e).len(), 1);

        // Deleted in the copy: it stays deleted, until everything is asked for.
        e.store.lock().unwrap().delete_calendar_file(LOCAL_ACCOUNT, "t", &two.marks[0].href).unwrap();
        let three = step(&e, &two, false).await;
        assert!(there(&e).is_empty());
        let four = step(&e, &three, true).await;
        assert_eq!(there(&e).len(), 1);

        // Deleted in the original: the copy stays.
        e.store.lock().unwrap().delete_calendar_file("box", "c", "/c/a.ics").unwrap();
        assert_eq!(step(&e, &four, false).await.total, 0);
        assert_eq!(there(&e).len(), 1);
    }

    #[tokio::test]
    async fn what_was_there_before_is_left_alone() {
        let e = engine();
        e.store.lock().unwrap().put_calendar_file(LOCAL_ACCOUNT, "t", "local/mine.ics", "", &EVENT.replace("Tea", "Mine")).unwrap();
        let none = CopyStep { marks: vec![], refused: vec![], total: 0, there: 0, left: 0 };
        let one = step(&e, &none, false).await;
        assert_eq!((one.there, one.marks[0].href.as_str()), (1, ""));
        write(&e, &EVENT.replace("Tea", "Coffee"));
        step(&e, &one, false).await;
        assert_eq!(there(&e).len(), 1);
        assert!(there(&e)[0].contains("Mine"));
    }

    #[test]
    fn nobody_is_invited_by_a_copy() {
        let ics = without_people(EVENT);
        assert!(!ics.contains("mailto:") && !ics.contains("ACTION:EMAIL"));
        assert!(ics.contains("ACTION:DISPLAY") && ics.contains("SUMMARY:Tea"));
        assert_eq!(ics.matches("BEGIN:VALARM").count(), ics.matches("END:VALARM").count());
    }

    /// How long the first copy of 5000 events takes, and one with nothing new. By hand: `cargo test --release how_long -- --ignored --nocapture`.
    #[tokio::test]
    #[ignore]
    async fn how_long_it_takes() {
        let e = engine();
        for i in 0..5000 {
            let ics = EVENT.replace("UID:a", &format!("UID:n{i}"));
            e.store.lock().unwrap().put_calendar_file("box", "c", &format!("/c/{i}.ics"), "1", &ics).unwrap();
        }
        let mut last = CopyStep { marks: vec![], refused: vec![], total: 0, there: 0, left: 1 };
        let start = std::time::Instant::now();
        while last.left > 0 {
            last = e.calendar_copy_step("box".into(), "c".into(), LOCAL_ACCOUNT.into(), "t".into(), last.marks, vec![], false, 500).await.unwrap();
        }
        println!("first copy: {:?}", start.elapsed());
        let start = std::time::Instant::now();
        step(&e, &last, false).await;
        println!("nothing new: {:?}", start.elapsed());
    }
}
