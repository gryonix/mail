//! The device's own calendars, lists and subscriptions as one text, to take them to another
//! device whole: the files as they are, under the ids they have, so nothing in them is lost
//! and what the settings say about a calendar still means the same one there.

use super::*;
use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
struct Carried {
    calendars: Vec<CarriedCalendar>,
}

#[derive(Serialize, Deserialize)]
struct CarriedCalendar {
    account: String,
    id: String,
    url: String,
    name: String,
    color: String,
    todos: bool,
    files: Vec<(String, String)>,
}

/// What came in with `local_restore`.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct CarriedCount {
    pub calendars: u32,
    pub events: u32,
    pub reminders: u32,
}

/// When a file was last touched, as iCalendar writes it (UTC, so the text sorts).
fn stamp(ics: &str) -> &str {
    ["LAST-MODIFIED", "DTSTAMP"]
        .iter()
        .find_map(|key| {
            ics.lines()
                .filter(|l| l.strip_prefix(key).is_some_and(|r| r.starts_with(':') || r.starts_with(';')))
                .filter_map(|l| l.rsplit(':').next())
                .map(str::trim)
                .max()
        })
        .unwrap_or("")
}

#[uniffi::export]
impl MailEngine {
    pub fn local_carry(&self) -> Result<String, MailError> {
        let store = self.store.lock().unwrap();
        let mut calendars = Vec::new();
        for account in [LOCAL_ACCOUNT, SUBS_ACCOUNT] {
            for c in store.calendars(account)? {
                // A subscription's events are read from its address again.
                let files = if is_subs(account) {
                    Vec::new()
                } else {
                    store.calendar_all_files(account, &c.id)?.into_iter().map(|f| (f.href, f.ics)).collect()
                };
                calendars.push(CarriedCalendar {
                    account: account.into(),
                    id: c.id,
                    url: c.url,
                    name: c.name,
                    color: c.color,
                    todos: c.todos,
                    files,
                });
            }
        }
        serde_json::to_string(&Carried { calendars }).map_err(|e| MailError::Protocol { message: e.to_string() })
    }

    /// Adds what `local_carry` gave on another device. Nothing here is removed; a file both have
    /// is replaced only when the one that came is newer.
    pub fn local_restore(&self, carried: String) -> Result<CarriedCount, MailError> {
        let carried: Carried = serde_json::from_str(&carried).map_err(|e| MailError::Protocol { message: e.to_string() })?;
        let store = self.store.lock().unwrap();
        let mut count = CarriedCount::default();
        for c in carried.calendars {
            if is_subs(&c.account) {
                if store.calendars(SUBS_ACCOUNT)?.iter().any(|have| have.url == c.url || have.id == c.id) {
                    continue;
                }
                store.put_subscription(SUBS_ACCOUNT, &c.id, &feed_url(&c.url)?, &c.name, &c.color)?;
                count.calendars += 1;
                continue;
            }
            if !is_local(&c.account) {
                continue;
            }
            let new = store.calendar(LOCAL_ACCOUNT, &c.id).is_err();
            if c.todos {
                store.ensure_local_list(LOCAL_ACCOUNT, &c.id, &c.name, &c.color)?;
            } else {
                store.ensure_local_calendar(LOCAL_ACCOUNT, &c.id, &c.name, &c.color)?;
            }
            store.rename_calendar(LOCAL_ACCOUNT, &c.id, &c.name, &c.color)?;
            count.calendars += u32::from(new);
            for (href, ics) in c.files {
                if let Some(have) = store.calendar_file(LOCAL_ACCOUNT, &c.id, &href)? {
                    if have.ics == ics || stamp(&have.ics) >= stamp(&ics) {
                        continue;
                    }
                }
                store.put_calendar_file(LOCAL_ACCOUNT, &c.id, &href, "", &ics)?;
                if c.todos { count.reminders += 1 } else { count.events += 1 }
            }
        }
        Ok(count)
    }
}

/// A calendar or a list of the device's own.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct OwnList {
    pub id: String,
    pub name: String,
    pub color: String,
    pub todos: bool,
}

/// An event or a reminder of the device's own, as the file it is.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct OwnFile {
    pub list: String,
    pub href: String,
    pub ics: String,
}

/// One event or reminder of the device's own that is to be put in (`now`) or taken out (no `now`), if it is still as
/// it was looked at: `was` is empty for one that was not there.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct OwnChange {
    pub list: String,
    pub href: String,
    pub was: Option<String>,
    pub now: Option<String>,
}

