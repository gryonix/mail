//! The calendars themselves: make one, change its name and colour, delete it, and
//! share it with other people. Events and reminders live in `calendar.rs` and `reminders.rs`.

use super::*;

/// What came of copying a calendar.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CalendarCopied {
    pub copied: u32,
    /// Copied before, or there for another reason: left as they are.
    pub already: u32,
}

/// One person a calendar is shared with.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CalendarSharee {
    pub address: String,
    pub name: String,
    /// `accepted`, `invited`, `declined` or `invalid`.
    pub status: String,
    pub read_only: bool,
}

/// What a server says about a calendar's sharing.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CalendarSharing {
    /// The server can share calendars (CalendarServer sharing).
    pub supported: bool,
    /// ... and make one public at a link.
    pub publish_supported: bool,
    /// The calendar is somebody else's, shared with this account.
    pub shared_with_me: bool,
    pub owner: String,
    /// The public link; empty when the calendar is not public.
    pub public_url: String,
    pub people: Vec<CalendarSharee>,
}

fn checked_name(name: &str) -> Result<String, MailError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(MailError::Protocol { message: "a calendar needs a name".into() });
    }
    Ok(name)
}

fn not_on_exchange() -> MailError {
    MailError::Protocol { message: "calendars of an Exchange mailbox are renamed and removed in Outlook".into() }
}

