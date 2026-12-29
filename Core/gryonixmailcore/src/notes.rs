//! Notes kept in a mailbox, as Apple's Notes keeps them in an IMAP account: letters in the folder "Notes" with
//! `X-Uniform-Type-Identifier: com.apple.mail-note`, the words as HTML. A letter cannot be changed on a server,
//! so a changed note is a new letter with the same note id, and the old letter goes.

use std::collections::HashSet;

use futures::TryStreamExt;
use mail_builder::headers::raw::Raw;
use mail_builder::MessageBuilder;
use mail_parser::MessageParser;

use crate::error::MailError;
use crate::imap;
use crate::model::{MailProtocol, MailboxInfo};
use crate::MailEngine;

const FOLDER: &str = "Notes";
const MARK: &str = "com.apple.mail-note";

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MailNote {
    /// Where the letter lies on the server.
    pub place: String,
    /// The note, the same through all its letters.
    pub note_id: String,
    pub subject: String,
    pub html: String,
    pub created_unix_ms: i64,
    pub modified_unix_ms: i64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct MailNotes {
    /// Every note letter there is now.
    pub places: Vec<String>,
    /// Those that were not known yet, read.
    pub fresh: Vec<MailNote>,
}

pub(crate) fn build(name: &str, email: &str, n: &MailNote) -> Result<Vec<u8>, MailError> {
    // A line end in the id would begin a header of its own.
    let id: String = n.note_id.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').collect();
    let subject: String = n.subject.chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
    let created = mail_parser::DateTime::from_timestamp(n.created_unix_ms / 1000).to_rfc822();
    MessageBuilder::new()
        // Left out, the builder makes one with the name of this computer in it.
        .message_id(crate::compose::message_id(email))
        .from((name.to_string(), email.to_string()))
        .subject(subject)
        .date(n.modified_unix_ms / 1000)
        .header("X-Uniform-Type-Identifier", Raw::new(MARK))
        .header("X-Universally-Unique-Identifier", Raw::new(id))
        .header("X-Mail-Created-Date", Raw::new(created))
        // The date of a letter knows no milliseconds, and two devices compare theirs.
        .header("X-Gryonix-Changed", Raw::new(n.modified_unix_ms.to_string()))
        .html_body(n.html.clone())
        .write_to_vec()
        .map_err(MailError::protocol)
}

/// None for a letter in that folder that is not a note.
pub(crate) fn parse(place: &str, raw: &[u8]) -> Option<MailNote> {
    let m = MessageParser::default().parse(raw)?;
    let text = |name: &str| m.header_raw(name).map(|v| v.trim().to_string()).filter(|v| !v.is_empty());
    if !text("X-Uniform-Type-Identifier")?.eq_ignore_ascii_case(MARK) {
        return None;
    }
    let date = m.date().map(|d| d.to_timestamp() * 1000).unwrap_or(0);
    // Changed by another program since, which knows nothing of our header: it does not carry it along.
    let changed = text("X-Gryonix-Changed").and_then(|v| v.parse().ok()).filter(|ms: &i64| (ms - date).abs() < 2000).unwrap_or(date);
    let created = text("X-Mail-Created-Date").and_then(|v| mail_parser::DateTime::parse_rfc822(&v)).map(|d| d.to_timestamp() * 1000).unwrap_or(date);
    let id = text("X-Universally-Unique-Identifier").or_else(|| m.message_id().map(str::to_string)).unwrap_or_else(|| place.to_string());
    Some(MailNote {
        place: place.to_string(),
        note_id: id.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '-' }).collect(),
        subject: m.subject().unwrap_or_default().to_string(),
        html: m.body_html(0).map(|h| h.into_owned()).unwrap_or_default(),
        created_unix_ms: created,
        modified_unix_ms: changed,
    })
}

/// "Notes" at the top, or under the inbox where a server keeps every folder there.
fn folder_in(boxes: &[MailboxInfo]) -> Option<String> {
    boxes
        .iter()
        .find(|b| b.name == FOLDER)
        .or_else(|| boxes.iter().find(|b| b.display_name == FOLDER && b.name.to_ascii_lowercase().starts_with("inbox")))
        .map(|b| b.name.clone())
}

fn split(place: &str) -> Result<(u32, u32), MailError> {
    place
        .split_once(':')
        .and_then(|(v, u)| Some((v.parse().ok()?, u.parse().ok()?)))
        .ok_or_else(|| MailError::NotFound { what: format!("note {place}") })
}

impl MailEngine {
    async fn notes_folder(&self, account_id: &str, make: bool) -> Result<Option<String>, MailError> {
        let known = self.store.lock().unwrap().mailboxes(account_id)?;
        if let Some(name) = folder_in(&known) {
            return Ok(Some(name));
        }
        let boxes = self.sync_mailboxes(account_id.to_string()).await?;
        if let Some(name) = folder_in(&boxes) {
            return Ok(Some(name));
        }
        if !make {
            return Ok(None);
        }
        self.create_mailbox(account_id.to_string(), FOLDER.into()).await.map(|b| Some(b.name))
    }