/// What came of an `OwnChange`.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum OwnChanged {
    Done,
    /// The calendar it belongs to is not here.
    NoList,
    /// Somebody changed it here meanwhile: it is left alone.
    Other,
}

/// The device's own things one by one, for the devices of one person to keep the same (iCloud).
#[uniffi::export]
impl MailEngine {
    pub fn own_lists(&self) -> Result<Vec<OwnList>, MailError> {
        let list = self.store.lock().unwrap().calendars(LOCAL_ACCOUNT)?;
        Ok(list.into_iter().map(|c| OwnList { id: c.id, name: c.name, color: c.color, todos: c.todos }).collect())
    }

    pub fn own_files(&self, list: String) -> Result<Vec<OwnFile>, MailError> {
        let files = self.store.lock().unwrap().calendar_all_files(LOCAL_ACCOUNT, &list)?;
        Ok(files.into_iter().map(|f| OwnFile { list: list.clone(), href: f.href, ics: f.ics }).collect())
    }

    pub fn own_put_list(&self, list: OwnList) -> Result<(), MailError> {
        let store = self.store.lock().unwrap();
        if list.todos {
            store.ensure_local_list(LOCAL_ACCOUNT, &list.id, &list.name, &list.color)?;
        } else {
            store.ensure_local_calendar(LOCAL_ACCOUNT, &list.id, &list.name, &list.color)?;
        }
        store.rename_calendar(LOCAL_ACCOUNT, &list.id, &list.name, &list.color)
    }

    pub fn own_drop_list(&self, id: String) -> Result<(), MailError> {
        self.store.lock().unwrap().remove_calendar(LOCAL_ACCOUNT, &id)
    }

    /// All of them as one write to the disk.
    pub fn own_change(&self, all: Vec<OwnChange>) -> Result<Vec<OwnChanged>, MailError> {
        self.store.lock().unwrap().at_once(|store| {
            all.iter()
                .map(|c| {
                    if store.calendar(LOCAL_ACCOUNT, &c.list).is_err() {
                        return Ok(if c.now.is_none() { OwnChanged::Done } else { OwnChanged::NoList });
                    }
                    let here = store.calendar_file(LOCAL_ACCOUNT, &c.list, &c.href)?.map(|f| f.ics);
                    if here == c.now {
                        return Ok(OwnChanged::Done);
                    }
                    if here != c.was {
                        return Ok(OwnChanged::Other);
                    }
                    match &c.now {
                        Some(ics) => store.put_calendar_file(LOCAL_ACCOUNT, &c.list, &c.href, "", ics)?,
                        None => store.delete_calendar_file(LOCAL_ACCOUNT, &c.list, &c.href)?,
                    }
                    Ok(OwnChanged::Done)
                })
                .collect()
        })
    }

    /// False when the calendar it belongs to is not here.
    pub fn own_put_file(&self, file: OwnFile) -> Result<bool, MailError> {
        let store = self.store.lock().unwrap();
        if store.calendar(LOCAL_ACCOUNT, &file.list).is_err() {
            return Ok(false);
        }
        store.put_calendar_file(LOCAL_ACCOUNT, &file.list, &file.href, "", &file.ics)?;
        Ok(true)
    }

