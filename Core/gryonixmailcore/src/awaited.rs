//! Letters sent with "tell me if nobody answers". The app keeps the list (and carries it to the person's other
//! devices); here is looked whether an answer came, and a letter that got none stands in the inbox again, on top,
//! as if it had just come. It is still the one in Sent: nothing is copied or moved on the server.

use std::collections::{HashMap, HashSet};

use rusqlite::params;

use crate::error::MailError;
use crate::model::{MailboxRole, MessageHeader};
use crate::server_search::{bare_id, Wanted};
use crate::store::{row_to_header, Store};
use crate::thread::base_subject;
use crate::MailEngine;

pub(crate) const TABLE: &str = "CREATE TABLE IF NOT EXISTS returned (message_id TEXT PRIMARY KEY, at INTEGER NOT NULL);";

/// How an "I am away" note begins. It answers nothing.
const AWAY: &[&str] = &[
    "automatic reply", "auto reply", "auto-reply", "autoreply", "auto:", "out of office", "out of the office", "automatische antwort", "abwesenheitsnotiz",
    "abwesend", "автоответ", "автоматический ответ", "автоматична відповідь", "réponse automatique", "absence", "respuesta automática",
    "risposta automatica", "resposta automática", "automatisch antwoord", "autosvar", "automatiskt svar", "automaattinen vastaus",
    "odpowiedź automatyczna", "automatická odpověď", "otomatik yanıt", "自动答复", "自動回覆", "自動応答", "자동 회신",
];

fn is_away(subject: &str) -> bool {
    let s = base_subject(subject).0;
    AWAY.iter().any(|a| s.starts_with(a))
}

/// What a returned letter needs to be recognised by its answers.
struct Sent<'a> {
    id: &'a str,
    to: Vec<String>,
    subject: String,
    at: i64,
}

/// Whether `h` is what the person waits for. Somebody of `own` counts only when `own_too`: a second letter in the
/// same conversation written once the first one had come back. An answer that names no letter (some programs drop it)
/// is known by its subject and by who wrote it.
fn answers(h: &MessageHeader, sent: &Sent, own: &HashSet<String>, own_too: bool) -> bool {
    let from = h.from_addr.trim().to_lowercase();
    if h.date_unix < sent.at - 300 || bare_id(&h.message_id) == sent.id || is_away(&h.subject) {
        return false;
    }
    let named = h.references.split_whitespace().chain(h.in_reply_to.split_whitespace()).any(|id| bare_id(id) == sent.id);
    if own.contains(&from) {
        return own_too && named;
    }
    if ["mailer-daemon@", "postmaster@"].iter().any(|p| from.starts_with(p)) {
        return false;
    }
    let (base, reply) = base_subject(&h.subject);
    named || (reply && !base.is_empty() && base == sent.subject && sent.to.contains(&from))
}

/// The newest letter of each conversation, where that is somebody else's, still in the inbox and written to one of `own`.
fn last_words(letters: Vec<MessageHeader>, inbox: &str, own: &HashSet<String>) -> Vec<MessageHeader> {
    let to_me = |h: &MessageHeader| h.to_addrs.split(',').any(|a| own.contains(&a.trim().to_lowercase()));
    crate::thread::group(crate::thread::without_copies(letters, &[inbox]))
        .into_iter()
        .filter_map(|t| t.messages.into_iter().max_by_key(|h| h.date_unix))
        .filter(|h| h.mailbox == inbox && !own.contains(&h.from_addr.trim().to_lowercase()) && !is_away(&h.subject) && to_me(h))
        .collect()
}

/// Whom a letter was written to, as far as its headers tell.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Audience {
    /// Sent by a list or a machine: a mailing list, a course page, a newsletter.
    pub mass: bool,
    /// It answers something this mailbox sent.
    pub answers_me: bool,
}

