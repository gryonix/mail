//! The files that came with letters, all in one list.
//!
//! IMAP says nothing of attachments in a letter's header, and a big letter is not downloaded ahead of time: just
//! the letters with real files in them would be missing. So the server is asked for the outline of each letter
//! (`BODYSTRUCTURE`: names, kinds and sizes, not a byte of the files), and JMAP, Graph and Exchange for the same
//! in their own words. What a letter that was read says itself takes the place of that.

use std::collections::{BTreeMap, HashMap, HashSet};

use async_imap::imap_proto::types::{BodyStructure, ContentEncoding};
use futures::TryStreamExt;
use mail_parser::{MessageParser, MimeHeaders};
use rusqlite::params;

use crate::error::MailError;
use crate::imap::{self, ImapSession};
use crate::mime;
use crate::model::{AttachmentInfo, MessageHeader};
use crate::store::{row_to_header, Store};
use crate::MailEngine;

/// One row for every letter that was looked into; `packed` is empty when it carries nothing.
pub(crate) const TABLE: &str = "CREATE TABLE IF NOT EXISTS letter_files (
    account_id TEXT NOT NULL, mailbox TEXT NOT NULL, uid INTEGER NOT NULL, packed TEXT NOT NULL,
    PRIMARY KEY (account_id, mailbox, uid)) WITHOUT ROWID;";

/// A number a server gives to another letter later must not bring the old one's files with it.
pub(crate) const TRIGGER: &str = "CREATE TRIGGER IF NOT EXISTS letter_files_delete AFTER DELETE ON messages BEGIN
    DELETE FROM letter_files WHERE account_id = old.account_id AND mailbox = old.mailbox AND uid = old.uid; END;";

/// The folders whose files nobody looks for.
const ASIDE: &str = "SELECT name FROM mailboxes WHERE account_id = m.account_id AND role IN ('drafts', 'trash', 'junk')";

#[derive(Debug, Clone, uniffi::Record)]
pub struct LetterFile {
    pub letter: MessageHeader,
    /// Its place in the letter is certain once the letter was read; before that the name finds it.
    pub file: AttachmentInfo,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum FileKind {
    All,
    Pdf,
    Picture,
    Document,
    Other,
}

fn ending(name: &str) -> String {
    name.rsplit_once('.').map(|(_, e)| e.trim().to_lowercase()).unwrap_or_default()
}

fn kind_of(a: &AttachmentInfo) -> FileKind {
    let (mime, end) = (a.mime_type.to_lowercase(), ending(&a.filename));
    // Many programs call everything "application/octet-stream": the name knows better.
    if mime == "application/pdf" || end == "pdf" {
        FileKind::Pdf
    } else if mime.starts_with("image/") || ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp", "svg"].contains(&end.as_str()) {
        FileKind::Picture
    } else if [
        "doc", "docx", "odt", "rtf", "pages", "xls", "xlsx", "ods", "csv", "numbers", "ppt", "pptx", "odp", "key", "txt", "md", "epub",
    ]
    .contains(&end.as_str())
    {
        FileKind::Document
    } else {
        FileKind::Other
    }
}

/// A file somebody sent, not a piece of the letter's own look: signatures, calendar answers, the logo under a name.
fn is_a_file(a: &AttachmentInfo) -> bool {
    let (mime, end) = (a.mime_type.to_lowercase(), ending(&a.filename));
    if mime::is_noise(&mime) || mime.starts_with("multipart/") || mime.ends_with("-signature") || mime == "text/calendar" || mime == "application/ics" {
        return false;
    }
    if ["p7s", "p7m", "asc", "sig", "ics"].contains(&end.as_str()) || a.filename.eq_ignore_ascii_case("winmail.dat") {
        return false;
    }
    if kind_of(a) == FileKind::Picture {
        // Photos from a phone stand in the text of the letter too, so where it stands says little; the size does.
        return a.size >= if a.content_id.is_empty() { 8_000 } else { 60_000 };
    }
    // A bare piece of text without a name is the letter going on, not a file.
    !(a.filename == "attachment" && (mime.starts_with("text/") || mime.starts_with("message/")))
}

