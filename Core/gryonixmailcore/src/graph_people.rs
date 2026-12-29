//! The contacts of a Microsoft mailbox (Outlook, Microsoft 365), through Graph.

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use base64::Engine as _;
use reqwest::Method;
use serde_json::{json, Map, Value};

use crate::caldav::CONFLICT;
use crate::contacts::fields::{birthday, birthday_instant, changes, fields, names, Fields, Person, ADDRESSES, EMAILS, PHOTO_STAYS};
use crate::contacts::ContactPhoto;
use crate::error::MailError;
use crate::graph::Client;
use crate::graph_calendar::text;

const SELECT: &str = "id,changeKey,title,givenName,middleName,surname,generation,nickName,displayName,companyName,department,jobTitle,birthday,\
businessHomePage,emailAddresses,mobilePhone,homePhones,businessPhones,homeAddress,businessAddress,otherAddress,personalNotes";

/// A place and what Graph calls it.
const PLAIN: [(&str, &str); 11] = [
    ("Prefix", "title"),
    ("GivenName", "givenName"),
    ("MiddleName", "middleName"),
    ("Surname", "surname"),
    ("Generation", "generation"),
    ("Nickname", "nickName"),
    ("CompanyName", "companyName"),
    ("Department", "department"),
    ("JobTitle", "jobTitle"),
    ("BusinessHomePage", "businessHomePage"),
    ("MobilePhone", "mobilePhone"),
];

/// Lists of two at most; the places of each.
const NUMBERS: [(&str, [&str; 2]); 2] = [("homePhones", ["HomePhone", "HomePhone2"]), ("businessPhones", ["BusinessPhone", "BusinessPhone2"])];
const PHONES: [&str; 5] = ["MobilePhone", "HomePhone", "HomePhone2", "BusinessPhone", "BusinessPhone2"];

/// By the order of `ADDRESSES`, and the parts by the order of a vCard.
const HOMES: [&str; 3] = ["homeAddress", "businessAddress", "otherAddress"];
const PARTS: [&str; 5] = ["street", "city", "state", "postalCode", "countryOrRegion"];

fn array(v: &Value, k: &str) -> Vec<Value> {
    v.get(k).and_then(Value::as_array).cloned().unwrap_or_default()
}

fn person(v: &Value) -> Person {
    let mut f = Fields::new();
    let mut set = |k: &'static str, v: String| {
        if !v.trim().is_empty() {
            f.insert(k, v.trim().to_string());
        }
    };
    for (k, name) in PLAIN {
        set(k, text(v, name));
    }
    set("Birthday", birthday(&text(v, "birthday")).unwrap_or_default());
    for (k, m) in EMAILS.into_iter().zip(array(v, "emailAddresses")) {
        set(k, text(&m, "address"));
    }
    for (name, keys) in NUMBERS {
        for (k, n) in keys.into_iter().zip(array(v, name)) {
            set(k, n.as_str().unwrap_or("").to_string());
        }
    }
    for (a, name) in ADDRESSES.iter().zip(HOMES) {
        for (k, part) in a.parts.into_iter().zip(PARTS) {
            set(k, v.get(name).map(|h| text(h, part)).unwrap_or_default());
        }
    }
    if !["GivenName", "Surname", "CompanyName"].iter().any(|k| f.contains_key(k)) {
        let name = text(v, "displayName");
        if !name.is_empty() && !name.contains('@') {
            f.insert("GivenName", name);
        }
    }
    Person { id: text(v, "id"), version: text(v, "changeKey"), fields: f, note: text(v, "personalNotes"), photo: None }
}