/// The headers that list servers, course pages and newsletters put into what they send. A person's own mail program
/// writes none of them.
fn is_mass(raw: &[u8]) -> bool {
    let Some(msg) = mail_parser::MessageParser::default().parse_headers(raw) else { return false };
    let has = |name: &str| msg.header_raw(name).is_some_and(|v| !v.trim().is_empty());
    let says = |name: &str, words: &[&str]| msg.header_raw(name).is_some_and(|v| words.contains(&v.trim().to_ascii_lowercase().as_str()));
    ["List-Id", "List-Unsubscribe", "List-Post", "List-Help", "Mailing-List", "X-Mailman-Version", "X-Course-Id", "X-Course-Name", "Feedback-ID"].iter().any(|n| has(n))
        || says("Precedence", &["bulk", "list", "junk"])
        || msg.header_raw("Auto-Submitted").is_some_and(|v| !v.trim().to_ascii_lowercase().starts_with("no"))
}

impl Store {
    fn audience(&self, account_id: &str, mailbox: &str, uid: u32) -> Result<Option<Audience>, MailError> {
        let (Some(raw), Some(h)) = (self.cached_raw(account_id, mailbox, uid)?, self.header(account_id, mailbox, uid)?) else { return Ok(None) };
        let config = self.account(account_id)?;
        let mut stmt = self.db.prepare("SELECT from_addr FROM messages WHERE account_id = ?1 AND trim(message_id, '<> ') = ?2")?;
        let mut answers_me = false;
        // The newest few: a long conversation names all of its letters.
        for id in std::iter::once(h.in_reply_to.as_str()).chain(h.references.split_whitespace().rev().take(10)).map(bare_id).filter(|id| !id.is_empty()) {
            let from = stmt.query_map(params![account_id, id], |r| r.get::<_, String>(0))?.collect::<Result<Vec<_>, _>>()?;
            if from.iter().any(|f| std::iter::once(&config.email).chain(config.aliases.iter().map(|a| &a.email)).any(|own| own.trim().eq_ignore_ascii_case(f.trim()))) {
                answers_me = true;
                break;
            }
        }
        Ok(Some(Audience { mass: is_mass(&raw), answers_me }))
    }

    pub fn set_returned(&mut self, at: &HashMap<String, i64>) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        tx.execute("DELETE FROM returned", [])?;
        for (id, at) in at {
            tx.execute("INSERT OR REPLACE INTO returned VALUES (?1, ?2)", params![bare_id(id), at])?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn returned(&self) -> Result<HashMap<String, i64>, MailError> {
        let mut stmt = self.db.prepare("SELECT message_id, at FROM returned")?;
        let all = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<Result<HashMap<_, _>, _>>()?;
        Ok(all)
    }

    /// Those that stand in this folder's list: only an inbox has any.
    pub fn returned_to(&self, account_id: &str, mailbox: &str) -> Result<HashMap<String, i64>, MailError> {
        if self.mailbox_for_role(account_id, MailboxRole::Inbox)?.as_deref() == Some(mailbox) { self.returned() } else { Ok(HashMap::new()) }
    }

    fn since(&self, account_id: &str, at: i64) -> Result<Vec<MessageHeader>, MailError> {
        let mut stmt = self.db.prepare(
            "SELECT account_id, mailbox, uid, subject, from_name, from_addr, to_addrs, cc_addrs, reply_to, message_id, in_reply_to, refs,
                    date_unix, seen, flagged, has_attachments, preview, size
             FROM messages WHERE account_id = ?1 AND date_unix >= ?2
                  AND mailbox NOT IN (SELECT name FROM mailboxes WHERE account_id = ?1 AND role = 'drafts')
             ORDER BY date_unix",
        )?;
        let rows = stmt.query_map(params![account_id, at], row_to_header)?.collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }
}

#[uniffi::export]
impl MailEngine {
    /// Whom the letter was written to; none until its text is on the device.
    pub fn audience(&self, account_id: String, mailbox: String, uid: u32) -> Result<Option<Audience>, MailError> {
        self.store.lock().unwrap().audience(&account_id, &mailbox, uid)
    }

    /// Sent letters nobody answered in time, by `Message-ID`, and since when they stand in the inbox. Replaces
    /// what was told before.
    pub fn set_returned(&self, at: HashMap<String, i64>) -> Result<(), MailError> {
        self.store.lock().unwrap().set_returned(&at)
    }