impl AttachmentInfo {
    /// As a server names it. A picture shown inside the letter has a `content_id`, or the word that it is one.
    pub(crate) fn named(name: &str, mime: &str, size: u64, content_id: &str) -> Self {
        Self {
            index: 0,
            filename: if name.trim().is_empty() { "attachment".into() } else { name.to_string() },
            mime_type: if mime.is_empty() { "application/octet-stream".into() } else { mime.to_lowercase() },
            size: size.min(u32::MAX as u64) as u32,
            content_id: content_id.trim_matches(['<', '>', ' ']).to_string(),
            shown_inline: false,
        }
    }

    pub(crate) fn counted(files: impl Iterator<Item = Self>) -> Vec<Self> {
        files.enumerate().map(|(i, f)| Self { index: i as u32, ..f }).collect()
    }
}

// MARK: The outline an IMAP server gives

/// The parts of a letter that are not its text, in their order.
fn outline(part: &BodyStructure, out: &mut Vec<AttachmentInfo>) {
    let (common, other) = match part {
        BodyStructure::Multipart { bodies, .. } => return bodies.iter().for_each(|b| outline(b, out)),
        BodyStructure::Basic { common, other, .. } | BodyStructure::Text { common, other, .. } | BodyStructure::Message { common, other, .. } => (common, other),
    };
    // The names are encoded in several ways; the reader of letters knows them all, so it is given a letter.
    let clean = |s: &str| s.replace(['\r', '\n'], " ").replace(['"', '\\'], "");
    let line = |params: &Option<Vec<(std::borrow::Cow<str>, std::borrow::Cow<str>)>>| {
        params.iter().flatten().fold(String::new(), |all, (k, v)| {
            // `filename*=utf-8''…` stands without quotes.
            if k.ends_with('*') { format!("{all}; {}={}", clean(k), clean(v)) } else { format!("{all}; {}=\"{}\"", clean(k), clean(v)) }
        })
    };
    let mime = format!("{}/{}", clean(&common.ty.ty), clean(&common.ty.subtype)).to_lowercase();
    let mut head = format!("Content-Type: {mime}{}\r\n", line(&common.ty.params));
    if let Some(d) = &common.disposition {
        head.push_str(&format!("Content-Disposition: {}{}\r\n", clean(&d.ty), line(&d.params)));
    }
    head.push_str("\r\n");
    let name = MessageParser::default().parse(head.as_bytes()).and_then(|m| m.parts.first().and_then(|p| p.attachment_name().map(str::to_string)));
    let attached = common.disposition.as_ref().is_some_and(|d| d.ty.eq_ignore_ascii_case("attachment"));
    if !attached && name.is_none() && (mime.starts_with("text/") || mime.starts_with("message/")) {
        return;
    }
    let size = match other.transfer_encoding {
        // Four letters for three bytes, and a line break after every 76.
        ContentEncoding::Base64 => (other.octets as u64 * 57 / 78) as u32,
        _ => other.octets,
    };
    let file = AttachmentInfo::named(name.as_deref().unwrap_or(""), &mime, size as u64, other.id.as_deref().unwrap_or(""));
    out.push(AttachmentInfo { index: out.len() as u32, ..file });
}

async fn outlines(session: &mut ImapSession, uids: &[u32]) -> Result<HashMap<u32, Vec<AttachmentInfo>>, MailError> {
    let set = uids.iter().map(u32::to_string).collect::<Vec<_>>().join(",");
    let rows: Vec<_> = session.uid_fetch(set, "(UID BODYSTRUCTURE)").await?.try_collect().await?;
    Ok(rows
        .iter()
        .filter_map(|f| {
            let mut found = Vec::new();
            outline(f.bodystructure()?, &mut found);
            Some((f.uid?, found))
        })
        .collect())
}

// MARK: The cache

impl Store {
    pub(crate) fn put_files(&self, account_id: &str, mailbox: &str, uid: u32, files: &[AttachmentInfo]) -> Result<(), MailError> {
        self.db.execute(
            "INSERT INTO letter_files VALUES (?1, ?2, ?3, ?4) ON CONFLICT DO UPDATE SET packed = excluded.packed",
            params![account_id, mailbox, uid, mime::pack_attachments(files)],
        )?;
        Ok(())
    }