    /// Exchange keeps its notes in a folder of another kind, where no letter can lie.
    fn holds_notes(&self, account_id: &str) -> Result<MailProtocol, MailError> {
        let protocol = self.store.lock().unwrap().account(account_id)?.protocol;
        match protocol {
            MailProtocol::Imap | MailProtocol::Jmap => Ok(protocol),
            _ => Err(MailError::NotFound { what: "notes in this kind of mailbox".into() }),
        }
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// The notes of a mailbox: all their places, and the words of those not in `known`.
    pub async fn mail_notes(&self, account_id: String, known: Vec<String>) -> Result<MailNotes, MailError> {
        let protocol = self.holds_notes(&account_id)?;
        let Some(folder) = self.notes_folder(&account_id, false).await? else {
            return Ok(MailNotes { places: vec![], fresh: vec![] });
        };
        let known: HashSet<String> = known.into_iter().collect();
        if protocol == MailProtocol::Jmap {
            let jid = self.store.lock().unwrap().jmap_mailbox_id(&account_id, &folder)?;
            let account = account_id.clone();
            return self
                .jmap(&account_id, move |c| async move {
                    let mut out = MailNotes { places: vec![], fresh: vec![] };
                    loop {
                        let (page, _) = c.headers(&account, &folder, &jid, out.places.len() as u32, 200).await?;
                        let count = page.len();
                        out.places.extend(page.into_iter().map(|e| e.id));
                        if count < 200 {
                            break;
                        }
                    }
                    for id in out.places.iter().filter(|id| !known.contains(*id)) {
                        out.fresh.extend(parse(id, &c.raw(id).await?));
                    }
                    Ok(out)
                })
                .await;
        }
        self.with_session(&account_id, move |lease| {
            Box::pin(async move {
                // Selected anew: only that says what came since.
                lease.mailbox = None;
                let chosen = lease.session.select(&folder).await?;
                lease.mailbox = Some(folder);
                let mut out = MailNotes { places: vec![], fresh: vec![] };
                if chosen.exists == 0 {
                    return Ok(out);
                }
                let valid = chosen.uid_validity.unwrap_or(0);
                let found: Vec<_> = lease.session.uid_fetch("1:*", "(UID FLAGS)").await?.try_collect().await?;
                let gone = |f: &async_imap::types::Fetch| f.flags().any(|x| matches!(x, async_imap::types::Flag::Deleted));
                let mut uids: Vec<u32> = found.iter().filter(|f| !gone(f)).filter_map(|f| f.uid).collect();
                uids.sort_unstable();
                out.places = uids.iter().map(|u| format!("{valid}:{u}")).collect();
                let new: Vec<u32> = uids.into_iter().filter(|u| !known.contains(&format!("{valid}:{u}"))).collect();
                for some in new.chunks(25) {
                    let set = some.iter().map(u32::to_string).collect::<Vec<_>>().join(",");
                    let got: Vec<_> = lease.session.uid_fetch(set, "(UID BODY.PEEK[])").await?.try_collect().await?;
                    for f in &got {
                        if let (Some(uid), Some(raw)) = (f.uid, f.body()) {
                            out.fresh.extend(parse(&format!("{valid}:{uid}"), raw));
                        }
                    }
                }
                Ok(out)
            })
        })
        .await
    }

    /// Writes a note into the mailbox. The letter it had before is taken away by `drop_mail_note` afterwards, so
    /// that a line cut in between leaves two and never none.
    pub async fn put_mail_note(&self, account_id: String, note: MailNote) -> Result<(), MailError> {
        let protocol = self.holds_notes(&account_id)?;
        let config = self.store.lock().unwrap().account(&account_id)?;
        let raw = build(&config.display_name, &config.email, &note)?;
        let folder = self
            .notes_folder(&account_id, true)
            .await?
            .ok_or_else(|| MailError::NotFound { what: "Notes folder on the server".into() })?;
        if protocol == MailProtocol::Jmap {
            let jid = self.store.lock().unwrap().jmap_mailbox_id(&account_id, &folder)?;
            return self.jmap(&account_id, move |c| async move { c.import(&raw, &jid, &["$seen"]).await }).await;
        }
        self.with_session(&account_id, move |lease| {
            Box::pin(async move { imap::append(&mut lease.session, &folder, Some("(\\Seen)"), &raw).await })
        })
        .await
    }

    /// One letter of a note, taken off the server.
    pub async fn drop_mail_note(&self, account_id: String, place: String) -> Result<(), MailError> {
        if self.holds_notes(&account_id)? == MailProtocol::Jmap {
            return self.jmap(&account_id, move |c| async move { c.destroy(&place).await }).await;
        }
        let (valid, uid) = split(&place)?;
        let Some(folder) = self.notes_folder(&account_id, false).await? else { return Ok(()) };
        self.with_session(&account_id, move |lease| {
            Box::pin(async move {
                lease.mailbox = None;
                let chosen = lease.session.select(&folder).await?;
                lease.mailbox = Some(folder);
                // The server has counted its letters anew: that number is another one's now.
                if chosen.uid_validity.unwrap_or(0) != valid {
                    return Ok(());
                }
                imap::expunge_uid(&mut lease.session, uid).await
            })
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_note_comes_back_as_it_was() {
        let n = MailNote {
            place: "7:12".into(),
            note_id: "4B1F-aa".into(),
            subject: "Покупки 🛒".into(),
            html: "<h1>Покупки 🛒</h1><ul class=\"check\"><li>Brot &amp; Käse</li></ul>".into(),
            created_unix_ms: 1_700_000_000_000,
            modified_unix_ms: 1_700_000_100_123,
        };
        let raw = build("Ann", "ann@example.com", &n).unwrap();
        assert_eq!(parse("7:12", &raw), Some(n));
    }

    #[test]
    fn apples_own_note() {
        let raw = b"From: Ann <ann@example.com>\r\nSubject: List\r\nDate: Tue, 14 Nov 2023 22:15:00 +0000\r\nX-Uniform-Type-Identifier: com.apple.mail-note\r\nX-Universally-Unique-Identifier: AB-1\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<html><body>List<div>two</div></body></html>";
        let n = parse("1:1", raw).unwrap();
        assert_eq!((n.note_id.as_str(), n.subject.as_str(), n.modified_unix_ms), ("AB-1", "List", 1_700_000_100_000));
        assert!(parse("1:2", b"Subject: a letter\r\n\r\nhi").is_none());
    }
}