    /// The letter as it lies in Sent. A server may give it a `Message-ID` of its own: then subject and minute tell it.
    pub fn sent_letter(&self, account_id: String, message_id: String, subject: String, sent_unix: i64) -> Result<Option<MessageHeader>, MailError> {
        let store = self.store.lock().unwrap();
        if let Some(h) = store.letter_with_id(bare_id(&message_id))? {
            return Ok(Some(h));
        }
        let Some(sent) = store.mailbox_for_role(&account_id, MailboxRole::Sent)? else { return Ok(None) };
        let near = |h: &MessageHeader| h.mailbox == sent && h.subject == subject && (h.date_unix - sent_unix).abs() < 600 && !h.message_id.is_empty();
        Ok(store.since(&account_id, sent_unix - 600)?.into_iter().find(near))
    }
}

#[uniffi::export]
impl MailEngine {
    /// The other way round: letters in the inboxes that have the last word in their conversation, came since `since`
    /// and were written to this mailbox by somebody else. Whether they ask for anything is for the app to say.
    pub fn last_words(&self, account_ids: Vec<String>, since: i64) -> Result<Vec<MessageHeader>, MailError> {
        let store = self.store.lock().unwrap();
        let mut all = vec![];
        for account_id in &account_ids {
            let Some(inbox) = store.mailbox_for_role(account_id, MailboxRole::Inbox)? else { continue };
            let config = store.account(account_id)?;
            let own: HashSet<String> =
                std::iter::once(&config.email).chain(config.aliases.iter().map(|a| &a.email)).map(|a| a.trim().to_lowercase()).collect();
            let away: HashSet<String> = [MailboxRole::Trash, MailboxRole::Junk]
                .into_iter()
                .filter_map(|r| store.mailbox_for_role(account_id, r).transpose())
                .collect::<Result<_, _>>()?;
            let letters: Vec<_> = store.since(account_id, since)?.into_iter().filter(|h| !away.contains(&h.mailbox)).collect();
            all.extend(last_words(letters, &inbox, &own));
        }
        all.sort_by_key(|h| std::cmp::Reverse(h.date_unix));
        Ok(all)
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// The first answer to a letter this mailbox sent to `to`. `ask_server`: where the cache has none, the server is
    /// asked too, as a rule there may have put it into a folder never opened here; an error then means nobody knows.
    #[allow(clippy::too_many_arguments)]
    pub async fn answer_to(
        &self,
        account_id: String,
        message_id: String,
        to: Vec<String>,
        subject: String,
        sent_unix: i64,
        own_too: bool,
        ask_server: bool,
    ) -> Result<Option<MessageHeader>, MailError> {
        let sent = Sent {
            id: bare_id(&message_id),
            to: to.iter().map(|a| a.trim().to_lowercase()).collect(),
            subject: base_subject(&subject).0,
            at: sent_unix,
        };
        let own: HashSet<String> = {
            let config = self.store.lock().unwrap().account(&account_id)?;
            std::iter::once(&config.email).chain(config.aliases.iter().map(|a| &a.email)).map(|a| a.trim().to_lowercase()).collect()
        };
        let known = self.store.lock().unwrap().since(&account_id, sent_unix - 300)?;
        if let Some(h) = known.into_iter().find(|h| answers(h, &sent, &own, own_too)) {
            return Ok(Some(h));
        }
        match Wanted::words(&sent.subject) {
            Some(words) if ask_server => {
                let found = self.on_server(&account_id, None, words, 50).await?;
                Ok(found.into_iter().rev().find(|h| answers(h, &sent, &own, own_too)))
            }
            _ => Ok(None),
        }
    }
}

/// A `Message-ID` for a letter about to be sent, for whoever has to know it before it goes.
#[uniffi::export]
pub fn new_message_id(email: String) -> String {
    crate::compose::message_id(&email)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn letter(from: &str, subject: &str, refs: &str, at: i64) -> MessageHeader {
        MessageHeader {
            account_id: "a".into(),
            mailbox: "INBOX".into(),
            uid: at as u32,
            subject: subject.into(),
            from_name: String::new(),
            from_addr: from.into(),
            to_addrs: String::new(),
            cc_addrs: String::new(),
            reply_to: String::new(),
            message_id: format!("{at}@x"),
            in_reply_to: String::new(),
            references: refs.into(),
            date_unix: at,
            seen: false,
            flagged: false,
            has_attachments: false,
            preview: String::new(),
            size: 0,
        }
    }

    #[test]
    fn a_letter_to_many_says_so_in_its_headers() {
        for (headers, want) in [
            ("From: a@b.c\r\n", false),
            ("Auto-Submitted: no\r\n", false),
            ("Precedence: normal\r\n", false),
            ("List-Id: Everybody <all.school.example>\r\n", true),
            ("Precedence: Bulk\r\n", true),
            ("Auto-Submitted: auto-generated\r\n", true),
            ("List-Unsubscribe: <https://x.example/u>\r\n", true),
            ("X-Course-Id: 4711\r\n", true),
        ] {
            assert_eq!(is_mass(format!("{headers}Subject: x\r\n\r\nList-Id: not a header").as_bytes()), want, "{headers}");
        }
    }

    #[test]
    fn the_last_word_is_somebody_elses_and_to_me() {
        let own: HashSet<String> = ["me@x".to_string()].into();
        let to = |mut h: MessageHeader, to: &str, folder: &str| {
            h.to_addrs = to.into();
            h.mailbox = folder.into();
            h
        };
        let found = last_words(
            vec![
                // Answered by me.
                to(letter("bob@x", "Tent", "", 100), "me@x", "INBOX"),
                to(letter("me@x", "Re: Tent", "100@x", 200), "bob@x", "Sent"),
                // Asked again after my answer.
                to(letter("eve@x", "Boat", "", 110), "me@x", "INBOX"),
                to(letter("me@x", "Re: Boat", "110@x", 210), "eve@x", "Sent"),
                to(letter("eve@x", "Re: Boat", "110@x 210@x", 310), "Me@x", "INBOX"),
                // Not to me, put away, and an "I am away" note.
                to(letter("dan@x", "List", "", 120), "all@x", "INBOX"),
                to(letter("dan@x", "Old", "", 130), "me@x", "Archive"),
                to(letter("dan@x", "Automatic reply: Hello", "", 140), "me@x", "INBOX"),
            ],
            "INBOX",
            &own,
        );
        assert_eq!(found.iter().map(|h| h.date_unix).collect::<Vec<_>>(), [310]);
    }

    #[test]
    fn an_answer_is_known_by_what_it_names_or_by_subject_and_writer() {
        let sent = Sent { id: "a@me", to: vec!["bob@x".into()], subject: "tent".into(), at: 1000 };
        let own: HashSet<String> = ["me@x".to_string()].into();
        let yes = |h: MessageHeader| answers(&h, &sent, &own, false);
        assert!(yes(letter("carol@x", "Something else", "0@z <a@me>", 2000)));
        assert!(yes(letter("Bob@x", "RE: Tent", "", 2000)));
        // Somebody else about the same, an earlier letter, a new one of Bob's, one's own, a note that he is away, a bounce.
        assert!(!yes(letter("carol@x", "Re: Tent", "", 2000)));
        assert!(!yes(letter("bob@x", "Re: Tent", "a@me", 500)));
        assert!(!yes(letter("bob@x", "Tent", "", 2000)));
        assert!(!yes(letter("me@x", "Re: Tent", "a@me", 2000)));
        assert!(!yes(letter("bob@x", "Automatische Antwort: Tent", "a@me", 2000)));
        assert!(!yes(letter("mailer-daemon@x", "Undelivered", "a@me", 2000)));
        // Written again by oneself: after it came back, that is an end too.
        assert!(answers(&letter("me@x", "Re: Tent", "a@me", 2000), &sent, &own, true));
    }
}