    /// What a server's outline said. A letter read meanwhile knows better and keeps its own.
    fn put_outline(&mut self, account_id: &str, mailbox: &str, found: &[(u32, Vec<AttachmentInfo>)]) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        for (uid, files) in found {
            tx.execute("INSERT OR IGNORE INTO letter_files VALUES (?1, ?2, ?3, ?4)", params![account_id, mailbox, uid, mime::pack_attachments(files)])?;
            // The paper clip in the lists, which an IMAP letter had only once it was opened.
            if files.iter().any(is_a_file) {
                tx.execute(
                    "UPDATE messages SET has_attachments = 1 WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3 AND has_attachments = 0",
                    params![account_id, mailbox, uid],
                )?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    /// The letters read before this list existed.
    fn files_of_read_letters(&self) -> Result<(), MailError> {
        self.db.execute(
            "INSERT OR IGNORE INTO letter_files SELECT account_id, mailbox, uid, attachments FROM bodies b
             WHERE NOT EXISTS (SELECT 1 FROM letter_files f WHERE f.account_id = b.account_id AND f.mailbox = b.mailbox AND f.uid = b.uid)",
            [],
        )?;
        Ok(())
    }

    /// The newest letters nobody has looked into, by folder. `marked`: only those the server says carry something.
    fn not_looked_into(&self, account_id: &str, marked: bool, count: u32) -> Result<BTreeMap<String, Vec<u32>>, MailError> {
        let mut stmt = self.db.prepare(&format!(
            "SELECT m.mailbox, m.uid FROM messages m WHERE m.account_id = ?1 AND (?2 = 0 OR m.has_attachments = 1) AND m.mailbox NOT IN ({ASIDE})
                AND NOT EXISTS (SELECT 1 FROM letter_files f WHERE f.account_id = m.account_id AND f.mailbox = m.mailbox AND f.uid = m.uid)
             ORDER BY m.date_unix DESC LIMIT ?3"
        ))?;
        let mut out: BTreeMap<String, Vec<u32>> = BTreeMap::new();
        for row in stmt.query_map(params![account_id, marked as i32, count], |r| Ok((r.get::<_, String>(0)?, r.get::<_, u32>(1)?)))? {
            let (mailbox, uid) = row?;
            out.entry(mailbox).or_default().push(uid);
        }
        Ok(out)
    }

    fn files(&self, accounts: &[String], query: &str, kind: FileKind, limit: u32) -> Result<Vec<LetterFile>, MailError> {
        let words: Vec<String> = query.to_lowercase().split_whitespace().map(str::to_string).collect();
        let mut stmt = self.db.prepare(&format!(
            "SELECT m.account_id, m.mailbox, m.uid, m.subject, m.from_name, m.from_addr, m.to_addrs, m.cc_addrs, m.reply_to, m.message_id,
                    m.in_reply_to, m.refs, m.date_unix, m.seen, m.flagged, m.has_attachments, m.preview, m.size, f.packed
             FROM letter_files f JOIN messages m ON m.account_id = f.account_id AND m.mailbox = f.mailbox AND m.uid = f.uid
             WHERE f.packed != '' AND m.mailbox NOT IN ({ASIDE}) ORDER BY m.date_unix DESC, m.uid DESC"
        ))?;
        let (mut out, mut seen) = (Vec::new(), HashSet::new());
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let account: String = row.get(0)?;
            if !accounts.contains(&account) { continue; }
            let letter = row_to_header(row)?;
            // Gmail's "All Mail" has every letter a second time.
            if !letter.message_id.is_empty() && !seen.insert((account, letter.message_id.clone())) { continue; }
            let about = format!("{}\n{}\n{}\n{}", letter.subject, letter.from_name, letter.from_addr, letter.to_addrs).to_lowercase();
            for file in mime::unpack_attachments(&row.get::<_, String>(18)?) {
                if !is_a_file(&file) || (kind != FileKind::All && kind_of(&file) != kind) { continue; }
                let name = file.filename.to_lowercase();
                if words.iter().all(|w| name.contains(w) || about.contains(w)) {
                    out.push(LetterFile { letter: letter.clone(), file });
                }
            }
            if out.len() >= limit as usize { break; }
        }
        Ok(out)
    }
}

// MARK: What the app asks

#[uniffi::export]
impl MailEngine {
    /// The files of these mailboxes, newest first; every word of `query` is in the file's name or in the letter's
    /// subject or people.
    pub fn letter_files(&self, account_ids: Vec<String>, query: String, kind: FileKind, limit: u32) -> Result<Vec<LetterFile>, MailError> {
        let store = self.store.lock().unwrap();
        store.files_of_read_letters()?;
        store.files(&account_ids, &query, kind, limit)
    }

