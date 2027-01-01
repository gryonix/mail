//! Calendars through the whole engine against an in-process CalDAV server:
//! discovery (a redirect from `/.well-known/caldav`, the principal, the
//! calendar home), the calendar list, events in a window with repeats, the
//! cache, and writes with ETag rules. The server keeps its files in memory
//! and answers like a real one would (412 for a stale `If-Match`, 207 bodies);
//! nothing here touches a real server.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use base64::Engine as _;
use gryonixmailcore::{
    calendar_is_conflict, AccountConfig, CalendarEventInput, CalendarEventRecord, CalendarScope, MailEngine, MailError,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio_rustls::rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use tokio_rustls::rustls::ServerConfig;
use tokio_rustls::TlsAcceptor;

const HOME: &str = "/dav/cal/me/";
const WORK: &str = "/dav/cal/me/work/";
const HOLIDAYS: &str = "/dav/cal/me/holidays/";

#[derive(Default)]
struct State {
    /// path → (etag number, ics)
    files: BTreeMap<String, (u64, String)>,
    counter: u64,
    ctag: u64,
    log: Vec<String>,
    /// Answer a calendar query with the files' marks only.
    withhold_data: bool,
    /// Do not send an ETag after a PUT.
    no_etag_on_put: bool,
    /// Answer the well-known address with a redirect to another host.
    redirect_elsewhere: bool,
    /// The server writes to organisers itself; with this status, when it is not empty.
    schedules: Option<&'static str>,
    /// The work calendar keeps reminders too.
    todos: bool,
}

#[derive(Clone)]
struct Mock {
    url: String,
    state: Arc<Mutex<State>>,
}

impl Mock {
    fn put_file(&self, path: &str, ics: &str) {
        let mut s = self.state.lock().unwrap();
        s.counter += 1;
        s.ctag += 1;
        let n = s.counter;
        s.files.insert(path.to_string(), (n, ics.to_string()));
    }

    fn remove_file(&self, path: &str) {
        let mut s = self.state.lock().unwrap();
        s.ctag += 1;
        s.files.remove(path);
    }

    fn file(&self, path: &str) -> Option<String> {
        self.state.lock().unwrap().files.get(path).map(|f| f.1.clone())
    }

    fn requests(&self) -> Vec<String> {
        self.state.lock().unwrap().log.clone()
    }

    fn count(&self, what: &str) -> usize {
        self.requests().iter().filter(|r| r.starts_with(what)).count()
    }
}

fn xml(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

fn multistatus(inner: &str) -> String {
    format!("<?xml version=\"1.0\"?><d:multistatus xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\" xmlns:a=\"http://apple.com/ns/ical/\" xmlns:cs=\"http://calendarserver.org/ns/\">{inner}</d:multistatus>")
}

fn prop_response(href: &str, props: &str) -> String {
    format!("<d:response><d:href>{href}</d:href><d:propstat><d:prop>{props}</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>")
}

type Reply = (u16, Vec<(String, String)>, String);

fn reply(status: u16, body: String) -> Reply {
    (status, vec![("content-type".into(), "application/xml".into())], body)
}

fn with_etag(mut r: Reply, n: u64) -> Reply {
    r.1.push(("etag".into(), format!("\"{n}\"")));
    r
}

fn header<'a>(req: &'a str, name: &str) -> Option<&'a str> {
    req.split("\r\n\r\n").next()?.lines().skip(1).find_map(|l| {
        let (k, v) = l.split_once(':')?;
        k.trim().eq_ignore_ascii_case(name).then_some(v.trim())
    })
}