    pub fn own_drop_file(&self, list: String, href: String) -> Result<(), MailError> {
        self.store.lock().unwrap().delete_calendar_file(LOCAL_ACCOUNT, &list, &href)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn own_things_go_over_one_by_one() {
        let a = MailEngine::new(":memory:".into()).unwrap();
        let b = MailEngine::new(":memory:".into()).unwrap();
        let list = OwnList { id: "w".into(), name: "Work".into(), color: "#FF9500".into(), todos: false };
        let file = OwnFile { list: "w".into(), href: "local/1.ics".into(), ics: event("1", "20261220T100000Z", "One") };
        assert!(!b.own_put_file(file.clone()).unwrap());
        a.own_put_list(list.clone()).unwrap();
        a.own_put_file(file.clone()).unwrap();
        for l in a.own_lists().unwrap() {
            b.own_put_list(l.clone()).unwrap();
            for f in a.own_files(l.id).unwrap() {
                assert!(b.own_put_file(f).unwrap());
            }
        }
        assert!(b.own_lists().unwrap().contains(&list));
        assert_eq!(b.own_files("w".into()).unwrap(), vec![file]);
        b.own_drop_file("w".into(), "local/1.ics".into()).unwrap();
        assert!(b.own_files("w".into()).unwrap().is_empty());
        b.own_drop_list("w".into()).unwrap();
        assert!(!b.own_lists().unwrap().contains(&list));
    }

    #[test]
    fn what_was_changed_meanwhile_is_left_alone() {
        let e = MailEngine::new(":memory:".into()).unwrap();
        e.own_put_list(OwnList { id: "w".into(), name: "Work".into(), color: "#FF9500".into(), todos: false }).unwrap();
        let (one, two) = (event("1", "20261220T100000Z", "One"), event("1", "20261220T100000Z", "Two"));
        let c = |list: &str, was: Option<&String>, now: Option<&String>| OwnChange { list: list.into(), href: "local/1.ics".into(), was: was.cloned(), now: now.cloned() };
        assert_eq!(e.own_change(vec![c("w", None, Some(&one)), c("none", None, Some(&one))]).unwrap(), vec![OwnChanged::Done, OwnChanged::NoList]);
        // Again: it is there. As another one: somebody was quicker.
        assert_eq!(e.own_change(vec![c("w", None, Some(&one)), c("w", None, Some(&two)), c("w", None, None)]).unwrap(), vec![OwnChanged::Done, OwnChanged::Other, OwnChanged::Other]);
        assert_eq!(e.own_change(vec![c("w", Some(&one), Some(&two)), c("w", Some(&two), None)]).unwrap(), vec![OwnChanged::Done, OwnChanged::Done]);
        assert!(e.own_files("w".into()).unwrap().is_empty());
    }

    fn event(uid: &str, at: &str, title: &str) -> String {
        format!("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:{uid}\r\nDTSTAMP:{at}\r\nDTSTART:20261224T100000Z\r\nDTEND:20261224T110000Z\r\nSUMMARY:{title}\r\nX-KEPT:yes\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")
    }

    #[tokio::test]
    async fn the_devices_own_things_arrive_whole_and_once() {
        let a = MailEngine::new(":memory:".into()).unwrap();
        let b = MailEngine::new(":memory:".into()).unwrap();
        let work = a.calendar_create(LOCAL_ACCOUNT.into(), "Work".into(), "#FF9500".into()).await.unwrap();
        let list = a.reminder_create_list(LOCAL_ACCOUNT.into(), "Shopping".into(), "#34C759".into()).await.unwrap();
        {
            let s = a.store.lock().unwrap();
            s.put_calendar_file(LOCAL_ACCOUNT, &work.id, "local/1.ics", "", &event("1", "20261220T100000Z", "Old")).unwrap();
            s.put_calendar_file(LOCAL_ACCOUNT, &work.id, "local/2.ics", "", &event("2", "20261220T100000Z", "Two")).unwrap();
            let todo = event("3", "20261220T100000Z", "Milk").replace("VEVENT", "VTODO");
            s.put_calendar_file(LOCAL_ACCOUNT, &list.id, "local/3.ics", "", &todo).unwrap();
            s.put_subscription(SUBS_ACCOUNT, "f1", "https://example.org/a.ics", "Holidays", "#34C759").unwrap();
        }
        let text = a.local_carry().unwrap();
        // The other device has a newer turn of the first event.
        b.store.lock().unwrap().ensure_local_calendar(LOCAL_ACCOUNT, &work.id, "Work", "#000000").unwrap();
        b.store.lock().unwrap().put_calendar_file(LOCAL_ACCOUNT, &work.id, "local/1.ics", "", &event("1", "20261221T100000Z", "New")).unwrap();

        let got = b.local_restore(text.clone()).unwrap();
        assert_eq!((got.events, got.reminders), (1, 1));
        let s = b.store.lock().unwrap();
        assert!(s.calendar_file(LOCAL_ACCOUNT, &work.id, "local/1.ics").unwrap().unwrap().ics.contains("SUMMARY:New"));
        assert!(s.calendar_file(LOCAL_ACCOUNT, &work.id, "local/2.ics").unwrap().unwrap().ics.contains("X-KEPT:yes"));
        assert!(s.calendar(LOCAL_ACCOUNT, &list.id).unwrap().todos);
        assert_eq!(s.calendar(LOCAL_ACCOUNT, &work.id).unwrap().color, "#FF9500");
        assert_eq!(s.calendar(SUBS_ACCOUNT, "f1").unwrap().url, "https://example.org/a.ics");
        drop(s);
        assert_eq!(b.local_restore(text).unwrap(), CarriedCount::default());
    }
}
