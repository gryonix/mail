//! Letters and calendar files made to break the reader: cut, spliced and stuffed with odd characters.
//! `HOSTILE_SECONDS=50` for longer than the moment the ordinary run takes.
use gryonixmailcore::hostile::{read_calendar, read_letter};
use rand::{rngs::StdRng, Rng, SeedableRng};
use std::time::{Duration, Instant};

const LETTER: &str = "From: Anna <anna@x.test>\r\nTo: b@x.test\r\nSubject: =?utf-8?B?0J/RgNC40LLQtdGC?=\r\nDate: Tue, 29 Dec 2026 10:00:00 +0100\r\nList-Unsubscribe: <https://x.test/u>, <mailto:u@x.test>\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=q\r\n\r\n--q\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<html><head><style>p{}</style></head><body><p onclick='a()' class=x>Hi \u{130}</p><img src=\"cid:p@x\"><iframe>z</iframe><script>s</script><blockquote type=cite>On Mon, Anna wrote:<br>old</blockquote></body></html>\r\n--q\r\nContent-Type: image/png; name=\"\u{130}.png\"\r\nContent-ID: <p@x>\r\nContent-Transfer-Encoding: base64\r\n\r\niVBORw0KGgo=\r\n--q\r\nContent-Type: text/plain\r\n\r\n> old\r\nAm 1. schrieb Bob:\r\n--q--\r\n";
const ICS: &str = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:1\r\nDTSTART;TZID=\"GMT+02:00\":20261229T100000\r\nDTEND;TZID=Europe/Berlin:20261229T110000\r\nDURATION:P1DT2H\r\nRRULE:FREQ=MONTHLY;INTERVAL=2;BYDAY=2TU,-1FR;BYMONTH=1,2;BYSETPOS=1;COUNT=9;UNTIL=20300101T000000Z\r\nEXDATE:20270101T100000Z\r\nRDATE;VALUE=DATE:20270202\r\nRECURRENCE-ID:20261229T100000Z\r\nSUMMARY:\u{130}st\\, x\\n\r\nATTENDEE;CN=\"B\";PARTSTAT=NEEDS-ACTION:mailto:b@x.test\r\nORGANIZER:mailto:a@x.test\r\nATTACH;ENCODING=BASE64;VALUE=BINARY;FILENAME=a.txt:aGk=\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
const ODD: &[&str] = &["\u{130}", "\u{1F600}", "\u{212A}", "ß", "<", ">", "</", "<meta", "<!--", "\"", "=", ";", ":", "\r\n", "\r\n ", "-", "99999999999999999999", "-2147483648", "FREQ=SECONDLY", "INTERVAL=4294967295", "COUNT=2147483647", "00000000", "99991231T235959Z", "PT9223372036854775807S", " on", "&", "&#x110000;", "--q\r\n", "\0", ","];

fn spoil(seed: &str, r: &mut StdRng) -> Vec<u8> {
    let mut b = seed.as_bytes().to_vec();
    for _ in 0..r.gen_range(1..6) {
        let at = r.gen_range(0..=b.len());
        match r.gen_range(0..5) {
            0 => { let end = (at + r.gen_range(0..30)).min(b.len()); b.drain(at..end); }
            1 => { let end = (at + r.gen_range(0..60)).min(b.len()); let piece = b[at..end].to_vec(); let to = r.gen_range(0..=b.len()); b.splice(to..to, piece); }
            2 if at < b.len() => b[at] = r.gen(),
            _ => { let odd = ODD[r.gen_range(0..ODD.len())]; let n = if r.gen_bool(0.05) { 3000 } else { 1 }; b.splice(at..at, odd.repeat(n).into_bytes()); }
        }
    }
    b
}

fn run(name: &str, seed: &str, read: fn(&[u8])) {
    let long = std::env::var("HOSTILE_SECONDS").ok().and_then(|s| s.parse().ok()).unwrap_or(2);
    let (began, mut n, mut slowest) = (Instant::now(), 0u64, Duration::ZERO);
    let mut failed = std::collections::BTreeMap::new();
    while began.elapsed() < Duration::from_secs(long) {
        let bytes = spoil(seed, &mut StdRng::seed_from_u64(n));
        let at = Instant::now();
        if let Err(e) = std::panic::catch_unwind(|| read(&bytes)) {
            let why = e.downcast_ref::<String>().cloned().or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string())).unwrap_or_default();
            failed.entry(why.chars().take(60).collect::<String>()).or_insert(n);
        }
        if at.elapsed() > slowest { slowest = at.elapsed(); if slowest > Duration::from_millis(1500) { failed.insert(format!("slow {slowest:?}"), n); } }
        n += 1;
    }
    println!("{name}: {n} tried, slowest {slowest:?}");
    assert!(failed.is_empty(), "{name}: {failed:?}");
}

#[test]
fn no_letter_stops_the_reader() { run("letters", LETTER, read_letter); }

#[test]
fn no_calendar_file_stops_the_reader() { run("calendar files", ICS, read_calendar); }