fn route(state: &Arc<Mutex<State>>, req: &str) -> Reply {
    let line = req.lines().next().unwrap_or("");
    let mut parts = line.split_whitespace();
    let (method, path) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""));
    let body = req.split("\r\n\r\n").nth(1).unwrap_or("");
    let mut s = state.lock().unwrap();
    s.log.push(format!("{method} {path} | {}", req.replace("\r\n", " / ")));

    let expected = format!("Basic {}", base64::engine::general_purpose::STANDARD.encode("me:secret"));
    if header(req, "authorization") != Some(expected.as_str()) {
        return (401, vec![("www-authenticate".into(), "Basic realm=\"dav\"".into())], String::new());
    }

    match (method, path) {
        ("PROPFIND", "/.well-known/caldav") => {
            if s.redirect_elsewhere {
                // `localhost` and `127.0.0.1` are one machine but two sites.
                let port = header(req, "host").and_then(|h| h.rsplit(':').next()).unwrap_or("0").to_string();
                return (301, vec![("location".into(), format!("http://localhost:{port}/dav/"))], String::new());
            }
            (301, vec![("location".into(), "/dav/".into())], String::new())
        }
        ("PROPFIND", "/dav/") => reply(
            207,
            multistatus(&prop_response("/dav/", "<d:current-user-principal><d:href>/dav/principals/me/</d:href></d:current-user-principal>")),
        ),
        ("PROPFIND", "/dav/principals/me/") => reply(
            207,
            multistatus(&prop_response("/dav/principals/me/", &format!("<c:calendar-home-set><d:href>{HOME}</d:href></c:calendar-home-set>"))),
        ),
        ("PROPFIND", HOME) => {
            let ctag = s.ctag;
            let todo = if s.todos { "<c:comp name=\"VTODO\"/>" } else { "" };
            let work = prop_response(
                WORK,
                &format!(
                    "<d:resourcetype><d:collection/><c:calendar/></d:resourcetype><d:displayname>Work</d:displayname>\
<a:calendar-color>#336699FF</a:calendar-color><a:calendar-order>1</a:calendar-order>\
<c:supported-calendar-component-set><c:comp name=\"VEVENT\"/>{todo}</c:supported-calendar-component-set>\
<d:current-user-privilege-set><d:privilege><d:all/></d:privilege></d:current-user-privilege-set>\
<cs:getctag>c{ctag}</cs:getctag>"
                ),
            );
            let holidays = prop_response(
                HOLIDAYS,
                "<d:resourcetype><d:collection/><c:calendar/></d:resourcetype><d:displayname>Holidays</d:displayname>\
<a:calendar-order>2</a:calendar-order>\
<c:supported-calendar-component-set><c:comp name=\"VEVENT\"/></c:supported-calendar-component-set>\
<d:current-user-privilege-set><d:privilege><d:read/></d:privilege></d:current-user-privilege-set><cs:getctag>h1</cs:getctag>",
            );
            let home = prop_response(HOME, "<d:resourcetype><d:collection/></d:resourcetype>");
            reply(207, multistatus(&format!("{home}{work}{holidays}")))
        }
        ("REPORT", p) if p == WORK => {
            if body.contains("calendar-multiget") {
                let mut out = String::new();
                for (path, (n, ics)) in s.files.iter() {
                    if body.contains(path.as_str()) {
                        out += &prop_response(path, &format!("<d:getetag>\"{n}\"</d:getetag><c:calendar-data>{}</c:calendar-data>", xml(ics)));
                    }
                }
                return reply(207, multistatus(&out));
            }
            let expand = body.contains("<c:expand");
            let mut out = String::new();
            for (path, (n, ics)) in s.files.iter().filter(|(p, _)| p.starts_with(WORK)) {
                if s.withhold_data {
                    out += &prop_response(path, &format!("<d:getetag>\"{n}\"</d:getetag>"));
                    continue;
                }
                // A rule a client may not know: this server writes it out itself.
                let data = if expand && ics.contains("BYWEEKNO") {
                    "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:weekno\r\nRECURRENCE-ID:20261210T090000Z\r\nDTSTART:20261210T090000Z\r\nDTEND:20261210T100000Z\r\nSUMMARY:Odd rule\r\nEND:VEVENT\r\n\
BEGIN:VEVENT\r\nUID:weekno\r\nRECURRENCE-ID:20261217T090000Z\r\nDTSTART:20261217T090000Z\r\nDTEND:20261217T100000Z\r\nSUMMARY:Odd rule\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
                        .to_string()
                } else {
                    ics.clone()
                };
                out += &prop_response(path, &format!("<d:getetag>\"{n}\"</d:getetag><c:calendar-data>{}</c:calendar-data>", xml(&data)));
            }
            // The collection itself, listed beside its files as some servers do.
            out += &prop_response(WORK, "<d:getetag>\"collection\"</d:getetag>");
            reply(207, multistatus(&out))
        }
        ("OPTIONS", _) => {
            let dav = if s.schedules.is_some() { "1, 3, calendar-access, calendar-auto-schedule" } else { "1, 3, calendar-access" };
            (200, vec![("dav".into(), dav.into())], String::new())
        }
        ("REPORT", p) if p == HOLIDAYS => reply(207, multistatus("")),
        ("PROPFIND", p) if p.starts_with(WORK) => match s.files.get(p) {
            Some((n, _)) => reply(207, multistatus(&prop_response(p, &format!("<d:getetag>\"{n}\"</d:getetag>")))),
            None => reply(404, String::new()),
        },
        ("GET", p) if p.starts_with(WORK) => match s.files.get(p) {
            Some((n, ics)) => with_etag((200, vec![("content-type".into(), "text/calendar".into())], ics.clone()), *n),
            None => reply(404, String::new()),
        },
        ("PUT", p) if p.starts_with(WORK) => {
            let exists = s.files.get(p).map(|f| f.0);
            if header(req, "if-none-match") == Some("*") && exists.is_some() {
                return reply(412, String::new());
            }
            if let Some(want) = header(req, "if-match") {
                if exists.map(|n| format!("\"{n}\"")) != Some(want.to_string()) {
                    return reply(412, String::new());
                }
            }
            s.counter += 1;
            s.ctag += 1;
            let n = s.counter;
            let kept = match s.schedules {
                Some(st) if !st.is_empty() => body.replace("ORGANIZER;", &format!("ORGANIZER;SCHEDULE-STATUS=\"{st}\";")),
                _ => body.to_string(),
            };
            s.files.insert(p.to_string(), (n, kept));
            let status = if exists.is_some() { 204 } else { 201 };
            if s.no_etag_on_put {
                return reply(status, String::new());
            }
            with_etag(reply(status, String::new()), n)
        }
        ("DELETE", p) if p.starts_with(WORK) => {
            let Some((n, _)) = s.files.get(p).cloned() else { return reply(404, String::new()) };
            if let Some(want) = header(req, "if-match") {
                if want != format!("\"{n}\"") {
                    return reply(412, String::new());
                }
            }
            s.files.remove(p);
            s.ctag += 1;
            reply(204, String::new())
        }
        _ => reply(404, String::new()),
    }
}

async fn handle<S: AsyncReadExt + AsyncWriteExt + Unpin>(mut sock: S, state: Arc<Mutex<State>>) {
    let mut buf = vec![0u8; 1 << 20];
    let mut got = 0;
    loop {
        let n = sock.read(&mut buf[got..]).await.unwrap_or(0);
        if n == 0 {
            break;
        }
        got += n;
        let text = String::from_utf8_lossy(&buf[..got]).to_string();
        if let Some(end) = text.find("\r\n\r\n") {
            let len = text[..end]
                .lines()
                .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0)))
                .unwrap_or(0);
            if got >= end + 4 + len {
                break;
            }
        }
    }
    let req = String::from_utf8_lossy(&buf[..got]).to_string();
    let (status, headers, body) = route(&state, &req);
    let mut out = format!("HTTP/1.1 {status} X\r\n");
    for (k, v) in headers {
        out += &format!("{k}: {v}\r\n");
    }
    out += &format!("content-length: {}\r\nconnection: close\r\n\r\n{body}", body.len());
    let _ = sock.write_all(out.as_bytes()).await;
    let _ = sock.shutdown().await;
}

async fn serve() -> Mock {
    serve_with(None).await
}

/// The server, on plain HTTP or (given an acceptor) on HTTPS with that certificate.
async fn serve_with(tls: Option<TlsAcceptor>) -> Mock {
    let state = Arc::new(Mutex::new(State { counter: 100, ctag: 1, ..Default::default() }));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let url = if tls.is_some() { format!("https://localhost:{port}") } else { format!("http://127.0.0.1:{port}") };
    let shared = state.clone();
    tokio::spawn(async move {
        loop {
            let Ok((sock, _)) = listener.accept().await else { return };
            let state = shared.clone();
            let tls = tls.clone();
            tokio::spawn(async move {
                match tls {
                    Some(acceptor) => {
                        if let Ok(stream) = acceptor.accept(sock).await {
                            handle(stream, state).await;
                        }
                    }
                    None => handle(sock, state).await,
                }
            });
        }
    });
    Mock { url, state }
}

// MARK: - Fixtures

