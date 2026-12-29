//! What the app found in letters nobody has opened: tickets, bookings, parcels. The app reads and understands them;
//! here is kept which letters are still to be read, and what was found. It lies beside the translations, under a
//! key of its own, so that no letter is read twice.

use rusqlite::params;

use crate::error::MailError;
use crate::model::MessageHeader;
use crate::store::{row_to_header, Store};
use crate::MailEngine;

/// A letter and what the app wrote down about it.
#[derive(Debug, Clone, uniffi::Record)]
pub struct LetterReading {
    pub letter: MessageHeader,
    pub said: String,
}

const LETTER: &str = "m.account_id, m.mailbox, m.uid, m.subject, m.from_name, m.from_addr, m.to_addrs, m.cc_addrs, m.reply_to, m.message_id,
    m.in_reply_to, m.refs, m.date_unix, m.seen, m.flagged, m.has_attachments, m.preview, m.size";
/// Not what the person wrote or threw away.
const PLACES: &str = "m.mailbox NOT IN (SELECT name FROM mailboxes WHERE account_id = m.account_id AND role IN ('trash', 'junk', 'sent', 'drafts'))";

impl Store {
    /// Letters since `since` nobody looked into under `key`, newest first: those whose text is here, or (`here` false) is not.
    fn to_read(&self, account_id: &str, key: &str, since: i64, here: bool, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let has = if here { "EXISTS" } else { "NOT EXISTS" };
        let mut stmt = self.db.prepare(&format!(
            "SELECT {LETTER} FROM messages m
             WHERE m.account_id = ?1 AND m.date_unix >= ?2 AND {PLACES}
               AND {has} (SELECT 1 FROM bodies b WHERE b.account_id = m.account_id AND b.mailbox = m.mailbox AND b.uid = m.uid)
               AND NOT EXISTS (SELECT 1 FROM translations t WHERE t.account_id = m.account_id AND t.mailbox = m.mailbox AND t.uid = m.uid AND t.lang = ?3)
             ORDER BY m.date_unix DESC LIMIT ?4"
        ))?;
        let rows = stmt.query_map(params![account_id, since, key, limit], row_to_header)?.collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    fn readings(&self, account_id: &str, key: &str) -> Result<Vec<LetterReading>, MailError> {
        let mut stmt = self.db.prepare(&format!(
            "SELECT {LETTER}, t.body FROM translations t
             JOIN messages m ON t.account_id = m.account_id AND t.mailbox = m.mailbox AND t.uid = m.uid
             WHERE t.account_id = ?1 AND t.lang = ?2 AND t.body <> '' AND {PLACES}"
        ))?;
        let rows = stmt
            .query_map(params![account_id, key], |r| Ok(LetterReading { letter: row_to_header(r)?, said: r.get(18)? }))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }
}

#[uniffi::export]
impl MailEngine {
    /// The newest letters of these mailboxes not looked into under `key` yet. `here`: only those whose text is on the
    /// device; otherwise those it still has to be fetched for.
    pub fn letters_to_read(&self, account_ids: Vec<String>, key: String, since: i64, here: bool, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let store = self.store.lock().unwrap();
        let mut all = vec![];
        for id in &account_ids {
            all.extend(store.to_read(id, &key, since, here, limit)?);
        }
        all.sort_by_key(|h| std::cmp::Reverse(h.date_unix));
        all.truncate(limit as usize);
        Ok(all)
    }

    /// The letters something was found in, newest first.
    pub fn letter_readings(&self, account_ids: Vec<String>, key: String) -> Result<Vec<LetterReading>, MailError> {
        let store = self.store.lock().unwrap();
        let mut all = vec![];
        for id in &account_ids {
            all.extend(store.readings(id, &key)?);
        }
        all.sort_by_key(|r| std::cmp::Reverse(r.letter.date_unix));
        Ok(all)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{MailboxInfo, MailboxRole, MessageBody};

    fn letter(mailbox: &str, uid: u32) -> MessageHeader {
        MessageHeader {
            account_id: "a".into(), mailbox: mailbox.into(), uid, subject: format!("m{uid}"), from_name: String::new(), from_addr: String::new(),
            to_addrs: String::new(), cc_addrs: String::new(), reply_to: String::new(), message_id: String::new(), in_reply_to: String::new(),
            references: String::new(), date_unix: 100 * uid as i64, seen: false, flagged: false, has_attachments: false, preview: String::new(), size: 0,
        }
    }

    #[test]
    fn a_letter_is_read_once_and_one_thrown_away_not_at_all() {
        let mut s = Store::open(":memory:").unwrap();
        let folder = |name: &str, role| MailboxInfo { name: name.into(), display_name: name.into(), role, total: 0, unread: 0 };
        s.replace_mailboxes("a", &[folder("Inbox", MailboxRole::Inbox), folder("Bin", MailboxRole::Trash)]).unwrap();
        s.upsert_headers(&[letter("Inbox", 1), letter("Inbox", 2), letter("Inbox", 3), letter("Bin", 4)]).unwrap();
        for (mailbox, uid) in [("Inbox", 1), ("Inbox", 2), ("Bin", 4)] {
            s.put_body("a", mailbox, &MessageBody { uid, html: None, text: Some("x".into()), attachments: vec![] }, "", b"").unwrap();
        }
        let uids = |list: Vec<MessageHeader>| list.iter().map(|h| h.uid).collect::<Vec<_>>();
        assert_eq!(uids(s.to_read("a", "found", 0, true, 10).unwrap()), [2, 1]);
        assert_eq!(uids(s.to_read("a", "found", 150, true, 10).unwrap()), [2]);
        assert_eq!(uids(s.to_read("a", "found", 0, false, 10).unwrap()), [3]);
        s.put_translation("a", "Inbox", 1, "found", "", "a show").unwrap();
        s.put_translation("a", "Inbox", 2, "found", "", "").unwrap();
        s.put_translation("a", "Bin", 4, "found", "", "a show").unwrap();
        assert!(s.to_read("a", "found", 0, true, 10).unwrap().is_empty());
        let found = s.readings("a", "found").unwrap();
        assert_eq!(found.iter().map(|r| (r.letter.uid, r.said.as_str())).collect::<Vec<_>>(), [(1, "a show")]);
        assert_eq!(uids(s.to_read("a", "other", 0, true, 10).unwrap()), [2, 1]);
    }
}
