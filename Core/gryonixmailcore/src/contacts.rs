//! The contacts of a mailbox, from its server's address books (CardDAV), from Exchange or from Microsoft 365. The app
//! keeps the cards; here is what asks for the changed ones and writes one back without losing what the app does not know.

pub(crate) mod fields;

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use base64::Engine as _;

use crate::caldav::Cond;
use crate::carddav::{self, Client};
use crate::error::MailError;
use crate::model::MailProtocol;
use crate::MailEngine;

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MailContact {
    /// Where the card lies on the server.
    pub href: String,
    /// Its version.
    pub etag: String,
    pub vcard: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct MailContacts {
    /// Where a new card goes; empty when nothing may be written.
    pub home: String,
    /// The books whose cards may not be changed.
    pub read_only: Vec<String>,
    /// Every card there is now.
    pub hrefs: Vec<String>,
    /// Those that are new or changed.
    pub fresh: Vec<MailContact>,
}

/// What becomes of the picture on a changed card.
#[derive(Debug, Clone, uniffi::Enum)]
pub enum ContactPhoto {
    Keep,
    Remove,
    Set { jpeg: Vec<u8> },
}

/// Where the contacts of a mailbox are.
pub(crate) enum Books {
    Dav(Client),
    Exchange(crate::ews::Client),
}

/// Exchange and Microsoft 365 know their own folder; the app only has to know that there is one.
const OWN_FOLDER: &str = "contacts";

impl MailEngine {
    async fn people_book(&self, account_id: &str) -> Result<Arc<Books>, MailError> {
        if let Some(c) = self.people_books.lock().unwrap().get(account_id) {
            return Ok(c.clone());
        }
        let books = Arc::new(self.find_people(account_id).await?);
        self.people_books.lock().unwrap().insert(account_id.to_string(), books.clone());
        Ok(books)
    }

    async fn find_people(&self, account_id: &str) -> Result<Books, MailError> {
        // The calendar of this mailbox was found on an Exchange server already.
        if let Some(ews) = self.ews_client(account_id).await? {
            return Ok(Books::Exchange(ews));
        }
        let (config, password) = self.credentials(account_id)?;
        if config.protocol == MailProtocol::Ews {
            return Ok(Books::Exchange(crate::ews::Client::connect(&config, &password).await?));
        }
        let (config, password) = self.calendar_credentials(account_id)?;
        if crate::calendar::typed_ews(&config.calendar_server) {
            return Ok(Books::Exchange(crate::calendar::ews_find(&config, &password).await?.0));
        }
        match Client::discover(&config, &password).await {
            Ok(c) => Ok(Books::Dav(c)),
            // Exchange has no CardDAV; a mailbox read over IMAP may still lie on one.
            Err(e) if config.protocol == MailProtocol::Imap && crate::caldav::exchange_host(&config).await.is_some() => {
                match crate::calendar::ews_find(&config, &password).await {
                    Ok((ews, _, _)) => Ok(Books::Exchange(ews)),
                    Err(of @ MailError::Auth { .. }) => Err(of),
                    Err(_) => Err(e),
                }
            }
            Err(e) => Err(e),
        }
    }

    /// The Microsoft client of a mailbox whose contacts were allowed by a Microsoft sign-in; none for any other.
    fn graph_people(&self, account_id: &str) -> Result<Option<crate::graph::Client>, MailError> {
        let config = self.store.lock().unwrap().account(account_id)?;
        let microsoft = config.protocol == MailProtocol::Graph;
        let own = self.creds.read().unwrap().get(&format!("con:{account_id}")).cloned().unwrap_or_default();
        if crate::auth::oauth_token(&own).is_none() {
            return if microsoft { Err(MailError::Auth { message: "allow the contacts of this Microsoft mailbox first".into() }) } else { Ok(None) };
        }
        let base = if microsoft { config.jmap_url.trim() } else { "" };
        crate::graph::Client::for_calendar(&own, base).map(Some)
    }
}

impl From<fields::Person> for MailContact {
    fn from(p: fields::Person) -> Self {
        Self { vcard: p.vcard(), href: p.id, etag: p.version }
    }
}

/// What is new or changed among `marks`. Without a version there is no telling.
fn news(marks: &[(String, String)], known: &HashMap<String, String>) -> Vec<String> {
    marks.iter().filter(|(h, e)| e.is_empty() || known.get(h) != Some(e)).map(|(h, _)| h.clone()).collect()
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// The contacts of a mailbox: all their places, and the cards that are not in `known` (place → version).
    pub async fn mail_contacts(&self, account_id: String, known: HashMap<String, String>) -> Result<MailContacts, MailError> {
        if let Some(graph) = self.graph_people(&account_id)? {
            let (hrefs, fresh) = graph.people(&known).await?;
            return Ok(MailContacts { home: OWN_FOLDER.into(), read_only: vec![], hrefs, fresh: fresh.into_iter().map(Into::into).collect() });
        }
        let book = self.people_book(&account_id).await?;
        let client = match book.as_ref() {
            Books::Dav(client) => client,
            Books::Exchange(ews) => {
                let marks = ews.people_marks().await?;
                let fresh = ews.people(&news(&marks, &known)).await?;
                return Ok(MailContacts {
                    home: OWN_FOLDER.into(),
                    read_only: vec![],
                    hrefs: marks.into_iter().map(|m| m.0).collect(),
                    fresh: fresh.into_iter().map(Into::into).collect(),
                });
            }
        };
        let books = client.books().await?;
        if books.is_empty() {
            return Err(MailError::NotFound { what: "an address book on the server".into() });
        }
        let mut out = MailContacts {
            home: books.iter().find(|b| !b.read_only).map(|b| b.id.clone()).unwrap_or_default(),
            read_only: books.iter().filter(|b| b.read_only).map(|b| b.id.clone()).collect(),
            hrefs: vec![],
            fresh: vec![],
        };
        let mut seen = HashSet::new();
        for book in &books {
            let marks = client.marks(&book.id).await?;
            let new = news(&marks, &known);
            out.hrefs.extend(marks.into_iter().map(|m| m.0).filter(|h| seen.insert(h.clone())));
            for some in new.chunks(60) {
                out.fresh.extend(client.cards(&book.id, some).await?.into_iter().map(|c: carddav::Card| MailContact { href: c.href, etag: c.etag, vcard: c.vcard }));
            }
        }
        Ok(out)
    }

    /// Writes a card. `href` empty: a new one in `home`. `was`: the card as the server had it, of which everything the
    /// app does not know (the note, groups, other programs' lines) is carried over.
    pub async fn put_mail_contact(&self, account_id: String, home: String, was: Option<MailContact>, vcard: String, photo: ContactPhoto) -> Result<MailContact, MailError> {
        let old = was.as_ref().map(|w| (w.href.as_str(), w.etag.as_str()));
        if let Some(graph) = self.graph_people(&account_id)? {
            return graph.put_person(old, &vcard, &photo).await.map(Into::into);
        }
        let book = self.people_book(&account_id).await?;
        let client = match book.as_ref() {
            Books::Dav(client) => client,
            Books::Exchange(ews) => return ews.put_person(old, &vcard, &photo).await.map(Into::into),
        };
        let uid = uuid();
        let vcard = merge(was.as_ref().map(|w| w.vcard.as_str()), &vcard, &photo, &uid);
        let (href, cond) = match &was {
            Some(w) => (w.href.clone(), Cond::Match(&w.etag)),
            None if home.is_empty() => return Err(MailError::Protocol { message: "this address book is read-only".into() }),
            None => (format!("{}/{uid}.vcf", home.trim_end_matches('/')), Cond::Create),
        };
        let etag = client.put(&href, &vcard, cond).await?;
        Ok(MailContact { href, etag, vcard })
    }

    pub async fn drop_mail_contact(&self, account_id: String, href: String, etag: String) -> Result<(), MailError> {
        if let Some(graph) = self.graph_people(&account_id)? {
            return graph.drop_person(&href, &etag).await;
        }
        match self.people_book(&account_id).await?.as_ref() {
            Books::Dav(client) => client.delete(&href, &etag).await,
            Books::Exchange(ews) => ews.drop_person(&href, &etag).await,
        }
    }
}

/// The card as the device's own book keeps it: no server, the same care for what the app does not know on it.
#[uniffi::export]
pub fn keep_own_contact(was: Option<MailContact>, vcard: String, photo: ContactPhoto) -> MailContact {
    let uid = uuid();
    let vcard = merge(was.as_ref().map(|w| w.vcard.as_str()), &vcard, &photo, &uid);
    MailContact { href: was.map(|w| w.href).unwrap_or(uid), etag: String::new(), vcard }
}

/// What a card holds that its mailbox has no place for, when that is why it was not saved.
#[uniffi::export]
pub fn contact_has_no_place(message: String) -> Option<String> {
    message.split_once(fields::NO_PLACE).map(|(_, what)| what.to_string())
}

/// The picture was to go, and the server lets nobody take it away.
#[uniffi::export]
pub fn contact_photo_stays(message: String) -> bool {
    message.contains(fields::PHOTO_STAYS)
}

fn uuid() -> String {
    let h = hex::encode_upper(rand::random::<[u8; 16]>());
    format!("{}-{}-{}-{}-{}", &h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
}

/// The lines of a card, put together again where they were folded.
fn lines(vcard: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for l in vcard.split('\n').map(|l| l.trim_end_matches('\r')) {
        match (l.strip_prefix(' ').or_else(|| l.strip_prefix('\t')), out.last_mut()) {
            (Some(rest), Some(last)) => last.push_str(rest),
            _ if l.trim().is_empty() => {}
            _ => out.push(l.to_string()),
        }
    }
    out
}

/// The group ("item1") and the name of a line, in capitals.
fn head(line: &str) -> (Option<&str>, String) {
    let end = line.find([':', ';']).unwrap_or(line.len());
    match line[..end].rsplit_once('.') {
        Some((group, name)) => (Some(group), name.to_ascii_uppercase()),
        None => (None, line[..end].to_ascii_uppercase()),
    }
}

/// What the system writes into a card itself; everything else on the old card is not the app's to drop.
fn ours(name: &str) -> bool {
    const KNOWN: [&str; 21] = [
        "BEGIN", "END", "VERSION", "PRODID", "REV", "N", "FN", "NICKNAME", "ORG", "TITLE", "TEL", "EMAIL", "ADR", "URL", "BDAY", "IMPP", "PHOTO",
        "X-SOCIALPROFILE", "X-MAIDENNAME", "ANNIVERSARY", "RELATED",
    ];
    KNOWN.contains(&name)
        || ["X-AB", "X-PHONETIC", "X-AIM", "X-ICQ", "X-JABBER", "X-MSN", "X-YAHOO", "X-ALTBDAY"].iter().any(|p| name.starts_with(p))
            && !name.starts_with("X-ABUID")
            && !name.starts_with("X-ADDRESSBOOKSERVER")
}

fn merge(was: Option<&str>, new: &str, photo: &ContactPhoto, uid: &str) -> String {
    let old = was.map(lines).unwrap_or_default();
    let mut out: Vec<String> = lines(new).into_iter().filter(|l| !matches!(head(l).1.as_str(), "END" | "UID" | "PHOTO" | "NOTE")).collect();
    let has: HashSet<String> = out.iter().map(|l| head(l).1).collect();
    for l in &old {
        let (group, name) = head(l);
        if ours(&name) || has.contains(&name) {
            continue;
        }
        // A line of a group ("item1.X-KIND") must not come to belong to another line's new group of that name.
        out.push(if group.is_some() { l.split_once('.').map(|(_, rest)| rest.to_string()).unwrap_or_default() } else { l.clone() });
    }
    if !out.iter().any(|l| head(l).1 == "UID") {
        out.push(format!("UID:{uid}"));
    }
    match photo {
        ContactPhoto::Keep => out.extend(old.iter().filter(|l| head(l).1 == "PHOTO").cloned()),
        ContactPhoto::Remove => {}
        ContactPhoto::Set { jpeg } => out.push(format!("PHOTO;ENCODING=b;TYPE=JPEG:{}", base64::engine::general_purpose::STANDARD.encode(jpeg))),
    }
    out.push("END:VCARD".into());
    out.iter().map(|l| fold(l)).collect()
}

/// At most 75 bytes in a line, never within a letter.
fn fold(line: &str) -> String {
    let mut out = String::with_capacity(line.len() + line.len() / 36 + 2);
    let mut width = 0;
    for c in line.chars() {
        if width + c.len_utf8() > 74 {
            out.push_str("\r\n ");
            width = 1;
        }
        out.push(c);
        width += c.len_utf8();
    }
    out.push_str("\r\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const OLD: &str = "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:abc\r\nN:Haro;Anna;;;\r\nFN:Anna Haro\r\nTEL;TYPE=CELL:1\r\nitem1.EMAIL:a@x.org\r\nitem1.X-ABLabel:Old\r\nNOTE:Likes\r\n  tea\r\nCATEGORIES:Friends\r\nitem2.X-OTHER:keep\r\nPHOTO;ENCODING=b;TYPE=JPEG:AAAA\r\nEND:VCARD\r\n";
    const NEW: &str = "BEGIN:VCARD\r\nVERSION:3.0\r\nPRODID:-//Apple//EN\r\nN:Haro;Anna;;;\r\nFN:Anna Haro\r\nTEL;TYPE=CELL:2\r\nitem2.EMAIL:b@x.org\r\nitem2.X-ABLabel:New\r\nEND:VCARD\r\n";

    #[test]
    fn what_the_app_does_not_know_stays_on_the_card() {
        let m = merge(Some(OLD), NEW, &ContactPhoto::Keep, "new");
        for l in ["UID:abc\r\n", "NOTE:Likes tea\r\n", "CATEGORIES:Friends\r\n", "\r\nX-OTHER:keep\r\n", "TEL;TYPE=CELL:2\r\n", "item2.X-ABLabel:New\r\n", "PHOTO;ENCODING=b;TYPE=JPEG:AAAA\r\n"] {
            assert!(m.contains(l), "{l:?} in {m}");
        }
        for l in ["CELL:1", "a@x.org", "X-ABLabel:Old", "UID:new"] {
            assert!(!m.contains(l), "{l:?} in {m}");
        }
        assert!(m.ends_with("END:VCARD\r\n") && m.matches("END:VCARD").count() == 1);
    }

    #[test]
    fn a_new_card_gets_an_id_and_its_picture_and_short_lines() {
        let m = merge(None, NEW, &ContactPhoto::Set { jpeg: vec![7; 300] }, "ID-1");
        assert!(m.contains("UID:ID-1\r\n") && m.contains("PHOTO;ENCODING=b;TYPE=JPEG:Bwc"));
        assert!(m.split("\r\n").all(|l| l.len() <= 75));
        assert_eq!(lines(&m).iter().filter(|l| head(l).1 == "PHOTO").count(), 1);
        assert!(!merge(Some(OLD), NEW, &ContactPhoto::Remove, "x").contains("PHOTO"));
    }
}