fn utc(y: i32, mo: u32, d: u32, h: u32, mi: u32) -> i64 {
    chrono_free_unix(y, mo, d, h, mi)
}

/// Days from civil, so the test needs no date library.
fn chrono_free_unix(y: i32, m: u32, d: u32, h: u32, mi: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y } as i64;
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m as i64 + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    days * 86_400 + h as i64 * 3600 + mi as i64 * 60
}

const DENTIST: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:dentist\r\nSEQUENCE:2\r\nSUMMARY:Dentist\r\nDESCRIPTION:Bring the card\r\nLOCATION:Main St 4\r\nDTSTART:20261216T100000Z\r\nDTEND:20261216T110000Z\r\nATTENDEE;CN=Dr Who:mailto:who@x.org\r\nX-KEEP:me\r\nBEGIN:VALARM\r\nTRIGGER:-PT30M\r\nACTION:DISPLAY\r\nDESCRIPTION:alarm\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

const STANDUP: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:standup\r\nSUMMARY:Standup\r\nDTSTART:20261207T080000Z\r\nDTEND:20261207T081500Z\r\nRRULE:FREQ=WEEKLY;BYDAY=MO;COUNT=10\r\nEND:VEVENT\r\n\
BEGIN:VEVENT\r\nUID:standup\r\nSUMMARY:Standup (Tuesday this week)\r\nRECURRENCE-ID:20261214T080000Z\r\nDTSTART:20261215T080000Z\r\nDTEND:20261215T081500Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

const HOLIDAY: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:holiday\r\nSUMMARY:Holiday\r\nDTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261227\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

const LONG_AGO: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:old\r\nSUMMARY:Long ago\r\nDTSTART:20250101T100000Z\r\nDTEND:20250101T110000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

const ODD: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:weekno\r\nSUMMARY:Odd rule\r\nDTSTART:20261203T090000Z\r\nDTEND:20261203T100000Z\r\nRRULE:FREQ=YEARLY;BYWEEKNO=50\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

fn seed(m: &Mock) {
    m.put_file(&format!("{WORK}dentist.ics"), DENTIST);
    m.put_file(&format!("{WORK}standup.ics"), STANDUP);
    m.put_file(&format!("{WORK}holiday.ics"), HOLIDAY);
    m.put_file(&format!("{WORK}old.ics"), LONG_AGO);
}

fn config(m: &Mock) -> AccountConfig {
    AccountConfig {
        id: "c".into(),
        email: "me@example.org".into(),
        display_name: "Me".into(),
        login: "me".into(),
        jmap_url: m.url.clone(),
        use_calendar: true,
        ..Default::default()
    }
}

fn engine(m: &Mock) -> Arc<MailEngine> {
    let e = MailEngine::new(":memory:".into()).unwrap();
    e.store_account_for_test(config(m)).unwrap();
    e.unlock("c".into(), "secret".into());
    e
}

const DEC_FROM: fn() -> i64 = || utc(2026, 12, 1, 0, 0);
const DEC_TO: fn() -> i64 = || utc(2027, 1, 1, 0, 0);

async fn work_events(e: &Arc<MailEngine>) -> Vec<CalendarEventRecord> {
    e.calendar_sync_events("c".into(), vec![WORK.into()], DEC_FROM(), DEC_TO()).await.unwrap()
}

fn titles(list: &[CalendarEventRecord]) -> Vec<String> {
    list.iter().map(|r| format!("{} {}", r.start_unix, r.title)).collect()
}

fn input(title: &str, start: i64, end: i64) -> CalendarEventInput {
    CalendarEventInput {
        calendar_id: WORK.into(),
        href: String::new(),
        etag: String::new(),
        uid: String::new(),
        title: title.into(),
        location: String::new(),
        notes: String::new(),
        url: String::new(),
        start_unix: start,
        end_unix: end,
        all_day: false,
        time_zone: String::new(),
        rrule: None,
        recurrence_id_unix: None,
        alarm_minutes: None,
        travel_minutes: None,
        attachments_add: vec![],
        attachments_remove: vec![], shows_free: None, alarm2_minutes: None, is_private: None,
    }
}

fn is_conflict(e: &MailError) -> bool {
    matches!(e, MailError::Protocol { message } if calendar_is_conflict(message.clone()))
}

// MARK: - Discovery and calendars

