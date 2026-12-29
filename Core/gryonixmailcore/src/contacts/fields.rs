//! A contact as Microsoft keeps it: a fixed set of places (three mail addresses, two private numbers, …) instead of
//! the free lines of a vCard. Here the one is turned into the other, for Exchange and for Microsoft 365 alike, so that
//! the app sees a vCard from any mailbox.

use std::collections::{BTreeMap, HashMap};

use base64::Engine as _;
use chrono::NaiveDate;

use super::{fold, head, lines};
use crate::error::MailError;

/// What stands in which place, under the names Exchange gives them. An empty place is not in it.
pub(crate) type Fields = BTreeMap<&'static str, String>;

/// A contact as the server has it now.
#[derive(Debug, Clone, Default)]
pub(crate) struct Person {
    pub id: String,
    pub version: String,
    pub fields: Fields,
    pub note: String,
    pub photo: Option<Vec<u8>>,
}

/// The start of the error for what the mailbox has no place for; what that is follows.
pub(crate) const NO_PLACE: &str = "no place in this mailbox for: ";
/// The error for a picture that the server lets nobody take away.
pub(crate) const PHOTO_STAYS: &str = "this server does not let a contact's picture be removed";

pub(crate) const EMAILS: [&str; 3] = ["EmailAddress1", "EmailAddress2", "EmailAddress3"];