/// What to send so that the server has `new`: only the properties that differ, `server` being the contact as it is.
fn body(server: &Value, now: &Fields, new: &Fields) -> Map<String, Value> {
    let mut m = Map::new();
    let changed: HashSet<&str> = changes(now, new).into_iter().map(|c| c.0).collect();
    let of = |k: &str| new.get(k).map(|v| json!(v)).unwrap_or(Value::Null);
    for (k, name) in PLAIN {
        if changed.contains(k) {
            m.insert(name.into(), of(k));
        }
    }
    if changed.contains("Birthday") {
        m.insert("birthday".into(), new.get("Birthday").map(|d| json!(birthday_instant(d))).unwrap_or(Value::Null));
    }
    if EMAILS.iter().any(|k| changed.contains(k)) {
        let was = array(server, "emailAddresses");
        let mut all: Vec<Value> = Vec::new();
        for (i, k) in EMAILS.into_iter().enumerate() {
            // An address that stays keeps its name; one that is not for the app stays as it is.
            match (was.get(i), new.get(k)) {
                (Some(w), _) if now.get(k).is_some_and(|v| !v.contains('@')) => all.push(w.clone()),
                (Some(w), Some(a)) if now.get(k) == Some(a) => all.push(w.clone()),
                (_, Some(a)) => all.push(json!({ "address": a, "name": a })),
                (_, None) => {}
            }
        }
        all.extend(was.into_iter().skip(EMAILS.len()));
        m.insert("emailAddresses".into(), Value::Array(all));
    }
    for (name, keys) in NUMBERS {
        if keys.iter().any(|k| changed.contains(k)) {
            let mut all: Vec<Value> = keys.iter().filter_map(|k| new.get(k)).map(|v| json!(v)).collect();
            all.extend(array(server, name).into_iter().skip(keys.len()));
            m.insert(name.into(), Value::Array(all));
        }
    }
    for (a, name) in ADDRESSES.iter().zip(HOMES) {
        if a.parts.iter().any(|p| changed.contains(p)) {
            m.insert(name.into(), Value::Object(PARTS.into_iter().zip(a.parts).map(|(n, k)| (n.to_string(), of(k))).collect()));
        }
    }
    let (was, is) = (names(now), names(new));
    if was != is {
        m.insert("displayName".into(), json!(is.0));
        m.insert("fileAs".into(), json!(is.1));
    }
    m
}

fn at(id: &str) -> String {
    // The ids may hold signs that mean something in an address.
    let id: String = id.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-_.~=".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect();
    format!("/me/contacts/{id}")
}

fn changed_meanwhile() -> MailError {
    MailError::Protocol { message: format!("{CONFLICT}this contact was changed on the server meanwhile") }
}

impl Client {
    /// Every contact by its id, and those that are not in `known` (id → version) with their pictures.
    pub(crate) async fn people(&self, known: &HashMap<String, String>) -> Result<(Vec<String>, Vec<Person>), MailError> {
        let refused = || MailError::Auth { message: "Microsoft does not allow the contacts of this mailbox".into() };
        let mut all = self.pages(format!("/me/contacts?$top=200&$select={SELECT}")).await?.ok_or_else(refused)?;
        // A list of folders that did not come would make the people in them look deleted.
        let mut folders = self.pages("/me/contactFolders?$top=100&$select=id".into()).await?.ok_or_else(refused)?;
        while let Some(f) = folders.pop() {
            let id = at(&text(&f, "id")).replacen("/me/contacts/", "/me/contactFolders/", 1);
            all.extend(self.pages(format!("{id}/contacts?$top=200&$select={SELECT}")).await?.unwrap_or_default());
            folders.extend(self.pages(format!("{id}/childFolders?$top=100&$select=id")).await?.unwrap_or_default());
        }
        let mut seen = HashSet::new();
        let (mut ids, mut fresh) = (Vec::new(), Vec::new());
        for p in all.iter().map(person).filter(|p| !p.id.is_empty()) {
            if !seen.insert(p.id.clone()) {
                continue;
            }
            ids.push(p.id.clone());
            if p.version.is_empty() || known.get(&p.id) != Some(&p.version) {
                fresh.push(p);
            }
        }
        self.pictures(&mut fresh).await?;
        Ok((ids, fresh))
    }