#[tokio::test(flavor = "multi_thread")]
async fn the_server_is_found_through_the_well_known_redirect_and_the_principal() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    let list = e.calendar_sync_calendars("c".into()).await.unwrap();
    assert_eq!(list.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), vec!["Work", "Holidays"]);
    assert_eq!(list[0].id, WORK);
    assert_eq!(list[0].color_hex, "#336699");
    assert!(!list[0].read_only);
    assert!(list[1].read_only);
    // The redirected PROPFIND kept its verb: the next request is a PROPFIND of /dav/, not a GET.
    let log = m.requests();
    assert!(log[0].starts_with("PROPFIND /.well-known/caldav"));
    assert!(log[1].starts_with("PROPFIND /dav/ "), "{}", log[1]);
    assert!(log[1].contains("current-user-principal"), "the body went along");
    assert!(log.iter().any(|r| r.starts_with("PROPFIND /dav/principals/me/")));
    // Basic with the account's login.
    assert!(log.iter().all(|r| r.to_lowercase().contains("authorization: basic")));
    // The cache answers the same without the network.
    let before = m.requests().len();
    let cached = e.calendar_cached_calendars("c".into()).unwrap();
    assert_eq!(cached.len(), 2);
    assert_eq!(m.requests().len(), before);
    // And the home is remembered: a second look does not rediscover.
    e.calendar_sync_calendars("c".into()).await.unwrap();
    assert_eq!(m.count("PROPFIND /.well-known"), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_wrong_password_is_an_auth_error_and_the_cache_is_untouched() {
    let m = serve().await;
    let e = MailEngine::new(":memory:".into()).unwrap();
    let err = e.calendar_verify(config(&m), "wrong".into()).await.unwrap_err();
    assert!(matches!(err, MailError::Auth { .. }), "{err:?}");
    // With the right one the check lists the calendars and writes nothing.
    let ok = e.calendar_verify(config(&m), "secret".into()).await.unwrap();
    assert_eq!(ok.len(), 2);
    assert!(e.calendar_cached_calendars("c".into()).unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn the_password_is_not_sent_to_another_site_by_a_redirect() {
    let m = serve().await;
    m.state.lock().unwrap().redirect_elsewhere = true;
    let e = engine(&m);
    let err = e.calendar_sync_calendars("c".into()).await.unwrap_err();
    // The other site was asked without the password, and said so.
    assert!(matches!(err, MailError::Auth { .. } | MailError::NotFound { .. }), "{err:?}");
    let asked_elsewhere: Vec<String> = m.requests().into_iter().filter(|r| r.to_lowercase().contains("host: localhost")).collect();
    assert!(!asked_elsewhere.is_empty(), "the redirect was followed");
    assert!(asked_elsewhere.iter().all(|r| !r.to_lowercase().contains("authorization")), "{asked_elsewhere:?}");
}

// MARK: - Reading

#[tokio::test(flavor = "multi_thread")]
async fn events_in_a_window_come_with_repeats_changes_and_whole_days() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    let holiday = events.iter().find(|r| r.title == "Holiday").expect("the whole-day event");
    assert!(holiday.all_day);
    // Three days, on the clock of whoever runs this.
    assert!((holiday.end_unix - holiday.start_unix - 3 * 86400).abs() <= 3600);
    let got: Vec<(&str, i64)> = events.iter().map(|r| (r.title.as_str(), r.start_unix)).collect();
    assert_eq!(got, sorted_expected(holiday.start_unix));

    // What the app needs to word and to edit them.
    let standup = events.iter().find(|r| r.title == "Standup").unwrap();
    assert!(standup.has_repeat && standup.is_instance);
    assert_eq!(standup.rrule, "FREQ=WEEKLY;BYDAY=MO;COUNT=10");
    assert_eq!((standup.repeat_freq.as_str(), standup.repeat_interval), ("weekly", 1));
    assert_eq!(standup.recurrence_id_unix, Some(utc(2026, 12, 7, 8, 0)));
    // The changed one remembers the Monday it replaced.
    let moved = events.iter().find(|r| r.title.contains("Tuesday")).unwrap();
    assert_eq!(moved.recurrence_id_unix, Some(utc(2026, 12, 14, 8, 0)));
    assert_eq!(moved.rrule, "FREQ=WEEKLY;BYDAY=MO;COUNT=10");
    let dentist = events.iter().find(|r| r.title == "Dentist").unwrap();
    assert!(!dentist.has_repeat && !dentist.is_instance && dentist.recurrence_id_unix.is_none());
    assert_eq!((dentist.location.as_str(), dentist.notes.as_str()), ("Main St 4", "Bring the card"));
    assert_eq!(dentist.href, format!("{WORK}dentist.ics"));
    assert_eq!(dentist.etag, "\"101\"");
    assert!(!dentist.read_only);
    // ids tell the occurrences of one series apart.
    let mut ids: Vec<&str> = events.iter().map(|r| r.id.as_str()).collect();
    ids.sort();
    ids.dedup();
    assert_eq!(ids.len(), events.len());
    // The collection listed beside its files is not an event, and the file
    // outside the window is not in the answer.
    assert!(events.iter().all(|r| r.title != "Long ago"));
}

/// What the December window holds, in order of time (the whole-day event's
/// start is on the clock of whoever runs the test, so it is passed in).
fn sorted_expected(holiday: i64) -> Vec<(&'static str, i64)> {
    let mut v = vec![
        ("Standup", utc(2026, 12, 7, 8, 0)),
        ("Standup (Tuesday this week)", utc(2026, 12, 15, 8, 0)),
        ("Dentist", utc(2026, 12, 16, 10, 0)),
        ("Standup", utc(2026, 12, 21, 8, 0)),
        ("Holiday", holiday),
        ("Standup", utc(2026, 12, 28, 8, 0)),
    ];
    v.sort_by_key(|x| x.1);
    v
}

#[tokio::test(flavor = "multi_thread")]
async fn the_cache_answers_alone_and_an_unchanged_calendar_is_not_asked_again() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    // Nothing yet: the cache is empty, not an error.
    assert!(e.calendar_cached_events("c".into(), vec![WORK.into()], DEC_FROM(), DEC_TO()).unwrap().is_empty());
    let fresh = work_events(&e).await;
    assert_eq!(m.count("REPORT"), 1);

    let before = m.requests().len();
    let cached = e.calendar_cached_events("c".into(), vec![WORK.into()], DEC_FROM(), DEC_TO()).unwrap();
    assert_eq!(titles(&cached), titles(&fresh));
    assert_eq!(m.requests().len(), before, "a cached read touches no network");
    // A repeating event is right in a month never asked for, from the same cached file.
    let jan = e.calendar_cached_events("c".into(), vec![WORK.into()], utc(2027, 1, 1, 0, 0), utc(2027, 2, 1, 0, 0)).unwrap();
    assert_eq!(jan.iter().filter(|r| r.title == "Standup").count(), 4);

    // The server says nothing changed: the same window is not fetched again.
    let again = work_events(&e).await;
    assert_eq!(m.count("REPORT"), 1);
    assert_eq!(titles(&again), titles(&fresh));
    // A window outside what was fetched is.
    e.calendar_sync_events("c".into(), vec![WORK.into()], utc(2027, 1, 1, 0, 0), utc(2027, 2, 1, 0, 0)).await.unwrap();
    assert_eq!(m.count("REPORT"), 2);
}

#[tokio::test(flavor = "multi_thread")]
async fn changes_made_elsewhere_arrive_and_deletions_leave() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    assert_eq!(work_events(&e).await.iter().filter(|r| r.title == "Dentist").count(), 1);

    m.remove_file(&format!("{WORK}dentist.ics"));
    m.put_file(&format!("{WORK}new.ics"), &DENTIST.replace("dentist", "dinner").replace("Dentist", "Dinner"));
    let after = work_events(&e).await;
    assert!(after.iter().all(|r| r.title != "Dentist"));
    assert_eq!(after.iter().filter(|r| r.title == "Dinner").count(), 1);
    // The cache agrees.
    let cached = e.calendar_cached_events("c".into(), vec![WORK.into()], DEC_FROM(), DEC_TO()).unwrap();
    assert!(cached.iter().all(|r| r.title != "Dentist"));
    assert_eq!(m.count("REPORT"), 2);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_lists_files_without_their_content_is_asked_for_it() {
    let m = serve().await;
    seed(&m);
    m.state.lock().unwrap().withhold_data = true;
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    assert_eq!(events.len(), 6);
    assert_eq!(m.requests().iter().filter(|r| r.contains("calendar-multiget")).count(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_repeat_rule_this_side_cannot_expand_is_expanded_by_the_server() {
    let m = serve().await;
    m.put_file(&format!("{WORK}odd.ics"), ODD);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    assert_eq!(events.len(), 2, "{:?}", titles(&events));
    assert_eq!(events[0].start_unix, utc(2026, 12, 10, 9, 0));
    assert_eq!(events[1].start_unix, utc(2026, 12, 17, 9, 0));
    assert!(events.iter().all(|r| r.is_instance));
    // Only then was `expand` asked of the server.
    assert_eq!(m.requests().iter().filter(|r| r.contains("<c:expand")).count(), 1);
    // Without the server the cache shows it once rather than not at all.
    let cached = e.calendar_cached_events("c".into(), vec![WORK.into()], DEC_FROM(), DEC_TO()).unwrap();
    assert_eq!(cached.len(), 1);
}

// MARK: - Writing

#[tokio::test(flavor = "multi_thread")]
async fn a_new_event_is_written_once_and_read_back() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let start = utc(2026, 12, 18, 17, 0);
    let mut new = input("Dinner, with; friends", start, start + 5400);
    new.location = "Café".into();
    new.notes = "Bring\nwine".into();
    let saved = e.calendar_save_event("c".into(), new, CalendarScope::AllEvents).await.unwrap();
    assert_eq!(saved.title, "Dinner, with; friends");
    assert_eq!((saved.start_unix, saved.end_unix), (start, start + 5400));
    assert!(saved.href.starts_with(WORK) && saved.href.ends_with(".ics"));
    assert_eq!(saved.etag, "\"105\"", "the server's own mark");
    let put = m.requests().into_iter().find(|r| r.starts_with("PUT")).unwrap();
    assert!(put.to_lowercase().contains("if-none-match: *"), "{put}");
    let stored = m.file(&saved.href).unwrap();
    assert!(stored.contains("SUMMARY:Dinner\\, with\\; friends"), "{stored}");
    // The cache has it, without asking again.
    let cached = e.calendar_cached_events("c".into(), vec![WORK.into()], DEC_FROM(), DEC_TO()).unwrap();
    assert!(cached.iter().any(|r| r.title == "Dinner, with; friends" && r.etag == saved.etag));
}

/// The organiser hears of an answer once: from the server when it writes by itself, else from the app.
#[tokio::test(flavor = "multi_thread")]
async fn an_answer_reaches_the_organiser_once() {
    let invite = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:inv-1\r\nDTSTAMP:20261201T080000Z\r\nDTSTART:20261218T090000Z\r\nDTEND:20261218T100000Z\r\nSUMMARY:Talk\r\nORGANIZER;CN=Boss:mailto:boss@x.org\r\nATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:me@x.org\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    for (schedules, ours) in [(None, true), (Some(""), false), (Some("1.2"), false), (Some("5.1"), true)] {
        let m = serve().await;
        m.state.lock().unwrap().schedules = schedules;
        let e = engine(&m);
        e.calendar_sync_calendars("c".into()).await.unwrap();
        let kept = e.calendar_import_invitation("c".into(), WORK.into(), invite.into()).await.unwrap();
        let a = e.calendar_respond("c".into(), WORK.into(), kept.href.clone(), vec!["me@x.org".into()], "ACCEPTED".into(), String::new()).await.unwrap();
        assert_eq!(!a.reply_ics.is_empty(), ours, "{schedules:?}");
        assert!(m.file(&kept.href).unwrap().contains("PARTSTAT=ACCEPTED"));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_sends_no_etag_after_a_put_is_asked_for_it() {
    let m = serve().await;
    seed(&m);
    m.state.lock().unwrap().no_etag_on_put = true;
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let saved = e.calendar_save_event("c".into(), input("Lunch", utc(2026, 12, 18, 11, 0), utc(2026, 12, 18, 12, 0)), CalendarScope::AllEvents).await.unwrap();
    assert!(saved.etag.starts_with('"'), "{}", saved.etag);
    assert_eq!(m.count("PROPFIND /dav/cal/me/work/"), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_edit_changes_the_event_and_keeps_what_the_app_does_not_show() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    let dentist = events.iter().find(|r| r.title == "Dentist").unwrap().clone();

    let mut edit = input("Dentist (moved)", utc(2026, 12, 17, 9, 0), utc(2026, 12, 17, 10, 0));
    edit.href = dentist.href.clone();
    edit.etag = dentist.etag.clone();
    edit.uid = dentist.uid.clone();
    edit.location = dentist.location.clone();
    let saved = e.calendar_save_event("c".into(), edit, CalendarScope::AllEvents).await.unwrap();
    assert_eq!(saved.title, "Dentist (moved)");
    assert_eq!(saved.start_unix, utc(2026, 12, 17, 9, 0));
    assert_ne!(saved.etag, dentist.etag);
    let put = m.requests().into_iter().find(|r| r.starts_with("PUT")).unwrap();
    assert!(put.to_lowercase().contains("if-match: \"101\""), "{put}");
    let stored = m.file(&dentist.href).unwrap();
    // Everything it does not own is as the server had it.
    for kept in ["ATTENDEE;CN=Dr Who:mailto:who@x.org", "X-KEEP:me", "TRIGGER:-PT30M", "DESCRIPTION:alarm", "SEQUENCE:3"] {
        assert!(stored.contains(kept), "{kept} lost:\n{stored}");
    }
    assert!(!stored.contains("Bring the card"), "the notes were cleared by the edit");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_change_made_elsewhere_meanwhile_is_a_conflict_not_an_overwrite() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    let dentist = events.iter().find(|r| r.title == "Dentist").unwrap().clone();
    // Someone else changes it.
    m.put_file(&dentist.href, &DENTIST.replace("Dentist", "Dentist (by someone else)"));

    let mut edit = input("Mine", utc(2026, 12, 17, 9, 0), utc(2026, 12, 17, 10, 0));
    edit.href = dentist.href.clone();
    edit.etag = dentist.etag.clone();
    let err = e.calendar_save_event("c".into(), edit, CalendarScope::AllEvents).await.unwrap_err();
    assert!(is_conflict(&err), "{err:?}");
    assert!(m.file(&dentist.href).unwrap().contains("by someone else"), "nothing was overwritten");
    // Deleting the stale version is refused the same way.
    let err = e
        .calendar_delete_event("c".into(), WORK.into(), dentist.href.clone(), dentist.etag.clone(), None, CalendarScope::AllEvents)
        .await
        .unwrap_err();
    assert!(is_conflict(&err), "{err:?}");
    assert!(m.file(&dentist.href).is_some());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_put_that_loses_the_race_is_a_conflict() {
    // The file changes between the read and the write: the server's 412 is what catches it.
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let start = utc(2026, 12, 18, 17, 0);
    let mut first = input("One", start, start + 3600);
    first.uid = "same-uid".into();
    e.calendar_save_event("c".into(), first, CalendarScope::AllEvents).await.unwrap();
    // The same uid again is the same address: `If-None-Match: *` says no.
    let mut second = input("Two", start, start + 3600);
    second.uid = "same-uid".into();
    let err = e.calendar_save_event("c".into(), second, CalendarScope::AllEvents).await.unwrap_err();
    assert!(is_conflict(&err), "{err:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_delete_removes_the_file_and_the_cache_row() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    let dentist = events.iter().find(|r| r.title == "Dentist").unwrap().clone();
    e.calendar_delete_event("c".into(), WORK.into(), dentist.href.clone(), dentist.etag.clone(), None, CalendarScope::AllEvents).await.unwrap();
    assert!(m.file(&dentist.href).is_none());
    let del = m.requests().into_iter().find(|r| r.starts_with("DELETE")).unwrap();
    assert!(del.to_lowercase().contains("if-match: \"101\""));
    let cached = e.calendar_cached_events("c".into(), vec![WORK.into()], DEC_FROM(), DEC_TO()).unwrap();
    assert!(cached.iter().all(|r| r.title != "Dentist"));
    // Deleting what is already gone is not an error.
    e.calendar_delete_event("c".into(), WORK.into(), dentist.href.clone(), String::new(), None, CalendarScope::AllEvents).await.unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn one_occurrence_of_a_series_can_be_changed_or_removed() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    let third = events.iter().find(|r| r.title == "Standup" && r.start_unix == utc(2026, 12, 21, 8, 0)).unwrap().clone();
    assert_eq!(third.recurrence_id_unix, Some(utc(2026, 12, 21, 8, 0)));

    // Change just this Monday.
    let mut edit = input("Standup (late)", utc(2026, 12, 21, 13, 0), utc(2026, 12, 21, 13, 15));
    edit.href = third.href.clone();
    edit.etag = third.etag.clone();
    edit.uid = third.uid.clone();
    edit.recurrence_id_unix = third.recurrence_id_unix;
    let saved = e.calendar_save_event("c".into(), edit, CalendarScope::ThisOne).await.unwrap();
    assert_eq!(saved.title, "Standup (late)");
    assert_eq!(saved.start_unix, utc(2026, 12, 21, 13, 0));
    assert_eq!(saved.recurrence_id_unix, Some(utc(2026, 12, 21, 8, 0)));
    let after = work_events(&e).await;
    assert_eq!(after.iter().filter(|r| r.title == "Standup").count(), 2, "the other Mondays are as they were");
    assert!(after.iter().any(|r| r.title == "Standup (late)"));
    assert!(!after.iter().any(|r| r.start_unix == utc(2026, 12, 21, 8, 0)));

    // Remove just the last Monday of the month.
    let last = after.iter().find(|r| r.title == "Standup" && r.start_unix == utc(2026, 12, 28, 8, 0)).unwrap().clone();
    e.calendar_delete_event("c".into(), WORK.into(), last.href.clone(), last.etag.clone(), last.recurrence_id_unix, CalendarScope::ThisOne)
        .await
        .unwrap();
    assert!(m.file(&last.href).unwrap().contains("EXDATE:20261228T080000Z"));
    let after = work_events(&e).await;
    assert_eq!(after.iter().filter(|r| r.title == "Standup").count(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn this_and_the_following_cuts_the_series_or_splits_it() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    let third = events.iter().find(|r| r.title == "Standup" && r.start_unix == utc(2026, 12, 21, 8, 0)).unwrap().clone();

    // Delete this Monday and all after it: the series ends before it.
    e.calendar_delete_event("c".into(), WORK.into(), third.href.clone(), third.etag.clone(), third.recurrence_id_unix, CalendarScope::ThisAndFuture)
        .await
        .unwrap();
    let ics = m.file(&third.href).unwrap();
    assert!(ics.contains("UNTIL=20261221T075959Z") && !ics.contains("COUNT"), "{ics}");
    let after = work_events(&e).await;
    assert_eq!(after.iter().filter(|r| r.title.starts_with("Standup")).count(), 2);
    assert!(after.iter().all(|r| r.start_unix != utc(2026, 12, 21, 8, 0) && r.start_unix != utc(2026, 12, 28, 8, 0)));

    // Reseed and change this one and the following: two files then.
    m.put_file(&format!("{WORK}standup.ics"), STANDUP);
    let events = work_events(&e).await;
    let third = events.iter().find(|r| r.title == "Standup" && r.start_unix == utc(2026, 12, 21, 8, 0)).unwrap().clone();
    let mut edit = input("Standup (new hour)", utc(2026, 12, 21, 9, 0), utc(2026, 12, 21, 9, 15));
    edit.href = third.href.clone();
    edit.etag = third.etag.clone();
    edit.uid = third.uid.clone();
    edit.recurrence_id_unix = third.recurrence_id_unix;
    let saved = e.calendar_save_event("c".into(), edit, CalendarScope::ThisAndFuture).await.unwrap();
    assert_ne!(saved.href, third.href, "the following ones are a new file");
    assert_eq!(saved.title, "Standup (new hour)");
    assert!(m.file(&third.href).unwrap().contains("UNTIL=20261221T075959Z"));
    let new_file = m.file(&saved.href).unwrap();
    // Ten Mondays in all: Dec 7, 14 stayed (two), the other eight go on in the new series.
    assert!(new_file.contains("COUNT=8"), "{new_file}");
    let after = work_events(&e).await;
    assert_eq!(after.iter().filter(|r| r.title == "Standup (new hour)").count(), 2, "Dec 21 and 28");
}

#[tokio::test(flavor = "multi_thread")]
async fn changing_a_whole_series_from_one_of_its_occurrences_keeps_its_first_day() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let events = work_events(&e).await;
    let third = events.iter().find(|r| r.title == "Standup" && r.start_unix == utc(2026, 12, 21, 8, 0)).unwrap().clone();
    // "All events", edited from the Dec 21 occurrence: one hour later.
    let mut edit = input("Standup", utc(2026, 12, 21, 9, 0), utc(2026, 12, 21, 9, 15));
    edit.href = third.href.clone();
    edit.etag = third.etag.clone();
    edit.uid = third.uid.clone();
    edit.recurrence_id_unix = third.recurrence_id_unix;
    e.calendar_save_event("c".into(), edit, CalendarScope::AllEvents).await.unwrap();
    let ics = m.file(&third.href).unwrap();
    assert!(ics.contains("DTSTART:20261207T090000Z"), "{ics}");
    assert!(ics.contains("RRULE:FREQ=WEEKLY;BYDAY=MO;COUNT=10"));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_read_only_calendar_is_not_written_to() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let mut new = input("Nope", utc(2026, 12, 18, 17, 0), utc(2026, 12, 18, 18, 0));
    new.calendar_id = HOLIDAYS.into();
    let before = m.requests().len();
    let err = e.calendar_save_event("c".into(), new, CalendarScope::AllEvents).await.unwrap_err();
    assert!(matches!(err, MailError::Protocol { .. }), "{err:?}");
    assert_eq!(m.requests().len(), before, "refused before asking the server");
}

#[tokio::test(flavor = "multi_thread")]
async fn bad_input_is_refused_before_the_server_is_asked() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let before = m.requests().len();
    let mut zone = input("x", 0, 1);
    zone.time_zone = "Mars/Olympus".into();
    assert!(e.calendar_save_event("c".into(), zone, CalendarScope::AllEvents).await.is_err());
    let mut rule = input("x", 0, 1);
    rule.rrule = Some("WEEKLY".into());
    assert!(e.calendar_save_event("c".into(), rule, CalendarScope::AllEvents).await.is_err());
    let mut unknown = input("x", 0, 1);
    unknown.calendar_id = "/dav/cal/me/nothing/".into();
    assert!(matches!(e.calendar_save_event("c".into(), unknown, CalendarScope::AllEvents).await, Err(MailError::NotFound { .. })));
    assert_eq!(m.requests().len(), before);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_repeating_event_is_made_with_a_zone_and_comes_back_at_the_same_hour() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    // Weekly at 10:00 Berlin from Monday 2026-10-19, over the end of summer time.
    let start = utc(2026, 10, 19, 8, 0);
    let mut weekly = input("Weekly", start, start + 3600);
    weekly.time_zone = "Europe/Berlin".into();
    weekly.rrule = Some("FREQ=WEEKLY;COUNT=2".into());
    let saved = e.calendar_save_event("c".into(), weekly, CalendarScope::AllEvents).await.unwrap();
    assert!(saved.has_repeat);
    assert!(m.file(&saved.href).unwrap().contains("DTSTART;TZID=Europe/Berlin:20261019T100000"));
    let events = e.calendar_sync_events("c".into(), vec![WORK.into()], utc(2026, 10, 1, 0, 0), utc(2026, 12, 1, 0, 0)).await.unwrap();
    let weekly: Vec<i64> = events.iter().filter(|r| r.title == "Weekly").map(|r| r.start_unix).collect();
    assert_eq!(weekly, vec![utc(2026, 10, 19, 8, 0), utc(2026, 10, 26, 9, 0)]);
}

#[tokio::test(flavor = "multi_thread")]
async fn deleting_an_account_forgets_its_calendars() {
    let m = serve().await;
    seed(&m);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    work_events(&e).await;
    e.delete_account("c".into()).unwrap();
    assert!(e.calendar_cached_calendars("c".into()).unwrap().is_empty());
    assert!(e.calendar_cached_events("c".into(), vec![WORK.into()], DEC_FROM(), DEC_TO()).unwrap().is_empty());
}

// MARK: - Certificates

/// A server with a self-signed certificate, and the certificate's SHA-256.
async fn serve_self_signed() -> (Mock, String) {
    use sha2::Digest as _;
    let made = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
    let der = made.cert.der().to_vec();
    let config = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(
            vec![CertificateDer::from(der.clone())],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(made.key_pair.serialize_der())),
        )
        .unwrap();
    let mock = serve_with(Some(TlsAcceptor::from(Arc::new(config)))).await;
    (mock, hex::encode(sha2::Sha256::digest(&der)))
}

#[tokio::test(flavor = "multi_thread")]
async fn a_self_signed_server_is_refused_until_its_certificate_is_trusted() {
    let (m, pin) = serve_self_signed().await;
    seed(&m);
    let e = engine(&m);
    // Nobody vouches for it: refused, and the person is told what to do.
    let err = e.calendar_sync_calendars("c".into()).await.unwrap_err();
    assert!(matches!(&err, MailError::Network { message } if message.contains("certificate")), "{err:?}");
    assert!(m.requests().is_empty(), "no request, and so no password, went to it");

    // The wrong certificate is refused as before.
    let mut other = config(&m);
    other.trusted_cert = "00".repeat(32);
    assert!(e.calendar_verify(other, "secret".into()).await.is_err());
    assert!(m.requests().is_empty());

    // The one the person chose (written the way people copy it) is believed, and only it.
    let mut trusted = config(&m);
    trusted.trusted_cert = pin.to_uppercase().as_bytes().chunks(2).map(|c| String::from_utf8_lossy(c).to_string()).collect::<Vec<_>>().join(":");
    let list = e.calendar_verify(trusted.clone(), "secret".into()).await.unwrap();
    assert_eq!(list.len(), 2);
    e.store_account_for_test(trusted).unwrap();
    e.unlock("c".into(), "secret".into());
    assert_eq!(e.calendar_sync_calendars("c".into()).await.unwrap().len(), 2);
    let events = work_events(&e).await;
    assert_eq!(events.len(), 6);
}

// MARK: - Reminders

/// 2026-12-24: a daily reminder ticked off was gone from the calendar, and one ticked by an app that had just
/// been woken was not ticked at all.
#[tokio::test(flavor = "multi_thread")]
async fn a_ticked_repeating_reminder_leaves_a_done_one_and_a_stale_tick_can_be_asked_again() {
    let m = serve().await;
    m.state.lock().unwrap().todos = true;
    let path = format!("{WORK}pills.ics");
    let file = |notes: &str| {
        format!(
            "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTODO\r\nUID:pills\r\nSUMMARY:Pills\r\nDUE:20261224T140000Z\r\n\
RRULE:FREQ=DAILY\r\nDESCRIPTION:{notes}\r\nSTATUS:NEEDS-ACTION\r\nEND:VTODO\r\nEND:VCALENDAR\r\n"
        )
    };
    m.put_file(&path, &file("one"));
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let old = e.reminder_sync("c".into(), vec![WORK.into()]).await.unwrap().remove(0);

    // Another device wrote it meanwhile: the tick is refused and nothing is changed.
    m.put_file(&path, &file("two"));
    let err = e.reminder_set_done("c".into(), WORK.into(), old.href.clone(), old.etag.clone(), true).await.unwrap_err();
    assert!(is_conflict(&err), "{err:?}");
    assert!(m.file(&path).unwrap().contains("DUE:20261224T140000Z"));

    // Read again, it is still the same turn, and the second try is taken.
    let now = e.reminder_sync("c".into(), vec![WORK.into()]).await.unwrap().remove(0);
    assert_eq!((now.href.as_str(), now.due_unix, now.completed), (old.href.as_str(), old.due_unix, false));
    let after = e.reminder_set_done("c".into(), WORK.into(), now.href.clone(), now.etag, true).await.unwrap();
    assert_eq!((after.due_unix - old.due_unix, after.completed), (86400, false));

    // The server itself has both, and so has a device that reads it afresh.
    let other = engine(&m);
    other.calendar_sync_calendars("c".into()).await.unwrap();
    let all = other.reminder_sync("c".into(), vec![WORK.into()]).await.unwrap();
    assert_eq!(all.len(), 2, "{all:?}");
    let done = all.iter().find(|r| r.completed).unwrap();
    assert_eq!((done.title.as_str(), done.due_unix, done.rrule.as_str()), ("Pills", old.due_unix, ""));
}

/// "Snooze" on a daily reminder is for this time only. The server gets the turn as a file of
/// its own and the daily one with its next turn; a put off whose answer was lost is asked again and stands there once.
#[tokio::test(flavor = "multi_thread")]
async fn one_turn_of_a_repeating_reminder_is_put_off_on_the_server() {
    let m = serve().await;
    m.state.lock().unwrap().todos = true;
    let path = format!("{WORK}pills.ics");
    let file = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTODO\r\nUID:pills\r\nSUMMARY:Pills\r\nDUE:20991224T090000Z\r\n\
RRULE:FREQ=DAILY\r\nSTATUS:NEEDS-ACTION\r\nEND:VTODO\r\nEND:VCALENDAR\r\n";
    m.put_file(&path, file);
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    let r = e.reminder_sync("c".into(), vec![WORK.into()]).await.unwrap().remove(0);
    let once = e.reminder_put_off_turn("c".into(), WORK.into(), r.href.clone(), r.etag.clone(), r.due_unix + 3600).await.unwrap();
    assert_eq!((once.due_unix - r.due_unix, once.rrule.as_str()), (3600, ""));

    // The daily one is back as it was, as if only the first of the two writes had arrived: asked again, with another time.
    m.put_file(&path, file);
    let r = e.reminder_sync("c".into(), vec![WORK.into()]).await.unwrap().into_iter().find(|x| x.href == r.href).unwrap();
    e.reminder_put_off_turn("c".into(), WORK.into(), r.href.clone(), r.etag, r.due_unix + 7200).await.unwrap();
    let other = engine(&m);
    other.calendar_sync_calendars("c".into()).await.unwrap();
    let mut all: Vec<_> = other.reminder_sync("c".into(), vec![WORK.into()]).await.unwrap().into_iter().map(|x| (x.due_unix - r.due_unix, x.rrule)).collect();
    all.sort();
    assert_eq!(all, [(7200, String::new()), (86400, "FREQ=DAILY".to_string())]);
}

/// 2026-12-31: a list of the device kept as a copy on a server: added, changed, and what is deleted there stays deleted.
#[tokio::test]
async fn a_copy_on_the_server_follows_the_device() {
    let m = serve().await;
    m.state.lock().unwrap().todos = true;
    let e = engine(&m);
    e.calendar_sync_calendars("c".into()).await.unwrap();
    e.reminder_cached("local".into(), vec![]).unwrap();
    let carry = |title: &str| format!("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:tea\r\nDTSTART:20991224T090000Z\r\nDTEND:20991224T100000Z\r\nSUMMARY:{title}\r\nORGANIZER:mailto:me@a.test\r\nATTENDEE:mailto:tom@b.test\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n");
    let main = e.calendar_create("local".into(), "Home".into(), "#FF9500".into()).await.unwrap().id;
    e.calendar_import_invitation("local".into(), main.clone(), carry("Tea")).await.unwrap();
    let step = |marks: Vec<gryonixmailcore::CopyMark>| e.calendar_copy_step("local".into(), main.clone(), "c".into(), WORK.into(), marks, vec![], false, 20);
    let files = || m.state.lock().unwrap().files.iter().filter(|(p, _)| p.starts_with(WORK) && p.contains("tea")).map(|(p, f)| (p.clone(), f.1.clone())).collect::<Vec<_>>();

    let one = step(vec![]).await.unwrap();
    assert_eq!((one.there, one.left, one.refused.len()), (1, 0, 0));
    assert!(files()[0].1.contains("SUMMARY:Tea") && !files()[0].1.contains("mailto:"));

    // Nothing new: the server is not written to.
    let writes = || m.state.lock().unwrap().log.iter().filter(|l| l.contains("PUT")).count();
    let before = writes();
    let same = step(one.marks.clone()).await.unwrap();
    assert_eq!((writes(), &same), (before, &one));

    let r = e.calendar_cached_events("local".into(), vec![main.clone()], 4_000_000_000, 4_200_000_000).unwrap().remove(0);
    e.calendar_delete_event("local".into(), main.clone(), r.href, r.etag, None, CalendarScope::AllEvents).await.unwrap();
    e.calendar_import_invitation("local".into(), main.clone(), carry("Coffee")).await.unwrap();
    let two = step(one.marks).await.unwrap();
    assert!(files()[0].1.contains("Coffee"));
    assert_eq!(files().len(), 1);

    m.remove_file(&files()[0].0);
    e.calendar_read_files("c".into(), vec![WORK.into()], 0, 4_200_000_000).await.unwrap();
    let three = step(two.marks).await.unwrap();
    assert!(files().is_empty());
    assert_eq!(three.marks[0].href, "");
}