/// The events of a file, read and not kept.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CalendarFileContents {
    /// Each repeating event as it stands on its first day, before anyone moved or deleted a turn.
    pub series: Vec<CalendarEventRecord>,
    /// Everything that happens in the time asked for, turn by turn.
    pub turns: Vec<CalendarEventRecord>,
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// A new calendar of events: on the device (`account_id` is `local`) or in a server's account.
    pub async fn calendar_create(&self, account_id: String, name: String, color_hex: String) -> Result<CalendarSource, MailError> {
        let name = checked_name(&name)?;
        if is_subs(&account_id) {
            return Err(MailError::Protocol { message: "a subscription is added by its address".into() });
        }
        if is_local(&account_id) {
            let id = hex::encode(rand::random::<[u8; 6]>());
            let store = self.store.lock().unwrap();
            store.ensure_local_calendar(LOCAL_ACCOUNT, &id, &name, &color_hex)?;
            return Ok(source(LOCAL_ACCOUNT, &store.calendar(LOCAL_ACCOUNT, &id)?));
        }
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            return self.graph_make(&account_id, &graph, &name, &color_hex, false).await;
        }
        if let Some(ews) = self.ews_client(&account_id).await? {
            let made = ews.create_calendar(&name).await?;
            let remote = self.ews_list(&account_id, &ews).await?;
            let mut store = self.store.lock().unwrap();
            store.replace_calendars(&account_id, &remote)?;
            let made = store.calendars(&account_id)?.into_iter().find(|c| c.url == made || c.id == made).ok_or_else(|| MailError::NotFound { what: "calendar".into() })?;
            store.rename_calendar(&account_id, &made.id, &name, &color_hex)?;
            return Ok(source(&account_id, &store.calendar(&account_id, &made.id)?));
        }
        let client = self.caldav_client(&account_id).await?;
        let id = client.make_calendar(&name, &color_hex, false).await?;
        let remote = self.caldav_list(&account_id).await?;
        self.store.lock().unwrap().replace_calendars(&account_id, &remote)?;
        let made = self.store.lock().unwrap().calendar(&account_id, &id).or_else(|_| {
            self.store
                .lock()
                .unwrap()
                .calendars(&account_id)?
                .into_iter()
                .find(|c| c.name == name && c.events)
                .ok_or_else(|| MailError::NotFound { what: "calendar".into() })
        })?;
        Ok(source(&account_id, &made))
    }

    /// Name and colour of a calendar. On a server the server is asked; a calendar of the
    /// device is changed here.
    pub async fn calendar_update(&self, account_id: String, calendar_id: String, name: String, color_hex: String) -> Result<(), MailError> {
        let name = checked_name(&name)?;
        if is_subs(&account_id) || is_local(&account_id) {
            return self.store.lock().unwrap().rename_calendar(&account_id, &calendar_id, &name, &color_hex);
        }
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            // The colour stays on this device: Microsoft has only ten of its own.
            graph.rename_calendar(&calendar_id, &name).await?;
            return self.store.lock().unwrap().rename_calendar(&account_id, &calendar_id, &name, &color_hex);
        }
        if self.ews_client(&account_id).await?.is_some() {
            return Err(not_on_exchange());
        }
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        writable(&cal)?;
        self.caldav_client(&account_id).await?.update_calendar(&cal.id, &name, &color_hex).await?;
        self.store.lock().unwrap().rename_calendar(&account_id, &calendar_id, &name, &color_hex)
    }

    /// Delete a calendar with everything in it. The device's first calendar stays.
    pub async fn calendar_delete(&self, account_id: String, calendar_id: String) -> Result<(), MailError> {
        if is_local(&account_id) {
            if calendar_id == LOCAL_CALENDAR {
                return Err(MailError::Protocol { message: "the first calendar stays".into() });
            }
            return self.store.lock().unwrap().remove_calendar(LOCAL_ACCOUNT, &calendar_id);
        }
        if is_subs(&account_id) {
            return self.calendar_unsubscribe(calendar_id);
        }
        if let Some((graph, _)) = self.graph_client(&account_id)? {
            graph.remove_list(&calendar_id, false).await?;
            return self.store.lock().unwrap().remove_calendar(&account_id, &calendar_id);
        }
        if self.ews_client(&account_id).await?.is_some() {
            return Err(not_on_exchange());
        }
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        self.caldav_client(&account_id).await?.remove_calendar(&cal.id).await?;
        self.store.lock().unwrap().remove_calendar(&account_id, &calendar_id)
    }

    /// What the server says about a calendar's sharing: the people, whether it is somebody else's,
    /// whether it is public. For a calendar of the device, a feed or an Exchange mailbox nothing is
    /// supported.
    pub async fn calendar_sharing(&self, account_id: String, calendar_id: String) -> Result<CalendarSharing, MailError> {
        let none = CalendarSharing {
            supported: false,
            publish_supported: false,
            shared_with_me: false,
            owner: String::new(),
            public_url: String::new(),
            people: Vec::new(),
        };
        if is_local(&account_id) || is_subs(&account_id) || self.graph_client(&account_id)?.is_some() || self.ews_client(&account_id).await?.is_some() {
            return Ok(none);
        }
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        let info = self.caldav_client(&account_id).await?.sharing(&cal.id).await?;
        Ok(CalendarSharing {
            supported: info.supported,
            publish_supported: info.publish_supported,
            shared_with_me: info.shared_with_me,
            owner: info.owner,
            public_url: info.public_url,
            people: info
                .people
                .into_iter()
                .map(|s| CalendarSharee { address: s.address, name: s.name, status: s.status, read_only: s.read_only })
                .collect(),
        })
    }

    /// Make a server's calendar public at a link, or private again. Returns the link (empty when private).
    pub async fn calendar_publish(&self, account_id: String, calendar_id: String, on: bool) -> Result<String, MailError> {
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        let client = self.caldav_client(&account_id).await?;
        client.publish(&cal.id, on).await?;
        Ok(client.sharing(&cal.id).await?.public_url)
    }

    /// Invite someone to a server's calendar.
    pub async fn calendar_share(&self, account_id: String, calendar_id: String, address: String, read_only: bool) -> Result<(), MailError> {
        let address = address.trim().to_string();
        // An address; on a server that knows people by name (Nextcloud) a user name will do.
        if address.is_empty() || address.contains(char::is_whitespace) {
            return Err(MailError::Protocol { message: "that is not an address".into() });
        }
        if is_local(&account_id) || is_subs(&account_id) || self.graph_client(&account_id)?.is_some() || self.ews_client(&account_id).await?.is_some() {
            return Err(MailError::Protocol { message: "only a calendar on a calendar server can be shared".into() });
        }
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        writable(&cal)?;
        self.caldav_client(&account_id).await?.share(&cal.id, &address, read_only).await
    }

    /// Stop sharing a server's calendar with someone.
    pub async fn calendar_unshare(&self, account_id: String, calendar_id: String, address: String) -> Result<(), MailError> {
        let cal = self.store.lock().unwrap().calendar(&account_id, &calendar_id)?;
        self.caldav_client(&account_id).await?.unshare(&cal.id, &address).await
    }

    /// Every event of a calendar as last read from its server, into a calendar on this device, file by file and unchanged:
    /// repeats with their changed turns, alerts, notes and people. Read the whole of it first (`calendar_sync_events`).
    pub fn calendar_copy_to_local(&self, account_id: String, calendar_id: String, to_calendar_id: String) -> Result<CalendarCopied, MailError> {
        if is_local(&account_id) {
            return Err(MailError::Protocol { message: "the calendar is on this device already".into() });
        }
        let uid_of = |ics: &str| ical::parse_events(ics).into_iter().map(|e| e.uid.trim().to_string()).find(|u| !u.is_empty());
        let store = self.store.lock().unwrap();
        store.calendar(LOCAL_ACCOUNT, &to_calendar_id)?;
        let mut there: std::collections::HashSet<String> =
            store.calendar_all_files(LOCAL_ACCOUNT, &to_calendar_id)?.iter().filter_map(|f| uid_of(&f.ics)).collect();
        let mut out = CalendarCopied { copied: 0, already: 0 };
        store.at_once(|store| {
            for f in store.calendar_all_files(&account_id, &calendar_id)? {
                let Some(uid) = uid_of(&f.ics) else { continue };
                if !there.insert(uid.clone()) {
                    out.already += 1;
                    continue;
                }
                store.put_calendar_file(LOCAL_ACCOUNT, &to_calendar_id, &format!("local/{}", file_name(&uid)), "", &f.ics)?;
                out.copied += 1;
            }
            Ok(out)
        })
    }

    /// What a calendar file holds from `from_unix` to `to_unix`, without keeping any of it: for a calendar
    /// that takes events one at a time and no files.
    pub fn calendar_file_contents(&self, ics: String, from_unix: i64, to_unix: i64) -> CalendarFileContents {
        let events = ical::parse_events(&ics);
        let nowhere = StoredCalendar { id: String::new(), url: String::new(), name: String::new(), color: String::new(), read_only: false, ctag: String::new(), position: 0, covered_from: 0, covered_to: 0, events: true, todos: false };
        let read = |i: &ical::Instance| record("", &nowhere, "", "", &events, i);
        let series = events.iter().enumerate().filter(|(_, e)| e.recurrence_id.is_none() && e.rrule.is_some());
        CalendarFileContents {
            series: series
                .filter_map(|(event, e)| e.first().map(|o| read(&ical::Instance { event, start: o.start, end: o.end, all_day: o.all_day, recurrence: Some(o.start), repeats: true })))
                .collect(),
            turns: ical::expand(&events, from_unix, to_unix).iter().filter(|i| events[i.event].status != "CANCELLED").map(read).collect(),
        }
    }

    /// The calendar as one `.ics` file, to send or keep. Empty for a feed, which already has one.
    pub fn calendar_export(&self, account_id: String, calendar_id: String) -> Result<String, MailError> {
        let files = self.store.lock().unwrap().calendar_all_files(&account_id, &calendar_id)?;
        let mut out = String::from("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//gryonix//gryonixMail//EN\r\n");
        for f in files {
            for line in f.ics.replace("\r\n", "\n").split('\n') {
                // The wrapper of every file is dropped; what is inside it (events, zones) stays.
                if matches!(line, "BEGIN:VCALENDAR" | "END:VCALENDAR" | "VERSION:2.0") || line.starts_with("PRODID:") {
                    continue;
                }
                if !line.is_empty() {
                    out.push_str(line);
                    out.push_str("\r\n");
                }
            }
        }
        out.push_str("END:VCALENDAR\r\n");
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn local_calendars_come_and_go() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let made = engine.calendar_create(LOCAL_ACCOUNT.into(), "Work".into(), "#FF9500".into()).await.unwrap();
        assert_eq!(made.name, "Work");
        assert!(made.events);
        let list = engine.calendar_cached_calendars(LOCAL_ACCOUNT.into()).unwrap();
        assert!(list.iter().any(|c| c.id == made.id));
        // The app's first calendar stays first, whatever the names sort like.
        assert_eq!(list[0].id, "main");

        engine.calendar_update(LOCAL_ACCOUNT.into(), made.id.clone(), "Job".into(), "#34C759".into()).await.unwrap();
        let list = engine.calendar_cached_calendars(LOCAL_ACCOUNT.into()).unwrap();
        let again = list.iter().find(|c| c.id == made.id).unwrap();
        assert_eq!((again.name.as_str(), again.color_hex.as_str()), ("Job", "#34C759"));

        assert!(engine.calendar_delete(LOCAL_ACCOUNT.into(), "main".into()).await.is_err());
        engine.calendar_delete(LOCAL_ACCOUNT.into(), made.id.clone()).await.unwrap();
        assert!(!engine.calendar_cached_calendars(LOCAL_ACCOUNT.into()).unwrap().iter().any(|c| c.id == made.id));
        assert!(engine.calendar_create(LOCAL_ACCOUNT.into(), "  ".into(), String::new()).await.is_err());
    }

    #[tokio::test]
    async fn a_calendar_of_a_server_is_copied_whole_and_once() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let made = engine.calendar_create(LOCAL_ACCOUNT.into(), "Home".into(), "#FF9500".into()).await.unwrap();
        let event = |uid: &str, day: &str, more: &str| {
            format!("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:{uid}\r\nDTSTART:{day}T100000Z\r\nDTEND:{day}T110000Z\r\nSUMMARY:{uid}\r\n{more}END:VEVENT\r\nEND:VCALENDAR\r\n")
        };
        {
            let store = engine.store.lock().unwrap();
            store.put_calendar_file("icloud", "/home/", "/home/a.ics", "1", &event("a", "19990105", "")).unwrap();
            store.put_calendar_file("icloud", "/home/", "/home/b.ics", "1", &event("b", "20270105", "RRULE:FREQ=WEEKLY;COUNT=3\r\nEXDATE:20270112T100000Z\r\n")).unwrap();
        }
        let copy = || engine.calendar_copy_to_local("icloud".into(), "/home/".into(), made.id.clone());
        assert_eq!(copy().unwrap(), CalendarCopied { copied: 2, already: 0 });
        assert_eq!(copy().unwrap(), CalendarCopied { copied: 0, already: 2 });
        // The old one is there, and the series without the turn that was taken out.
        let all = engine.calendar_cached_events(LOCAL_ACCOUNT.into(), vec![made.id.clone()], 0, 4_000_000_000).unwrap();
        assert_eq!(all.iter().filter(|e| e.title == "a").count(), 1);
        assert_eq!(all.iter().filter(|e| e.title == "b").count(), 2);
        assert!(engine.calendar_copy_to_local("icloud".into(), "/home/".into(), "none".into()).is_err());
        assert!(engine.calendar_copy_to_local(LOCAL_ACCOUNT.into(), "main".into(), made.id.clone()).is_err());
    }

    #[test]
    fn a_file_is_read_and_not_kept() {
        let engine = MailEngine::new(":memory:".into()).unwrap();
        let ics = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:a\r\nDTSTART:20270105T100000Z\r\nDTEND:20270105T110000Z\r\nSUMMARY:Choir\r\nRRULE:FREQ=WEEKLY;COUNT=4\r\nEXDATE:20270105T100000Z\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:a\r\nRECURRENCE-ID:20270112T100000Z\r\nDTSTART:20270112T150000Z\r\nDTEND:20270112T160000Z\r\nSUMMARY:Choir, later\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:b\r\nDTSTART:20270106T100000Z\r\nDTEND:20270106T110000Z\r\nSUMMARY:Once\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
        let read = engine.calendar_file_contents(ics.into(), 0, 4_000_000_000);
        // The series begins on its own first day, though that turn was deleted.
        let first = 1_799_143_200;
        assert_eq!(read.series.iter().map(|s| (s.title.as_str(), s.start_unix)).collect::<Vec<_>>(), [("Choir", first)]);
        let turns: Vec<_> = read.turns.iter().map(|t| (t.title.as_str(), t.start_unix, t.recurrence_id_unix)).collect();
        let week = 7 * 86_400;
        assert_eq!(turns, [("Once", first + 86_400, None), ("Choir, later", first + week + 18_000, Some(first + week)), ("Choir", first + 2 * week, Some(first + 2 * week)), ("Choir", first + 3 * week, Some(first + 3 * week))]);
    }

    #[test]
    fn invite_answer_lists_the_people() {
        let xml = r#"<d:multistatus xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/"><d:response><d:href>/c/</d:href><d:propstat><d:prop>
<cs:invite>
<cs:organizer><d:href>mailto:me@x.org</d:href></cs:organizer>
<cs:user><d:href>mailto:bob@x.org</d:href><cs:common-name>Bob</cs:common-name><cs:invite-accepted/><cs:access><cs:read-write/></cs:access></cs:user>
<cs:user><d:href>mailto:eve@x.org</d:href><cs:invite-noresponse/><cs:access><cs:read/></cs:access></cs:user>
</cs:invite></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>"#;
        let list = crate::caldav::sharees_of_for_tests(xml);
        assert_eq!(list.len(), 2);
        assert_eq!((list[0].address.as_str(), list[0].name.as_str(), list[0].status.as_str(), list[0].read_only), ("bob@x.org", "Bob", "accepted", false));
        assert_eq!((list[1].status.as_str(), list[1].read_only), ("invited", true));
    }
}