    /// The pictures, twenty in a question. Someone whose picture did not come although there may be one goes without
    /// a version, so that they are asked for again the next time.
    async fn pictures(&self, people: &mut [Person]) -> Result<(), MailError> {
        for some in people.chunks_mut(20) {
            let mut waiting: Vec<usize> = (0..some.len()).collect();
            for round in 0..4 {
                if round > 0 {
                    tokio::time::sleep(Duration::from_secs(round)).await;
                }
                let asked: Vec<Value> = waiting.iter().map(|i| json!({ "id": i.to_string(), "method": "GET", "url": format!("{}/photo/$value", at(&some[*i].id)) })).collect();
                let v = self.call(Method::POST, "/$batch", Some(&json!({ "requests": asked }))).await?;
                let mut again = Vec::new();
                for i in waiting {
                    let answer = array(&v, "responses").into_iter().find(|r| text(r, "id") == i.to_string()).unwrap_or(Value::Null);
                    match answer.get("status").and_then(Value::as_u64) {
                        Some(200) => {
                            let data = text(&answer, "body");
                            some[i].photo = base64::engine::general_purpose::STANDARD.decode(data.trim()).ok().filter(|p| !p.is_empty());
                        }
                        Some(429 | 500..=599) | None => again.push(i),
                        // There is none.
                        Some(_) => {}
                    }
                }
                waiting = again;
                if waiting.is_empty() {
                    break;
                }
            }
            for i in waiting {
                some[i].version.clear();
            }
        }
        Ok(())
    }

    /// A contact as it is now; none when it is gone.
    async fn contact(&self, id: &str) -> Result<Option<Value>, MailError> {
        match self.ask(Method::GET, &format!("{}?$select={SELECT}", at(id)), None).await? {
            (404, _) => Ok(None),
            (200..=299, v) => Ok(Some(v)),
            (status, v) => Err(Self::failed(status, &v)),
        }
    }

    /// Writes a card, a new person when `was` (id and version) is none. Only what differs from the server is sent.
    pub(crate) async fn put_person(&self, was: Option<(&str, &str)>, vcard: &str, photo: &ContactPhoto) -> Result<Person, MailError> {
        let id = match was {
            None => {
                let new = fields(vcard, &Fields::new(), &PHONES)?;
                let v = self.call(Method::POST, "/me/contacts", Some(&Value::Object(body(&Value::Null, &Fields::new(), &new)))).await?;
                text(&v, "id")
            }
            Some((id, version)) => {
                let server = self.contact(id).await?.ok_or_else(changed_meanwhile)?;
                let mut now = person(&server);
                if !version.is_empty() && now.version != version {
                    return Err(changed_meanwhile());
                }
                let new = fields(vcard, &now.fields, &PHONES)?;
                if matches!(photo, ContactPhoto::Remove) {
                    self.pictures(std::slice::from_mut(&mut now)).await?;
                    if now.photo.is_some() {
                        return Err(MailError::Protocol { message: PHOTO_STAYS.into() });
                    }
                }
                let changed = body(&server, &now.fields, &new);
                if !changed.is_empty() {
                    self.call(Method::PATCH, &at(id), Some(&Value::Object(changed))).await?;
                }
                id.to_string()
            }
        };
        if let ContactPhoto::Set { jpeg } = photo {
            let resp = self
                .http
                .put(format!("{}{}/photo/$value", self.base, at(&id)))
                .header("Authorization", &self.auth)
                .header("Content-Type", "image/jpeg")
                .timeout(Duration::from_secs(60))
                .body(jpeg.clone())
                .send()
                .await
                .map_err(MailError::network)?;
            let status = resp.status().as_u16();
            if !(200..300).contains(&status) {
                let v = serde_json::from_str(&resp.text().await.unwrap_or_default()).unwrap_or(Value::Null);
                return Err(Self::failed(status, &v));
            }
        }
        let v = self.contact(&id).await?.ok_or_else(|| MailError::NotFound { what: "the contact just saved".into() })?;
        let mut p = person(&v);
        self.pictures(std::slice::from_mut(&mut p)).await?;
        Ok(p)
    }

    pub(crate) async fn drop_person(&self, id: &str, version: &str) -> Result<(), MailError> {
        let Some(now) = self.contact(id).await? else { return Ok(()) };
        if !version.is_empty() && text(&now, "changeKey") != version {
            return Err(changed_meanwhile());
        }
        match self.ask(Method::DELETE, &at(id), None).await? {
            (404 | 200..=299, _) => Ok(()),
            (status, v) => Err(Self::failed(status, &v)),
        }
    }
}