    pub fn file_kind(&self, file: AttachmentInfo) -> FileKind {
        kind_of(&file)
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// Looks into the `count` newest letters of this mailbox nobody has looked into yet. Returns how many it was;
    /// none: all are known.
    pub async fn look_for_files(&self, account_id: String, count: u32) -> Result<u32, MailError> {
        let web = self.is_jmap(&account_id)?;
        let wanted = {
            let store = self.store.lock().unwrap();
            store.files_of_read_letters()?;
            store.not_looked_into(&account_id, web, count)?
        };
        let mut looked = 0;
        for (mailbox, uids) in wanted {
            looked += uids.len() as u32;
            let found = if web { self.web_outlines(&account_id, &uids).await? } else { self.imap_outlines(&account_id, &mailbox, uids).await? };
            self.store.lock().unwrap().put_outline(&account_id, &mailbox, &found)?;
        }
        Ok(looked)
    }
}

impl MailEngine {
    async fn web_outlines(&self, account_id: &str, uids: &[u32]) -> Result<Vec<(u32, Vec<AttachmentInfo>)>, MailError> {
        let mut out = Vec::new();
        for chunk in uids.chunks(50) {
            let ids: Vec<(u32, String)> = {
                let store = self.store.lock().unwrap();
                chunk.iter().filter_map(|u| Some((*u, store.jmap_email_id(account_id, *u).ok()?))).collect()
            };
            let asked: Vec<String> = ids.iter().map(|(_, id)| id.clone()).collect();
            let mut found = self.jmap(account_id, move |c| async move { c.files_of(&asked).await }).await?;
            // One that is gone from the server is not asked about again.
            out.extend(ids.into_iter().map(|(uid, id)| (uid, found.remove(&id).unwrap_or_default())));
        }
        Ok(out)
    }

    /// Fifty letters with one question. A letter whose outline cannot be understood spoils the whole answer: the
    /// half it is in is asked again, until it stands alone and is passed over.
    async fn imap_outlines(&self, account_id: &str, mailbox: &str, uids: Vec<u32>) -> Result<Vec<(u32, Vec<AttachmentInfo>)>, MailError> {
        let mut todo: Vec<Vec<u32>> = uids.chunks(50).rev().map(<[u32]>::to_vec).collect();
        let (mut out, mut spoiled) = (Vec::new(), 0);
        while let Some(part) = todo.pop() {
            let (name, asked) = (mailbox.to_string(), part.clone());
            let answer = self
                .with_session(account_id, move |lease| {
                    Box::pin(async move {
                        imap::ensure_selected(lease, &name).await?;
                        outlines(&mut lease.session, &asked).await
                    })
                })
                .await;
            match answer {
                Ok(mut found) => out.extend(part.into_iter().map(|u| (u, found.remove(&u).unwrap_or_default()))),
                // No connection, no sign-in: what is known already is kept, the rest is asked for another time.
                Err(e) if !e.to_string().contains("during parsing") || spoiled >= 12 => return if out.is_empty() { Err(e) } else { Ok(out) },
                Err(_) if part.len() == 1 => {
                    spoiled += 1;
                    out.push((part[0], vec![]));
                }
                Err(_) => {
                    spoiled += 1;
                    let (a, b) = part.split_at(part.len() / 2);
                    todo.push(b.to_vec());
                    todo.push(a.to_vec());
                }
            }
        }
        Ok(out)
    }
}