pub(crate) struct Address {
    /// The name Exchange has for it, and the one of a vCard.
    pub key: &'static str,
    kind: &'static str,
    /// Street, city, state, postal code, country: the order of a vCard.
    pub parts: [&'static str; 5],
}

pub(crate) const ADDRESSES: [Address; 3] = [
    Address { key: "Home", kind: "HOME", parts: ["Home.Street", "Home.City", "Home.State", "Home.PostalCode", "Home.CountryOrRegion"] },
    Address { key: "Business", kind: "WORK", parts: ["Business.Street", "Business.City", "Business.State", "Business.PostalCode", "Business.CountryOrRegion"] },
    Address { key: "Other", kind: "OTHER", parts: ["Other.Street", "Other.City", "Other.State", "Other.PostalCode", "Other.CountryOrRegion"] },
];

/// Every number Exchange has a place for: its name there, and the kind it is on a vCard. A kind in small letters is a
/// label of its own, the others are the types every address book knows.
pub(crate) const PHONES: [(&str, &str); 19] = [
    ("MobilePhone", "CELL"),
    ("HomePhone", "HOME"),
    ("HomePhone2", "HOME"),
    ("BusinessPhone", "WORK"),
    ("BusinessPhone2", "WORK"),
    ("CompanyMainPhone", "MAIN"),
    ("HomeFax", "HOME,FAX"),
    ("BusinessFax", "WORK,FAX"),
    ("OtherFax", "OTHER,FAX"),
    ("Pager", "PAGER"),
    ("OtherTelephone", "OTHER"),
    ("PrimaryPhone", "primary"),
    ("CarPhone", "car"),
    ("AssistantPhone", "assistant"),
    ("Callback", "callback"),
    ("RadioPhone", "radio"),
    ("Isdn", "isdn"),
    ("Telex", "telex"),
    ("TtyTddPhone", "tty"),
];

/// The name the person is shown under, and the one they are sorted by.
pub(crate) fn names(f: &Fields) -> (String, String) {
    let join = |keys: &[&str]| keys.iter().filter_map(|k| f.get(k)).cloned().collect::<Vec<_>>().join(" ");
    let shown = join(&["GivenName", "MiddleName", "Surname", "Generation"]);
    let first = join(&["GivenName", "MiddleName"]);
    let sorted = [f.get("Surname").cloned().unwrap_or_default(), first].into_iter().filter(|s| !s.is_empty()).collect::<Vec<_>>().join(", ");
    if !shown.is_empty() {
        return (shown.clone(), if sorted.is_empty() { shown } else { sorted });
    }
    let other = ["CompanyName", "Nickname", "EmailAddress1"].iter().find_map(|k| f.get(k)).cloned().unwrap_or_default();
    (other.clone(), other)
}

/// The day of a birthday. Outlook keeps midnight of whoever typed it, so the evening before and noon are the same day.
pub(crate) fn birthday(instant: &str) -> Option<String> {
    let t = chrono::DateTime::parse_from_rfc3339(instant).ok()?.naive_utc() + chrono::Duration::hours(12);
    Some(t.date().format("%Y-%m-%d").to_string())
}

/// A birthday as Microsoft is told it: an instant that is that day nearly everywhere.
pub(crate) fn birthday_instant(day: &str) -> String {
    format!("{day}T11:59:00Z")
}

fn escape(s: &str) -> String {
    s.replace('\\', "\\\\").replace("\r\n", "\n").replace(['\n', '\r'], "\\n").replace(',', "\\,").replace(';', "\\;")
}

/// The parts of a value at `;`, with what was escaped put back.
fn parts(value: &str) -> Vec<String> {
    let mut out = vec![String::new()];
    let mut chars = value.chars();
    while let Some(c) = chars.next() {
        match c {
            ';' => out.push(String::new()),
            '\\' => match chars.next() {
                Some('n' | 'N') => out.last_mut().unwrap().push('\n'),
                Some(c) => out.last_mut().unwrap().push(c),
                None => {}
            },
            c => out.last_mut().unwrap().push(c),
        }
    }
    out.iter().map(|p| p.trim().to_string()).collect()
}

/// The year Apple writes where there is none.
const NO_YEAR: &str = "1604-";

impl Person {
    pub fn vcard(&self) -> String {
        let f = &self.fields;
        let of = |k: &str| f.get(k).map(|v| escape(v)).unwrap_or_default();
        let mut out = vec![
            "BEGIN:VCARD".to_string(),
            "VERSION:3.0".into(),
            format!("N:{};{};{};{};{}", of("Surname"), of("GivenName"), of("MiddleName"), of("Prefix"), of("Generation")),
            format!("FN:{}", escape(&names(f).0)),
        ];
        let mut add = |name: &str, value: String| {
            if !value.is_empty() {
                out.push(format!("{name}:{value}"));
            }
        };
        add("NICKNAME", of("Nickname"));
        if f.contains_key("CompanyName") || f.contains_key("Department") {
            add("ORG", if f.contains_key("Department") { format!("{};{}", of("CompanyName"), of("Department")) } else { of("CompanyName") });
        }
        add("TITLE", of("JobTitle"));
        for k in EMAILS {
            add("EMAIL;TYPE=INTERNET", of(k));
        }
        let mut group = 0;
        for (key, kind) in PHONES {
            if kind.starts_with(|c: char| c.is_lowercase()) {
                if f.contains_key(key) {
                    group += 1;
                    add(&format!("item{group}.TEL"), of(key));
                    add(&format!("item{group}.X-ABLabel"), kind.into());
                }
            } else {
                add(&format!("TEL;TYPE={}", kind.replace(',', ";TYPE=")), of(key));
            }
        }
        for a in &ADDRESSES {
            if a.parts.iter().any(|p| f.contains_key(p)) {
                add(&format!("ADR;TYPE={}", a.kind), format!(";;{}", a.parts.map(of).join(";")));
            }
        }
        add("URL;TYPE=WORK", of("BusinessHomePage"));
        if let Some(day) = f.get("Birthday") {
            add(if day.starts_with(NO_YEAR) { "BDAY;X-APPLE-OMIT-YEAR=1604" } else { "BDAY" }, day.clone());
        }
        if !["GivenName", "MiddleName", "Surname"].iter().any(|k| f.contains_key(k)) && f.contains_key("CompanyName") {
            add("X-ABShowAs", "COMPANY".into());
        }
        add("NOTE", escape(self.note.trim()));
        if let Some(p) = &self.photo {
            add("PHOTO;ENCODING=b;TYPE=JPEG", base64::engine::general_purpose::STANDARD.encode(p));
        }
        out.push("END:VCARD".into());
        out.iter().map(|l| fold(l)).collect()
    }
}

/// Finds a place for each of `wanted` (kind, value): the one it already has, else the first free one of its kind.
/// What found none is left over.
fn place(places: &[(&'static str, &str)], now: &Fields, wanted: Vec<(String, String)>, out: &mut Fields, left: &mut Vec<String>) {
    let mut rest = Vec::new();
    for (kind, value) in wanted {
        match places.iter().find(|(k, of)| *of == kind && now.get(k) == Some(&value) && !out.contains_key(k)) {
            Some((k, _)) => { out.insert(k, value); }
            None => rest.push((kind, value)),
        }
    }
    for (kind, value) in rest {
        match places.iter().find(|(k, of)| *of == kind && !out.contains_key(k)) {
            Some((k, _)) => { out.insert(k, value); }
            None => left.push(value),
        }
    }
}

/// The places of a card the app wrote. `now`: what the server has, `phones`: the numbers it can keep. An error names
/// what does not fit rather than letting it vanish.
pub(crate) fn fields(vcard: &str, now: &Fields, phones: &[&str]) -> Result<Fields, MailError> {
    let mut out = Fields::new();
    let mut left: Vec<String> = Vec::new();
    let all = lines(vcard);
    let value_of = |l: &str| l.split_once(':').map(|(_, v)| v.to_string()).unwrap_or_default();
    // "_$!<Main>!$_" is how Apple writes a label of its own.
    let labels: HashMap<String, String> = all
        .iter()
        .filter_map(|l| match head(l) {
            (Some(g), name) if name == "X-ABLABEL" => Some((g.to_string(), value_of(l).trim_start_matches("_$!<").trim_end_matches(">!$_").to_ascii_lowercase())),
            _ => None,
        })
        .collect();
    let mut set = |k: &'static str, v: Option<&String>| {
        if let Some(v) = v.filter(|v| !v.is_empty()) {
            out.insert(k, v.clone());
        }
    };
    let (mut mails, mut tels, mut web) = (vec![], vec![], vec![]);
    let mut adrs: Vec<(String, Vec<String>)> = vec![];
    for l in &all {
        let (group, name) = head(l);
        let value = parts(&value_of(l));
        let whole = value.join(";");
        let types = l[..l.find(':').unwrap_or(l.len())].to_ascii_uppercase();
        let types: Vec<&str> = types.split([';', ',', '=']).skip(1).collect();
        let is = |t: &str| types.contains(&t);
        let label = group.and_then(|g| labels.get(g)).map(String::as_str).unwrap_or("");
        match name.as_str() {
            "N" => {
                for (i, k) in ["Surname", "GivenName", "MiddleName", "Prefix", "Generation"].into_iter().enumerate() {
                    set(k, value.get(i));
                }
            }
            "NICKNAME" => set("Nickname", Some(&whole)),
            "ORG" => {
                set("CompanyName", value.first());
                set("Department", value.get(1));
            }
            "TITLE" => set("JobTitle", Some(&whole)),
            "BDAY" => {
                let digits: String = whole.split('T').next().unwrap_or("").chars().filter(char::is_ascii_digit).collect();
                if let Ok(day) = NaiveDate::parse_from_str(&digits, "%Y%m%d") {
                    set("Birthday", Some(&day.format("%Y-%m-%d").to_string()));
                }
            }
            "EMAIL" if !whole.is_empty() => mails.push((String::new(), whole)),
            "URL" if !whole.is_empty() => web.push((String::new(), whole)),
            "TEL" if !whole.is_empty() => {
                let kind = match PHONES.iter().find(|p| p.1.eq_ignore_ascii_case(label)) {
                    Some(p) => p.1,
                    None if is("FAX") && is("HOME") => "HOME,FAX",
                    None if is("FAX") && is("WORK") => "WORK,FAX",
                    None if is("FAX") => "OTHER,FAX",
                    None => ["PAGER", "CELL", "IPHONE", "MAIN", "HOME", "WORK"].into_iter().find(|t| is(t)).unwrap_or("OTHER"),
                };
                tels.push((if kind == "IPHONE" { "CELL" } else { kind }.to_string(), whole));
            }
            "ADR" if value.iter().any(|v| !v.is_empty()) => {
                let kind = ["HOME", "WORK"].into_iter().find(|t| is(t)).unwrap_or("OTHER");
                adrs.push((kind.into(), value));
            }
            "IMPP" | "X-SOCIALPROFILE" | "X-ABRELATEDNAMES" | "X-ABDATE" | "X-MAIDENNAME" | "X-ALTBDAY" if !whole.is_empty() => left.push(whole),
            n if n.starts_with("X-PHONETIC") && !whole.is_empty() => left.push(whole),
            _ => {}
        }
    }
    // A place with something else than a mail address in it (a colleague of the same Exchange) is not for the app.
    let free: Vec<(&'static str, &str)> = EMAILS.into_iter().filter(|k| now.get(k).is_none_or(|v| v.contains('@'))).map(|k| (k, "")).collect();
    place(&free, now, mails, &mut out, &mut left);
    place(&[("BusinessHomePage", "")], now, web, &mut out, &mut left);
    let places: Vec<_> = PHONES.into_iter().filter(|p| phones.contains(&p.0)).collect();
    place(&places, now, tels, &mut out, &mut left);
    for (kind, value) in adrs {
        let at = ADDRESSES.iter().find(|a| a.kind == kind && !a.parts.iter().any(|p| out.contains_key(p)));
        match at {
            Some(a) => {
                // The post box and the second line have no place of their own; they belong to the street.
                let street = [2, 1, 0].iter().filter_map(|i| value.get(*i)).filter(|v| !v.is_empty()).cloned().collect::<Vec<_>>().join("\n");
                let rest = (3..7).map(|i| value.get(i).cloned().unwrap_or_default());
                for (k, v) in a.parts.into_iter().zip(std::iter::once(street).chain(rest)).filter(|(_, v)| !v.is_empty()) {
                    out.insert(k, v);
                }
            }
            None => left.push(value.iter().filter(|v| !v.is_empty()).cloned().collect::<Vec<_>>().join(" ").replace('\n', " ")),
        }
    }
    if left.is_empty() { Ok(out) } else { Err(MailError::Protocol { message: format!("{NO_PLACE}{}", left.join(", ")) }) }
}

/// The places that differ, each with what it is to hold now (`None`: nothing). What the app is not shown stays out.
pub(crate) fn changes(now: &Fields, new: &Fields) -> Vec<(&'static str, Option<String>)> {
    let mut keys: Vec<&'static str> = now.keys().chain(new.keys()).copied().collect();
    keys.sort_unstable();
    keys.dedup();
    keys.into_iter()
        .filter(|k| now.get(k) != new.get(k))
        .filter(|k| !(EMAILS.contains(k) && now.get(k).is_some_and(|v| !v.contains('@'))))
        .map(|k| (k, new.get(k).cloned()))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn every() -> Vec<&'static str> {
        PHONES.iter().map(|p| p.0).collect()
    }

    fn some(list: &[(&'static str, &str)]) -> Fields {
        list.iter().map(|(k, v)| (*k, v.to_string())).collect()
    }

    #[test]
    fn a_card_goes_there_and_back_with_nothing_lost() {
        let mut f = some(&[
            ("Prefix", "Dr."), ("GivenName", "Anna"), ("MiddleName", "M."), ("Surname", "Haro; Lee"), ("Generation", "Jr."), ("Nickname", "An"),
            ("CompanyName", "Bird, Inc."), ("Department", "R&D"), ("JobTitle", "Lead"), ("Birthday", "1980-05-17"), ("BusinessHomePage", "https://x.org/a"),
            ("EmailAddress1", "a@x.org"), ("EmailAddress3", "c@x.org"), ("Home.Street", "Main St 1\nBack yard"), ("Home.City", "Bonn"), ("Other.CountryOrRegion", "France"),
        ]);
        for (i, k) in every().into_iter().enumerate() {
            f.insert(k, format!("+49 {i}"));
        }
        let p = Person { fields: f.clone(), note: "Likes\ntea".into(), photo: Some(vec![1, 2, 3]), ..Default::default() };
        let card = p.vcard();
        assert!(card.contains("NOTE:Likes\\ntea\r\n") && card.contains("PHOTO;ENCODING=b;TYPE=JPEG:AQID\r\n"), "{card}");
        assert_eq!(fields(&card, &f, &every()).unwrap(), f);
        assert!(changes(&f, &f).is_empty());
    }

    #[test]
    fn a_card_as_apple_writes_it_finds_its_places() {
        let card = "BEGIN:VCARD\r\nVERSION:3.0\r\nN:Haro;Anna;;;\r\nFN:Anna Haro\r\nORG:Bird;\r\nEMAIL;type=INTERNET;type=HOME;type=pref:a@x.org\r\n\
TEL;type=IPHONE;type=CELL;type=VOICE:1\r\nTEL;type=HOME;type=VOICE:2\r\nTEL;type=HOME;type=FAX:3\r\nTEL;type=MAIN:4\r\nitem1.TEL:5\r\nitem1.X-ABLabel:Car\r\n\
item2.ADR;type=HOME;type=pref:;;Main St\\, 1;Bonn;NRW;53111;Germany\r\nitem2.X-ABADR:de\r\nURL;type=WORK;type=pref:http\\://x.org\r\n\
BDAY;X-APPLE-OMIT-YEAR=1604;value=date:1604-05-17\r\nEND:VCARD\r\n";
        let f = fields(card, &Fields::new(), &every()).unwrap();
        assert_eq!(f, some(&[
            ("Surname", "Haro"), ("GivenName", "Anna"), ("CompanyName", "Bird"), ("EmailAddress1", "a@x.org"), ("MobilePhone", "1"), ("HomePhone", "2"), ("HomeFax", "3"),
            ("CompanyMainPhone", "4"), ("CarPhone", "5"), ("Home.Street", "Main St, 1"), ("Home.City", "Bonn"), ("Home.State", "NRW"), ("Home.PostalCode", "53111"),
            ("Home.CountryOrRegion", "Germany"), ("BusinessHomePage", "http://x.org"), ("Birthday", "1604-05-17"),
        ]));
    }

    #[test]
    fn a_number_keeps_the_place_it_has_and_only_the_changed_one_moves() {
        let now = some(&[("HomePhone", "1"), ("HomePhone2", "2"), ("EmailAddress1", "/o=corp/cn=bob"), ("EmailAddress2", "b@x.org")]);
        let new = fields("BEGIN:VCARD\r\nTEL;TYPE=HOME:3\r\nTEL;TYPE=HOME:2\r\nEMAIL:n@x.org\r\nEND:VCARD\r\n", &now, &every()).unwrap();
        assert_eq!(changes(&now, &new), vec![("EmailAddress2", Some("n@x.org".into())), ("HomePhone", Some("3".into()))]);
    }

    #[test]
    fn what_has_no_place_is_named() {
        let card = "BEGIN:VCARD\r\nTEL;TYPE=CELL:1\r\nTEL;TYPE=CELL:2\r\nTEL;TYPE=OTHER:7\r\nEMAIL:a@x\r\nEMAIL:b@x\r\nEMAIL:c@x\r\nEMAIL:d@x\r\nEND:VCARD\r\n";
        let e = fields(card, &Fields::new(), &["MobilePhone"]).unwrap_err().to_string();
        assert!(e.contains(&format!("{NO_PLACE}d@x, 2, 7")), "{e}");
    }

    #[test]
    fn a_birthday_is_the_same_day_wherever_it_was_typed() {
        for t in ["1980-05-17T00:00:00Z", "1980-05-16T22:00:00Z", "1980-05-17T11:59:00Z", "1980-05-17T08:00:00Z", "1980-05-17T00:00:00+02:00"] {
            assert_eq!(birthday(t).as_deref(), Some("1980-05-17"), "{t}");
        }
        assert_eq!(birthday(&birthday_instant("1604-02-29")).as_deref(), Some("1604-02-29"));
    }
}
