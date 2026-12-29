//! Letters put off until later. Until its time a letter is in no inbox list and in no unread count; from
//! then on it stands there as if it had come at that time. Nothing changes on the server: the app keeps
//! the list (and carries it to the person's other devices) and hands it over whole.
//!
//! A letter is known by its `Message-ID`, the same on every device and in whichever folder it lies.

use std::collections::HashMap;

use rusqlite::params;

use crate::error::MailError;
use crate::model::{MailboxRole, MessageHeader, MessageSort, MessageThread};
use crate::server_search::bare_id;
use crate::store::{row_to_header, Store};
use crate::MailEngine;

pub(crate) const TABLE: &str = "CREATE TABLE IF NOT EXISTS snoozed (message_id TEXT PRIMARY KEY, until INTEGER NOT NULL);";

/// Of `messages`: a letter of Sent nobody answered (`awaited.rs`); it stands in the inbox's list too.
const RETURNED: &str = "(EXISTS (SELECT 1 FROM returned r WHERE r.message_id = trim(messages.message_id, '<> '))
    AND mailbox IN (SELECT name FROM mailboxes WHERE account_id = ?1 AND role = 'sent'))";

/// Of `messages`: this letter is put off at the time `?3` (a letter of an inbox is then not shown).
const ASLEEP: &str = "EXISTS (SELECT 1 FROM snoozed s WHERE s.message_id = trim(messages.message_id, '<> ') AND s.until > ?3)";

pub(crate) fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

impl Store {
    pub fn set_snoozed(&mut self, until: &HashMap<String, i64>) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        tx.execute("DELETE FROM snoozed", [])?;
        for (id, at) in until {
            tx.execute("INSERT OR REPLACE INTO snoozed VALUES (?1, ?2)", params![bare_id(id), at])?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Whether the list of this folder has letters to leave out or to move up: only an inbox does.
    fn has_snoozed(&self, account_id: &str, mailbox: &str) -> Result<bool, MailError> {
        Ok(self.db.query_row(
            "SELECT (EXISTS (SELECT 1 FROM snoozed) OR EXISTS (SELECT 1 FROM returned)) AND EXISTS (SELECT 1 FROM mailboxes WHERE account_id = ?1 AND name = ?2 AND role = 'inbox')",
            params![account_id, mailbox],
            |r| r.get(0),
        )?)
    }

    /// The folder as a list shows it.
    pub fn listed(&self, account_id: &str, mailbox: &str, limit: u32, offset: u32, sort: MessageSort, now: i64) -> Result<Vec<MessageHeader>, MailError> {
        if !self.has_snoozed(account_id, mailbox)? {
            return self.headers_sorted(account_id, mailbox, limit, offset, sort);
        }
        let mut stmt = self.db.prepare(&format!(
            "SELECT account_id, mailbox, uid, subject, from_name, from_addr, to_addrs, cc_addrs, reply_to, message_id, in_reply_to, refs,
                    date_unix, seen, flagged, has_attachments, preview, size
             FROM (SELECT *, max(date_unix, coalesce((SELECT until FROM snoozed s WHERE s.message_id = trim(messages.message_id, '<> ')), 0),
                                 coalesce((SELECT at FROM returned r WHERE r.message_id = trim(messages.message_id, '<> ')), 0)) AS listed
                   FROM messages WHERE account_id = ?1 AND (mailbox = ?2 AND NOT {ASLEEP} OR {RETURNED}))
             ORDER BY {} LIMIT ?4 OFFSET ?5",
            sort.order_by().replace("date_unix", "listed")
        ))?;
        let rows = stmt.query_map(params![account_id, mailbox, now, limit, offset], row_to_header)?.collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn listed_count(&self, account_id: &str, mailbox: &str, now: i64) -> Result<u32, MailError> {
        if !self.has_snoozed(account_id, mailbox)? {
            return self.message_count(account_id, mailbox);
        }
        Ok(self.db.query_row(
            &format!("SELECT count(*) FROM messages WHERE account_id = ?1 AND (mailbox = ?2 AND NOT {ASLEEP} OR {RETURNED})"),
            params![account_id, mailbox, now],
            |r| r.get(0),
        )?)
    }

    /// The letters still put off, the soonest first, one row for each however many folders have it.
    pub fn snoozed_letters(&self, now: i64) -> Result<Vec<MessageHeader>, MailError> {
        let mut stmt = self.db.prepare(
            "SELECT m.account_id, m.mailbox, m.uid, m.subject, m.from_name, m.from_addr, m.to_addrs, m.cc_addrs, m.reply_to, m.message_id,
                    m.in_reply_to, m.refs, m.date_unix, m.seen, m.flagged, m.has_attachments, m.preview, m.size
             FROM snoozed s JOIN messages m ON m.message_id IN (s.message_id, '<' || s.message_id || '>')
                  LEFT JOIN mailboxes b ON b.account_id = m.account_id AND b.name = m.mailbox
             WHERE s.until > ?1 AND coalesce(b.role, '') NOT IN ('trash', 'junk')
             ORDER BY s.until, coalesce(b.role, '') != 'inbox'",
        )?;
        let rows = stmt.query_map([now], row_to_header)?.collect::<Result<Vec<_>, _>>()?;
        let mut seen = std::collections::HashSet::new();
        Ok(rows.into_iter().filter(|m| seen.insert((m.account_id.clone(), m.message_id.clone()))).collect())
    }

    /// Conversations with a letter that is back stand at the time it came back.
    pub fn move_up_returned(&self, threads: &mut [MessageThread], now: i64) -> Result<(), MailError> {
        let mut stmt = self.db.prepare("SELECT message_id, until FROM snoozed WHERE until <= ?1")?;
        let mut back = stmt.query_map([now], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?.collect::<Result<HashMap<_, _>, _>>()?;
        back.extend(self.returned()?);
        if back.is_empty() {
            return Ok(());
        }
        for t in threads {
            let latest = t.messages.iter().filter_map(|m| back.get(bare_id(&m.message_id))).max();
            t.date_unix = t.date_unix.max(latest.copied().unwrap_or(0));
        }
        Ok(())
    }
}

#[uniffi::export]
impl MailEngine {
    /// Every letter put off or back again, by `Message-ID`, and its time. Replaces what was told before.
    pub fn set_snoozed(&self, until: HashMap<String, i64>) -> Result<(), MailError> {
        let mut store = self.store.lock().unwrap();
        store.set_snoozed(&until)?;
        for account in store.accounts()? {
            if let Some(inbox) = store.mailbox_for_role(&account.id, MailboxRole::Inbox)? {
                store.refresh_counts(&account.id, &inbox)?;
            }
        }
        Ok(())
    }

    /// The letters still put off, the soonest first.
    pub fn snoozed_letters(&self) -> Result<Vec<MessageHeader>, MailError> {
        self.store.lock().unwrap().snoozed_letters(now())
    }

    /// The cached letter with this `Message-ID`, the one in an inbox before its copies elsewhere.
    pub fn cached_letter(&self, message_id: String) -> Result<Option<MessageHeader>, MailError> {
        self.store.lock().unwrap().letter_with_id(bare_id(&message_id))
    }
}
