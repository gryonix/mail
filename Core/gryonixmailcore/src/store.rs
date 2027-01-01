use rusqlite::{params, Connection, OptionalExtension};

use crate::error::MailError;
use crate::model::{
    AccountConfig, ConnectionSecurity, MailProtocol, MailboxInfo, MailboxRole, MessageBody, MessageHeader, MessageSort,
};

/// The local mailbox. One SQLite file, opened once and guarded by a mutex in
/// the engine: mail is bursty but never parallel enough to need a pool.
pub struct Store {
    pub(crate) db: Connection,
}

/// Bumped whenever `CACHE` changes shape. Until 1.0 a bump wipes the cache and
/// re-syncs rather than migrating — nothing in it is authoritative, the server
/// is.
const SCHEMA_VERSION: i32 = 5;

/// The one table that is not a cache. It holds what the user typed in and the
/// server does not know: which accounts exist and how to reach them. It is
/// never dropped by a version bump — losing it means the user has to add their
/// mailbox again, which is not a thing a background migration gets to do.
const ACCOUNTS: &str = r#"
CREATE TABLE IF NOT EXISTS accounts (
    id           TEXT PRIMARY KEY,
    email        TEXT NOT NULL,
    display_name TEXT NOT NULL,
    imap_host    TEXT NOT NULL,
    imap_port    INTEGER NOT NULL,
    smtp_host    TEXT NOT NULL,
    smtp_port    INTEGER NOT NULL,
    login        TEXT NOT NULL,
    added_at     INTEGER NOT NULL,
    protocol     TEXT NOT NULL DEFAULT 'imap',
    jmap_url     TEXT NOT NULL DEFAULT ''
);
"#;

/// Everything the server can tell us again. Dropped and rebuilt on a version
/// bump.
const CACHE: &str = r#"
-- JMAP names messages and folders with opaque strings; the rest of the engine
-- (and the Swift side) speaks `u32` uid and folder name. These two tables are
-- the translation, and they are cache: a wipe re-learns them from the server.
CREATE TABLE jmap_ids (
    account_id TEXT NOT NULL,
    uid        INTEGER NOT NULL,
    email_id   TEXT NOT NULL,
    PRIMARY KEY (account_id, uid),
    UNIQUE (account_id, email_id)
);

-- The Email state each folder was last brought up to date at, so the next
-- sync can ask the server only for what changed since (`Email/changes`).
CREATE TABLE jmap_state (
    account_id TEXT NOT NULL,
    mailbox    TEXT NOT NULL,
    state      TEXT NOT NULL,
    PRIMARY KEY (account_id, mailbox)
);

CREATE TABLE jmap_mailboxes (
    account_id TEXT NOT NULL,
    name       TEXT NOT NULL,
    jmap_id    TEXT NOT NULL,
    PRIMARY KEY (account_id, name)
);

CREATE TABLE mailboxes (
    account_id   TEXT NOT NULL,
    name         TEXT NOT NULL,
    display_name TEXT NOT NULL,
    role         TEXT NOT NULL,
    uidvalidity  INTEGER NOT NULL DEFAULT 0,
    total        INTEGER NOT NULL DEFAULT 0,
    unread       INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, name)
);

CREATE TABLE messages (
    account_id      TEXT NOT NULL,
    mailbox         TEXT NOT NULL,
    uid             INTEGER NOT NULL,
    subject         TEXT NOT NULL DEFAULT '',
    from_name       TEXT NOT NULL DEFAULT '',
    from_addr       TEXT NOT NULL DEFAULT '',
    to_addrs        TEXT NOT NULL DEFAULT '',
    cc_addrs        TEXT NOT NULL DEFAULT '',
    reply_to        TEXT NOT NULL DEFAULT '',
    message_id      TEXT NOT NULL DEFAULT '',
    in_reply_to     TEXT NOT NULL DEFAULT '',
    refs            TEXT NOT NULL DEFAULT '',
    date_unix       INTEGER NOT NULL DEFAULT 0,
    seen            INTEGER NOT NULL DEFAULT 0,
    flagged         INTEGER NOT NULL DEFAULT 0,
    has_attachments INTEGER NOT NULL DEFAULT 0,
    preview         TEXT NOT NULL DEFAULT '',
    size            INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, mailbox, uid)
);

CREATE INDEX messages_by_date ON messages (account_id, mailbox, date_unix DESC);

CREATE TABLE bodies (
    account_id  TEXT NOT NULL,
    mailbox     TEXT NOT NULL,
    uid         INTEGER NOT NULL,
    html        TEXT,
    text        TEXT,
    attachments TEXT NOT NULL DEFAULT '',
    -- The message exactly as the server sent it. Kept so that an attachment
    -- can be opened offline, and so that decoding one never costs a refetch.
    raw         BLOB,
    PRIMARY KEY (account_id, mailbox, uid)
);

-- Search. An external-content index, so the words live once: `messages` is
-- still the only copy of the text, and this table holds the postings that
-- point at its rowids. `LIKE '%q%'` used to do this job and could not keep
-- doing it — it reads every cached row of the account, which was tolerable
-- at a window of two hundred and is not once a folder is backfilled.
--
-- `remove_diacritics 2` is not a nicety in a client that ships nine
-- languages: without it "Müller" and "Muller" are different words, and the
-- person typing is the one who does not know which one was in the mail.
CREATE VIRTUAL TABLE messages_fts USING fts5(
    subject, from_name, from_addr, preview,
    content = 'messages',
    content_rowid = 'rowid',
    tokenize = "unicode61 remove_diacritics 2"
);

-- The three triggers are what makes the index true rather than nearly true.
-- The update one matters most here: `put_body` writes the preview LONG after
-- the header row was inserted, so an index maintained only on insert would
-- never hold a single preview.
CREATE TRIGGER messages_fts_insert AFTER INSERT ON messages BEGIN
    INSERT INTO messages_fts (rowid, subject, from_name, from_addr, preview)
    VALUES (new.rowid, new.subject, new.from_name, new.from_addr, new.preview);
END;

CREATE TRIGGER messages_fts_delete AFTER DELETE ON messages BEGIN
    INSERT INTO messages_fts (messages_fts, rowid, subject, from_name, from_addr, preview)
    VALUES ('delete', old.rowid, old.subject, old.from_name, old.from_addr, old.preview);
END;

CREATE TRIGGER messages_fts_update AFTER UPDATE ON messages BEGIN
    INSERT INTO messages_fts (messages_fts, rowid, subject, from_name, from_addr, preview)
    VALUES ('delete', old.rowid, old.subject, old.from_name, old.from_addr, old.preview);
    INSERT INTO messages_fts (rowid, subject, from_name, from_addr, preview)
    VALUES (new.rowid, new.subject, new.from_name, new.from_addr, new.preview);
END;
"#;

/// What the calendar side keeps: where an account's calendars are, the
/// calendars, and the event files of the stretch of time last looked at. Cache
/// like the rest — the server has all of it — but created with `IF NOT EXISTS`
/// beside the accounts instead of in `CACHE`, so that adding calendars did not
/// cost anyone their cached mail (a version bump wipes it).
const CALENDAR_CACHE: &str = r#"
CREATE TABLE IF NOT EXISTS calendar_homes (
    account_id TEXT PRIMARY KEY,
    home_url   TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS calendars (
    account_id   TEXT NOT NULL,
    id           TEXT NOT NULL,
    url          TEXT NOT NULL,
    name         TEXT NOT NULL,
    color        TEXT NOT NULL DEFAULT '',
    read_only    INTEGER NOT NULL DEFAULT 0,
    -- The server's mark of the calendar's state at the time `calendar_events`
    -- was last brought up to date, and the stretch of time that covered.
    ctag         TEXT NOT NULL DEFAULT '',
    sync_token   TEXT NOT NULL DEFAULT '',
    position     INTEGER NOT NULL DEFAULT 0,
    covered_from INTEGER NOT NULL DEFAULT 0,
    covered_to   INTEGER NOT NULL DEFAULT 0,
    events       INTEGER NOT NULL DEFAULT 1,
    todos        INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, id)
);

-- One row per event file. The file itself is kept (`ics`), not the occurrences:
-- a repeating event is then right in any month, offline, and an edit starts
-- from what the server sent. `first_start` and `last_end` say when the file
-- can be reached at all (`last_end` is the largest number for a rule with no end).
CREATE TABLE IF NOT EXISTS calendar_events (
    account_id  TEXT NOT NULL,
    calendar_id TEXT NOT NULL,
    href        TEXT NOT NULL,
    etag        TEXT NOT NULL DEFAULT '',
    ics         TEXT NOT NULL,
    first_start INTEGER NOT NULL DEFAULT 0,
    last_end    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, calendar_id, href)
);

CREATE INDEX IF NOT EXISTS calendar_events_by_start ON calendar_events (account_id, calendar_id, first_start);
"#;

/// A calendar as the cache holds it.
#[derive(Debug, Clone)]
pub struct StoredCalendar {
    pub id: String,
    pub url: String,
    pub name: String,
    pub color: String,
    pub read_only: bool,
    pub ctag: String,
    pub position: u32,
    pub covered_from: i64,
    pub covered_to: i64,
    /// Holds events / holds reminders (a list of the Reminders kind).
    pub events: bool,
    pub todos: bool,
}

/// One alias to a line: the address, a tab, the name, a tab, 1 or 0 for on or off. Neither may hold a line
/// break or a tab, which neither an address nor a name needs.
fn encode_aliases(list: &[crate::model::SenderAlias]) -> String {
    list.iter()
        .map(|a| {
            format!(
                "{}\t{}\t{}",
                a.email.replace(['\t', '\n'], " "),
                a.name.replace(['\t', '\n'], " "),
                if a.enabled { "1" } else { "0" }
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn decode_aliases(raw: &str) -> Vec<crate::model::SenderAlias> {
    raw.lines()
        .filter_map(|l| {
            let mut parts = l.split('\t');
            let email = parts.next().unwrap_or("").trim();
            let name = parts.next().unwrap_or("").trim();
            // A line from before the switch existed has no third field: on.
            let enabled = parts.next().map(|f| f.trim() != "0").unwrap_or(true);
            (!email.is_empty()).then(|| crate::model::SenderAlias { email: email.to_string(), name: name.to_string(), enabled })
        })
        .collect()
}

/// Somebody who wrote since a certain time.
#[derive(Debug, Default)]
pub struct SenderSince {
    pub addr: String,
    pub count: u32,
    pub last_unix: i64,
    /// Folder, number and the sender's name in it.
    pub kept: Vec<(String, u32, String)>,
}

impl Store {
    /// `path` of ":memory:" gives a throwaway store — that is what the tests use.
    pub fn open(path: &str) -> Result<Self, MailError> {
        let db = Connection::open(path)?;
        db.pragma_update(None, "journal_mode", "WAL")?;
        // With the write-ahead log, NORMAL cannot corrupt the file; at worst the
        // last moments before a power cut are lost, and the mail is re-synced.
        db.pragma_update(None, "synchronous", "NORMAL")?;
        db.pragma_update(None, "foreign_keys", "ON")?;
        let mut store = Self { db };
        store.migrate()?;
        Ok(store)
    }

    /// The cache is dropped and re-synced instead of migrated; the accounts
    /// table survives, because nobody else has a copy of it.
    fn migrate(&mut self) -> Result<(), MailError> {
        self.db.execute_batch(ACCOUNTS)?;
        // Translations cost the person money and a provider's time, so, like
        // accounts, they are not thrown away when the cache is rebuilt.
        self.db.execute_batch(
            "CREATE TABLE IF NOT EXISTS translations (
                account_id TEXT NOT NULL,
                mailbox    TEXT NOT NULL,
                uid        INTEGER NOT NULL,
                lang       TEXT NOT NULL,
                model      TEXT NOT NULL,
                body       TEXT NOT NULL,
                made_at    INTEGER NOT NULL,
                PRIMARY KEY (account_id, mailbox, uid, lang)
             );",
        )?;
        // The names people give their mailboxes. Like accounts, nobody else
        // remembers them, so a cache wipe leaves them alone.
        self.db.execute_batch(
            "CREATE TABLE IF NOT EXISTS account_labels (
                account_id TEXT PRIMARY KEY,
                label      TEXT NOT NULL
             );",
        )?;
        self.db.execute_batch(crate::snooze::TABLE)?;
        self.db.execute_batch(crate::awaited::TABLE)?;
        self.db.execute_batch(crate::files::TABLE)?;
        self.db.execute_batch(CALENDAR_CACHE)?;
        // Calendars made before reminders: events only, until the server says more.
        let has_kinds: bool = self.db.query_row(
            "SELECT count(*) FROM pragma_table_info('calendars') WHERE name = 'events'",
            [],
            |r| r.get::<_, i64>(0),
        )? > 0;
        if !has_kinds {
            self.db.execute_batch(
                "ALTER TABLE calendars ADD COLUMN events INTEGER NOT NULL DEFAULT 1;
                 ALTER TABLE calendars ADD COLUMN todos INTEGER NOT NULL DEFAULT 0;",
            )?;
        }
        // Accounts made before JMAP have no protocol column, and this table is
        // never dropped, so it is widened in place.
        let has_protocol: bool = self.db.query_row(
            "SELECT count(*) FROM pragma_table_info('accounts') WHERE name = 'protocol'",
            [],
            |r| r.get::<_, i64>(0),
        )? > 0;
        if !has_protocol {
            self.db.execute_batch(
                "ALTER TABLE accounts ADD COLUMN protocol TEXT NOT NULL DEFAULT 'imap';
                 ALTER TABLE accounts ADD COLUMN jmap_url TEXT NOT NULL DEFAULT '';",
            )?;
        }
        // Connection settings added after the first release: widened in place too.
        let has_security: bool = self.db.query_row(
            "SELECT count(*) FROM pragma_table_info('accounts') WHERE name = 'imap_security'",
            [],
            |r| r.get::<_, i64>(0),
        )? > 0;
        if !has_security {
            self.db.execute_batch(
                "ALTER TABLE accounts ADD COLUMN imap_security TEXT NOT NULL DEFAULT 'auto';
                 ALTER TABLE accounts ADD COLUMN smtp_security TEXT NOT NULL DEFAULT 'auto';
                 ALTER TABLE accounts ADD COLUMN smtp_login TEXT NOT NULL DEFAULT '';
                 ALTER TABLE accounts ADD COLUMN trusted_cert TEXT NOT NULL DEFAULT '';
                 ALTER TABLE accounts ADD COLUMN use_calendar INTEGER NOT NULL DEFAULT 0;",
            )?;
        }
        let has_reminders: bool = self.db.query_row(
            "SELECT COUNT(*) FROM pragma_table_info('accounts') WHERE name = 'use_reminders'",
            [],
            |r| r.get::<_, i64>(0),
        )? > 0;
        if !has_reminders {
            self.db.execute_batch(
                "ALTER TABLE accounts ADD COLUMN use_reminders INTEGER NOT NULL DEFAULT 0;
                 ALTER TABLE accounts ADD COLUMN use_mail INTEGER NOT NULL DEFAULT 1;",
            )?;
        }
        let has_calendar_login: bool = self.db.query_row(
            "SELECT COUNT(*) FROM pragma_table_info('accounts') WHERE name = 'calendar_login'",
            [],
            |r| r.get::<_, i64>(0),
        )? > 0;
        if !has_calendar_login {
            self.db.execute_batch(
                "ALTER TABLE accounts ADD COLUMN calendar_server TEXT NOT NULL DEFAULT '';
                 ALTER TABLE accounts ADD COLUMN calendar_login TEXT NOT NULL DEFAULT '';",
            )?;
        }
        let has_aliases: bool = self.db.query_row(
            "SELECT COUNT(*) FROM pragma_table_info('accounts') WHERE name = 'aliases'",
            [],
            |r| r.get::<_, i64>(0),
        )? > 0;
        if !has_aliases {
            self.db.execute_batch("ALTER TABLE accounts ADD COLUMN aliases TEXT NOT NULL DEFAULT '';")?;
        }
        let version: i32 = self.db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version == SCHEMA_VERSION {
            self.db.execute_batch(crate::files::TRIGGER)?;
            return Ok(());
        }
        // The index goes FIRST and its triggers with it: dropping `messages`
        // under a live `AFTER DELETE` trigger would have the trigger write
        // into an index whose content table is being removed in the same
        // batch, and the order is the only thing that keeps that from being a
        // migration that fails on second run.
        self.db.execute_batch(
            "DROP TRIGGER IF EXISTS messages_fts_insert;
             DROP TRIGGER IF EXISTS messages_fts_delete;
             DROP TRIGGER IF EXISTS messages_fts_update;
             DROP TABLE IF EXISTS messages_fts;
             DROP TABLE IF EXISTS bodies;
             DROP TABLE IF EXISTS messages;
             DROP TABLE IF EXISTS mailboxes;
             DROP TABLE IF EXISTS jmap_ids;
             DROP TABLE IF EXISTS jmap_mailboxes;
             DROP TABLE IF EXISTS jmap_state;
             DROP TABLE IF EXISTS calendar_events;
             DROP TABLE IF EXISTS calendars;
             DROP TABLE IF EXISTS calendar_homes;
             DELETE FROM letter_files;",
        )?;
        self.db.execute_batch(CACHE)?;
        self.db.execute_batch(crate::files::TRIGGER)?;
        self.db.execute_batch(CALENDAR_CACHE)?;
        self.db.pragma_update(None, "user_version", SCHEMA_VERSION)?;
        Ok(())
    }

    pub fn upsert_account(&self, cfg: &AccountConfig) -> Result<(), MailError> {
        self.db.execute(
            "INSERT INTO accounts (id, email, display_name, imap_host, imap_port,
                                   smtp_host, smtp_port, login, added_at,
                                   protocol, jmap_url, imap_security, smtp_security,
                                   smtp_login, trusted_cert, use_calendar,
                                   calendar_server, calendar_login, aliases, use_reminders, use_mail)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, unixepoch(), ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20)
             ON CONFLICT(id) DO UPDATE SET
                email = excluded.email,
                display_name = excluded.display_name,
                imap_host = excluded.imap_host,
                imap_port = excluded.imap_port,
                smtp_host = excluded.smtp_host,
                smtp_port = excluded.smtp_port,
                login = excluded.login,
                protocol = excluded.protocol,
                jmap_url = excluded.jmap_url,
                imap_security = excluded.imap_security,
                smtp_security = excluded.smtp_security,
                smtp_login = excluded.smtp_login,
                trusted_cert = excluded.trusted_cert,
                use_calendar = excluded.use_calendar,
                calendar_server = excluded.calendar_server,
                calendar_login = excluded.calendar_login,
                aliases = excluded.aliases,
                use_reminders = excluded.use_reminders,
                use_mail = excluded.use_mail",
            params![
                cfg.id,
                cfg.email,
                cfg.display_name,
                cfg.imap_host,
                cfg.imap_port,
                cfg.smtp_host,
                cfg.smtp_port,
                cfg.login,
                cfg.protocol.as_str(),
                cfg.jmap_url,
                cfg.imap_security.as_str(),
                cfg.smtp_security.as_str(),
                cfg.smtp_login,
                cfg.trusted_cert,
                cfg.use_calendar,
                cfg.calendar_server,
                cfg.calendar_login,
                encode_aliases(&cfg.aliases),
                cfg.use_reminders,
                cfg.use_mail
            ],
        )?;
        Ok(())
    }

    pub fn accounts(&self) -> Result<Vec<AccountConfig>, MailError> {
        let mut stmt = self.db.prepare(
            "SELECT id, email, display_name, imap_host, imap_port, smtp_host, smtp_port, login,
                    protocol, jmap_url, imap_security, smtp_security, smtp_login, trusted_cert,
                    use_calendar, calendar_server, calendar_login, aliases, use_reminders, use_mail
             FROM accounts ORDER BY added_at",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(AccountConfig {
                    id: r.get(0)?,
                    email: r.get(1)?,
                    display_name: r.get(2)?,
                    imap_host: r.get(3)?,
                    imap_port: r.get(4)?,
                    smtp_host: r.get(5)?,
                    smtp_port: r.get(6)?,
                    login: r.get(7)?,
                    protocol: MailProtocol::parse(&r.get::<_, String>(8)?),
                    jmap_url: r.get(9)?,
                    imap_security: ConnectionSecurity::parse(&r.get::<_, String>(10)?),
                    smtp_security: ConnectionSecurity::parse(&r.get::<_, String>(11)?),
                    smtp_login: r.get(12)?,
                    trusted_cert: r.get(13)?,
                    use_calendar: r.get::<_, i64>(14)? != 0,
                    calendar_server: r.get(15)?,
                    calendar_login: r.get(16)?,
                    aliases: decode_aliases(&r.get::<_, String>(17)?),
                    use_reminders: r.get::<_, i64>(18)? != 0,
                    use_mail: r.get::<_, i64>(19)? != 0,
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    /// Give a mailbox a name of the person's own. An empty name takes it away.
    pub fn set_account_label(&self, account_id: &str, label: &str) -> Result<(), MailError> {
        let label = label.trim();
        if label.is_empty() {
            self.db.execute("DELETE FROM account_labels WHERE account_id = ?1", [account_id])?;
        } else {
            self.db.execute(
                "INSERT INTO account_labels (account_id, label) VALUES (?1, ?2)
                 ON CONFLICT(account_id) DO UPDATE SET label = excluded.label",
                params![account_id, label],
            )?;
        }
        Ok(())
    }

    pub fn account_labels(&self) -> Result<Vec<(String, String)>, MailError> {
        let mut stmt = self.db.prepare("SELECT account_id, label FROM account_labels")?;
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    /// The newest cached copy of a message with this `Message-ID` in a folder.
    /// How an undo finds a message again after a move gave it a new uid, and
    /// how a transfer knows the other mailbox already has it.
    pub fn find_by_message_id(
        &self,
        account_id: &str,
        mailbox: &str,
        message_id: &str,
    ) -> Result<Option<MessageHeader>, MailError> {
        if message_id.trim().is_empty() {
            return Ok(None);
        }
        let row = self
            .db
            .query_row(
                "SELECT account_id, mailbox, uid, subject, from_name, from_addr, to_addrs,
                        cc_addrs, reply_to, message_id, in_reply_to, refs,
                        date_unix, seen, flagged, has_attachments, preview, size
                 FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND message_id = ?3
                 ORDER BY uid DESC LIMIT 1",
                params![account_id, mailbox, message_id],
                row_to_header,
            )
            .optional()?;
        Ok(row)
    }

    /// The cached letter with this `Message-ID` (without its angle brackets) in any folder of any mailbox;
    /// a copy in the Trash or among the junk only when there is no other.
    pub fn letter_with_id(&self, bare: &str) -> Result<Option<MessageHeader>, MailError> {
        if bare.is_empty() {
            return Ok(None);
        }
        Ok(self
            .db
            .query_row(
                "SELECT m.account_id, m.mailbox, m.uid, m.subject, m.from_name, m.from_addr, m.to_addrs,
                        m.cc_addrs, m.reply_to, m.message_id, m.in_reply_to, m.refs,
                        m.date_unix, m.seen, m.flagged, m.has_attachments, m.preview, m.size
                 FROM messages m LEFT JOIN mailboxes b ON b.account_id = m.account_id AND b.name = m.mailbox
                 WHERE m.message_id IN (?1, ?2)
                 ORDER BY coalesce(b.role, '') IN ('trash', 'junk'), coalesce(b.role, '') != 'inbox' LIMIT 1",
                params![bare, format!("<{bare}>")],
                row_to_header,
            )
            .optional()?)
    }

    /// The cached letters with one of these `Message-ID`s, in any folder of the mailbox, oldest first.
    pub fn with_message_ids(&self, account_id: &str, ids: &[&str]) -> Result<Vec<MessageHeader>, MailError> {
        let mut out: Vec<MessageHeader> = Vec::new();
        let mut q = self.db.prepare(
            "SELECT account_id, mailbox, uid, subject, from_name, from_addr, to_addrs,
                    cc_addrs, reply_to, message_id, in_reply_to, refs,
                    date_unix, seen, flagged, has_attachments, preview, size
             FROM messages WHERE account_id = ?1 AND message_id = ?2 LIMIT 1",
        )?;
        for id in ids {
            if let Some(h) = q.query_row(params![account_id, id], row_to_header).optional()? {
                out.push(h);
            }
        }
        out.sort_by_key(|h| h.date_unix);
        Ok(out)
    }

    pub fn account(&self, id: &str) -> Result<AccountConfig, MailError> {
        self.accounts()?
            .into_iter()
            .find(|a| a.id == id)
            .ok_or_else(|| MailError::NotFound { what: format!("account {id}") })
    }

    /// Removing an account takes its cache with it — no orphan rows, and the
    /// user's expectation is that "remove" means the mail is off the disk.
    pub fn translation(&self, account_id: &str, mailbox: &str, uid: u32, lang: &str) -> Result<Option<String>, MailError> {
        Ok(self
            .db
            .query_row(
                "SELECT body FROM translations WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3 AND lang = ?4",
                rusqlite::params![account_id, mailbox, uid, lang],
                |r| r.get::<_, String>(0),
            )
            .optional()?)
    }

    pub fn put_translation(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
        lang: &str,
        model: &str,
        body: &str,
    ) -> Result<(), MailError> {
        self.db.execute(
            "INSERT INTO translations (account_id, mailbox, uid, lang, model, body, made_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, unixepoch())
             ON CONFLICT(account_id, mailbox, uid, lang) DO UPDATE SET
                model = excluded.model, body = excluded.body, made_at = excluded.made_at",
            rusqlite::params![account_id, mailbox, uid, lang, model, body],
        )?;
        Ok(())
    }

    pub fn delete_account(&self, id: &str) -> Result<(), MailError> {
        self.db.execute("DELETE FROM translations WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM bodies WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM messages WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM mailboxes WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM jmap_ids WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM jmap_mailboxes WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM jmap_state WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM account_labels WHERE account_id = ?1", [id])?;
        self.clear_calendar_cache(id)?;
        self.db.execute("DELETE FROM accounts WHERE id = ?1", [id])?;
        Ok(())
    }

    /// Forget what was cached for an account (letters, bodies, translations,
    /// folder lists, JMAP ids) but keep the account itself, its name and its
    /// place: for an account whose server was changed, where the old UIDs and
    /// ids mean nothing.
    pub fn clear_account_cache(&self, id: &str) -> Result<(), MailError> {
        self.db.execute("DELETE FROM translations WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM bodies WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM messages WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM mailboxes WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM jmap_ids WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM jmap_mailboxes WHERE account_id = ?1", [id])?;
        self.db.execute("DELETE FROM jmap_state WHERE account_id = ?1", [id])?;
        self.clear_calendar_cache(id)?;
        Ok(())
    }

    // MARK: - Calendars

    pub fn clear_calendar_cache(&self, account_id: &str) -> Result<(), MailError> {
        self.db.execute("DELETE FROM calendar_events WHERE account_id = ?1", [account_id])?;
        self.db.execute("DELETE FROM calendars WHERE account_id = ?1", [account_id])?;
        self.db.execute("DELETE FROM calendar_homes WHERE account_id = ?1", [account_id])?;
        Ok(())
    }

    pub fn calendar_home(&self, account_id: &str) -> Result<Option<String>, MailError> {
        Ok(self
            .db
            .query_row("SELECT home_url FROM calendar_homes WHERE account_id = ?1", [account_id], |r| r.get(0))
            .optional()?)
    }

    pub fn set_calendar_home(&self, account_id: &str, home: &str) -> Result<(), MailError> {
        self.db.execute(
            "INSERT INTO calendar_homes (account_id, home_url) VALUES (?1, ?2)
             ON CONFLICT(account_id) DO UPDATE SET home_url = excluded.home_url",
            params![account_id, home],
        )?;
        Ok(())
    }

    pub fn forget_calendar_home(&self, account_id: &str) -> Result<(), MailError> {
        self.db.execute("DELETE FROM calendar_homes WHERE account_id = ?1", [account_id])?;
        Ok(())
    }

    fn stored_calendar(r: &rusqlite::Row) -> rusqlite::Result<StoredCalendar> {
        Ok(StoredCalendar {
            id: r.get(0)?,
            url: r.get(1)?,
            name: r.get(2)?,
            color: r.get(3)?,
            read_only: r.get::<_, i64>(4)? != 0,
            ctag: r.get(5)?,
            position: r.get::<_, i64>(6)?.max(0) as u32,
            covered_from: r.get(7)?,
            covered_to: r.get(8)?,
            events: r.get::<_, i64>(9)? != 0,
            todos: r.get::<_, i64>(10)? != 0,
        })
    }

    const CALENDAR_COLUMNS: &'static str =
        "id, url, name, color, read_only, ctag, position, covered_from, covered_to, events, todos";

    pub fn calendars(&self, account_id: &str) -> Result<Vec<StoredCalendar>, MailError> {
        let mut stmt = self.db.prepare(&format!(
            "SELECT {} FROM calendars WHERE account_id = ?1 ORDER BY position, lower(name)",
            Self::CALENDAR_COLUMNS
        ))?;
        let rows = stmt.query_map([account_id], Self::stored_calendar)?.collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn calendar(&self, account_id: &str, id: &str) -> Result<StoredCalendar, MailError> {
        self.db
            .query_row(
                &format!("SELECT {} FROM calendars WHERE account_id = ?1 AND id = ?2", Self::CALENDAR_COLUMNS),
                params![account_id, id],
                Self::stored_calendar,
            )
            .optional()?
            .ok_or_else(|| MailError::NotFound { what: format!("calendar {id}") })
    }

    /// Make the cached list of calendars what the server just said. A calendar
    /// that is gone takes its events with it; one that stays keeps its events
    /// and the mark they were fetched at, which only `store_calendar_window` moves.
    pub fn replace_calendars(&mut self, account_id: &str, list: &[crate::caldav::RemoteCalendar]) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        for (i, c) in list.iter().enumerate() {
            tx.execute(
                "INSERT INTO calendars (account_id, id, url, name, color, read_only, sync_token, position, events, todos)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
                 ON CONFLICT(account_id, id) DO UPDATE SET
                    url = excluded.url, name = excluded.name, color = excluded.color,
                    read_only = excluded.read_only, position = excluded.position,
                    events = excluded.events, todos = excluded.todos",
                params![account_id, c.id, c.url, c.name, c.color, c.read_only, c.sync_token, i as i64, c.events, c.todos],
            )?;
        }
        let keep: std::collections::HashSet<&str> = list.iter().map(|c| c.id.as_str()).collect();
        let known: Vec<String> = {
            let mut stmt = tx.prepare("SELECT id FROM calendars WHERE account_id = ?1")?;
            let rows = stmt.query_map([account_id], |r| r.get::<_, String>(0))?.collect::<Result<Vec<_>, _>>()?;
            rows
        };
        for id in known.iter().filter(|id| !keep.contains(id.as_str())) {
            tx.execute("DELETE FROM calendar_events WHERE account_id = ?1 AND calendar_id = ?2", params![account_id, id])?;
            tx.execute("DELETE FROM calendars WHERE account_id = ?1 AND id = ?2", params![account_id, id])?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Bring a calendar's cached events up to date for `from..to`: the files
    /// the server listed are written, cached ones that reach into the window
    /// and were NOT listed are gone from the server and are dropped, and the
    /// mark and the covered stretch move along.
    pub fn store_calendar_window(
        &mut self,
        account_id: &str,
        calendar_id: &str,
        window: (i64, i64),
        ctag: &str,
        files: &[crate::caldav::Resource],
    ) -> Result<(), MailError> {
        let (from, to) = window;
        let tx = self.db.transaction()?;
        let listed: std::collections::HashSet<&str> = files.iter().map(|f| f.href.as_str()).collect();
        let reaching: Vec<String> = {
            let mut stmt = tx.prepare(
                "SELECT href FROM calendar_events
                 WHERE account_id = ?1 AND calendar_id = ?2 AND first_start < ?4 AND last_end >= ?3",
            )?;
            let rows = stmt.query_map(params![account_id, calendar_id, from, to], |r| r.get::<_, String>(0))?.collect::<Result<Vec<_>, _>>()?;
            rows
        };
        for href in reaching.iter().filter(|h| !listed.contains(h.as_str())) {
            tx.execute(
                "DELETE FROM calendar_events WHERE account_id = ?1 AND calendar_id = ?2 AND href = ?3",
                params![account_id, calendar_id, href],
            )?;
        }
        for f in files {
            Self::write_calendar_file(&tx, account_id, calendar_id, &f.href, &f.etag, &f.ics)?;
        }
        let (old_ctag, old_from, old_to): (String, i64, i64) = tx
            .query_row(
                "SELECT ctag, covered_from, covered_to FROM calendars WHERE account_id = ?1 AND id = ?2",
                params![account_id, calendar_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?
            .unwrap_or_default();
        // The same state of the calendar as before: what was covered still holds
        // and the new stretch adds to it (if they meet). Otherwise only the new
        // stretch is known to be right.
        let same = !ctag.is_empty() && ctag == old_ctag && old_to > old_from && from <= old_to && to >= old_from;
        let (cover_from, cover_to) = if same { (from.min(old_from), to.max(old_to)) } else { (from, to) };
        tx.execute(
            "UPDATE calendars SET ctag = ?3, covered_from = ?4, covered_to = ?5 WHERE account_id = ?1 AND id = ?2",
            params![account_id, calendar_id, ctag, cover_from, cover_to],
        )?;
        tx.commit()?;
        Ok(())
    }

    fn write_calendar_file(
        db: &Connection,
        account_id: &str,
        calendar_id: &str,
        href: &str,
        etag: &str,
        ics: &str,
    ) -> Result<(), MailError> {
        let (first, last) = crate::ical::bounds(&crate::ical::parse_events(ics));
        db.execute(
            "INSERT INTO calendar_events (account_id, calendar_id, href, etag, ics, first_start, last_end)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(account_id, calendar_id, href) DO UPDATE SET
                etag = excluded.etag, ics = excluded.ics,
                first_start = excluded.first_start, last_end = excluded.last_end",
            params![account_id, calendar_id, href, etag, ics, first, last],
        )?;
        Ok(())
    }

    /// Everything `work` writes goes to the disk in one piece, or not at all.
    pub fn at_once<T>(&self, work: impl FnOnce(&Self) -> Result<T, MailError>) -> Result<T, MailError> {
        let tx = self.db.unchecked_transaction()?;
        let out = work(self)?;
        tx.commit()?;
        Ok(out)
    }

    /// The calendar that belongs to the app itself, made the first time it is asked for.
    pub fn ensure_local_calendar(&self, account_id: &str, id: &str, name: &str, color: &str) -> Result<(), MailError> {
        self.db.execute(
            "INSERT OR IGNORE INTO calendars (account_id, id, url, name, color, read_only, position)
             VALUES (?1, ?2, '', ?3, ?4, 0,
                     CASE WHEN ?2 = 'main' THEN 0
                          ELSE (SELECT COALESCE(MAX(position), 0) + 1 FROM calendars WHERE account_id = ?1) END)",
            params![account_id, id, name, color],
        )?;
        Ok(())
    }

    /// A calendar that is a feed read from a link: read-only, `ctag` holds when it was fetched.
    pub fn put_subscription(&self, account_id: &str, id: &str, url: &str, name: &str, color: &str) -> Result<(), MailError> {
        self.db.execute(
            "INSERT INTO calendars (account_id, id, url, name, color, read_only, position)
             VALUES (?1, ?2, ?3, ?4, ?5, 1,
                     (SELECT COALESCE(MAX(position), -1) + 1 FROM calendars WHERE account_id = ?1))",
            params![account_id, id, url, name, color],
        )?;
        Ok(())
    }

    pub fn set_calendar_fetched(&self, account_id: &str, id: &str, unix: i64) -> Result<(), MailError> {
        self.db.execute(
            "UPDATE calendars SET ctag = ?3 WHERE account_id = ?1 AND id = ?2",
            params![account_id, id, unix.to_string()],
        )?;
        Ok(())
    }

    pub fn remove_calendar(&self, account_id: &str, id: &str) -> Result<(), MailError> {
        self.db.execute("DELETE FROM calendar_events WHERE account_id = ?1 AND calendar_id = ?2", params![account_id, id])?;
        self.db.execute("DELETE FROM calendars WHERE account_id = ?1 AND id = ?2", params![account_id, id])?;
        Ok(())
    }

    /// A list of reminders that belongs to the app itself.
    pub fn ensure_local_list(&self, account_id: &str, id: &str, name: &str, color: &str) -> Result<(), MailError> {
        self.db.execute(
            "INSERT OR IGNORE INTO calendars (account_id, id, url, name, color, read_only, position, events, todos)
             VALUES (?1, ?2, '', ?3, ?4, 0,
                     (SELECT COALESCE(MAX(position), -1) + 1 FROM calendars WHERE account_id = ?1), 0, 1)",
            params![account_id, id, name, color],
        )?;
        Ok(())
    }

    pub fn rename_calendar(&self, account_id: &str, id: &str, name: &str, color: &str) -> Result<(), MailError> {
        self.db.execute(
            "UPDATE calendars SET name = ?3, color = ?4 WHERE account_id = ?1 AND id = ?2",
            params![account_id, id, name, color],
        )?;
        Ok(())
    }

    /// Reminder files of a list, all of them: a list is not read by time.
    pub fn calendar_all_files(&self, account_id: &str, calendar_id: &str) -> Result<Vec<crate::caldav::Resource>, MailError> {
        let mut stmt = self.db.prepare(
            "SELECT href, etag, ics FROM calendar_events WHERE account_id = ?1 AND calendar_id = ?2 ORDER BY href",
        )?;
        let rows = stmt
            .query_map(params![account_id, calendar_id], |r| {
                Ok(crate::caldav::Resource { href: r.get(0)?, etag: r.get(1)?, ics: r.get(2)? })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    /// A list of reminders as the server has it now: what is not listed is gone.
    pub fn replace_todo_files(&mut self, account_id: &str, calendar_id: &str, ctag: &str, files: &[crate::caldav::Resource]) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        tx.execute("DELETE FROM calendar_events WHERE account_id = ?1 AND calendar_id = ?2", params![account_id, calendar_id])?;
        for f in files {
            Self::write_calendar_file(&tx, account_id, calendar_id, &f.href, &f.etag, &f.ics)?;
        }
        tx.execute(
            "UPDATE calendars SET ctag = ?3, covered_from = 1, covered_to = 2 WHERE account_id = ?1 AND id = ?2",
            params![account_id, calendar_id, ctag],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// One cached event file by its address.
    pub fn calendar_file(&self, account_id: &str, calendar_id: &str, href: &str) -> Result<Option<crate::caldav::Resource>, MailError> {
        Ok(self
            .db
            .query_row(
                "SELECT href, etag, ics FROM calendar_events WHERE account_id = ?1 AND calendar_id = ?2 AND href = ?3",
                params![account_id, calendar_id, href],
                |r| Ok(crate::caldav::Resource { href: r.get(0)?, etag: r.get(1)?, ics: r.get(2)? }),
            )
            .optional()?)
    }

    /// One event file, as the server has just accepted it.
    pub fn put_calendar_file(&self, account_id: &str, calendar_id: &str, href: &str, etag: &str, ics: &str) -> Result<(), MailError> {
        Self::write_calendar_file(&self.db, account_id, calendar_id, href, etag, ics)
    }

    pub fn delete_calendar_file(&self, account_id: &str, calendar_id: &str, href: &str) -> Result<(), MailError> {
        self.db.execute(
            "DELETE FROM calendar_events WHERE account_id = ?1 AND calendar_id = ?2 AND href = ?3",
            params![account_id, calendar_id, href],
        )?;
        Ok(())
    }

    /// The cached event files that can reach into `from..to`.
    pub fn calendar_files(&self, account_id: &str, calendar_id: &str, from: i64, to: i64) -> Result<Vec<crate::caldav::Resource>, MailError> {
        let mut stmt = self.db.prepare(
            "SELECT href, etag, ics FROM calendar_events
             WHERE account_id = ?1 AND calendar_id = ?2 AND first_start < ?4 AND last_end >= ?3
             ORDER BY first_start, href",
        )?;
        let rows = stmt
            .query_map(params![account_id, calendar_id, from, to], |r| {
                Ok(crate::caldav::Resource { href: r.get(0)?, etag: r.get(1)?, ics: r.get(2)? })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn replace_mailboxes(
        &mut self,
        account_id: &str,
        boxes: &[MailboxInfo],
    ) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        tx.execute("DELETE FROM mailboxes WHERE account_id = ?1", [account_id])?;
        for b in boxes {
            tx.execute(
                "INSERT INTO mailboxes (account_id, name, display_name, role, total, unread)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![account_id, b.name, b.display_name, b.role.as_str(), b.total, b.unread],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn mailboxes(&self, account_id: &str) -> Result<Vec<MailboxInfo>, MailError> {
        let mut stmt = self.db.prepare(
            "SELECT name, display_name, role, total, unread FROM mailboxes WHERE account_id = ?1",
        )?;
        let mut rows = stmt
            .query_map([account_id], |r| {
                let role: String = r.get(2)?;
                Ok(MailboxInfo {
                    name: r.get(0)?,
                    display_name: r.get(1)?,
                    role: MailboxRole::parse(&role),
                    total: r.get(3)?,
                    unread: r.get(4)?,
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        rows.sort_by(|a, b| {
            a.role
                .sort_rank()
                .cmp(&b.role.sort_rank())
                .then_with(|| a.display_name.to_lowercase().cmp(&b.display_name.to_lowercase()))
        });
        Ok(rows)
    }

    /// UIDVALIDITY is the server saying "forget everything you cached".
    /// Returns true when the cache was dropped.
    pub fn check_uidvalidity(
        &self,
        account_id: &str,
        mailbox: &str,
        uidvalidity: u32,
    ) -> Result<bool, MailError> {
        let known: Option<u32> = self
            .db
            .query_row(
                "SELECT uidvalidity FROM mailboxes WHERE account_id = ?1 AND name = ?2",
                params![account_id, mailbox],
                |r| r.get(0),
            )
            .optional()?;
        let stale = matches!(known, Some(v) if v != 0 && v != uidvalidity);
        if stale {
            self.db.execute(
                "DELETE FROM messages WHERE account_id = ?1 AND mailbox = ?2",
                params![account_id, mailbox],
            )?;
            self.db.execute(
                "DELETE FROM bodies WHERE account_id = ?1 AND mailbox = ?2",
                params![account_id, mailbox],
            )?;
        }
        self.db.execute(
            "UPDATE mailboxes SET uidvalidity = ?3 WHERE account_id = ?1 AND name = ?2",
            params![account_id, mailbox, uidvalidity],
        )?;
        Ok(stale)
    }

    pub fn upsert_headers(&mut self, headers: &[MessageHeader]) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        for h in headers {
            tx.execute(
                "INSERT INTO messages (account_id, mailbox, uid, subject, from_name, from_addr,
                                       to_addrs, cc_addrs, reply_to, message_id, in_reply_to,
                                       refs, date_unix, seen, flagged, has_attachments, size,
                                       preview)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)
                 ON CONFLICT(account_id, mailbox, uid) DO UPDATE SET
                    seen = excluded.seen,
                    flagged = excluded.flagged,
                    has_attachments = max(messages.has_attachments, excluded.has_attachments),
                    preview = CASE WHEN excluded.preview != '' AND messages.preview = ''
                                   THEN excluded.preview ELSE messages.preview END",
                params![
                    h.account_id,
                    h.mailbox,
                    h.uid,
                    h.subject,
                    h.from_name,
                    h.from_addr,
                    h.to_addrs,
                    h.cc_addrs,
                    h.reply_to,
                    h.message_id,
                    h.in_reply_to,
                    h.references,
                    h.date_unix,
                    h.seen as i32,
                    h.flagged as i32,
                    h.has_attachments as i32,
                    h.size,
                    h.preview
                ],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    // MARK: - JMAP id translation

    /// Stable `u32` for each JMAP email id, handing out new ones in the order
    /// given — callers pass oldest first so a larger uid means a newer
    /// message, which is the only thing the rest of the engine assumes.
    pub fn jmap_uids(&mut self, account_id: &str, email_ids: &[String]) -> Result<Vec<u32>, MailError> {
        let tx = self.db.transaction()?;
        let mut next: u32 = tx.query_row(
            "SELECT coalesce(max(uid), 0) FROM jmap_ids WHERE account_id = ?1",
            [account_id],
            |r| r.get(0),
        )?;
        let mut out = Vec::with_capacity(email_ids.len());
        for id in email_ids {
            let known: Option<u32> = tx
                .query_row(
                    "SELECT uid FROM jmap_ids WHERE account_id = ?1 AND email_id = ?2",
                    params![account_id, id],
                    |r| r.get(0),
                )
                .optional()?;
            let uid = match known {
                Some(uid) => uid,
                None => {
                    next += 1;
                    tx.execute(
                        "INSERT INTO jmap_ids (account_id, uid, email_id) VALUES (?1, ?2, ?3)",
                        params![account_id, next, id],
                    )?;
                    next
                }
            };
            out.push(uid);
        }
        tx.commit()?;
        Ok(out)
    }

    pub fn jmap_email_id(&self, account_id: &str, uid: u32) -> Result<String, MailError> {
        self.db
            .query_row(
                "SELECT email_id FROM jmap_ids WHERE account_id = ?1 AND uid = ?2",
                params![account_id, uid],
                |r| r.get(0),
            )
            .optional()?
            .ok_or_else(|| MailError::NotFound { what: format!("message {uid}") })
    }

    pub fn set_jmap_mailboxes(
        &mut self,
        account_id: &str,
        pairs: &[(String, String)],
    ) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        tx.execute("DELETE FROM jmap_mailboxes WHERE account_id = ?1", [account_id])?;
        for (name, id) in pairs {
            tx.execute(
                "INSERT INTO jmap_mailboxes (account_id, name, jmap_id) VALUES (?1, ?2, ?3)",
                params![account_id, name, id],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn jmap_state(&self, account_id: &str, mailbox: &str) -> Result<Option<String>, MailError> {
        Ok(self
            .db
            .query_row(
                "SELECT state FROM jmap_state WHERE account_id = ?1 AND mailbox = ?2",
                params![account_id, mailbox],
                |r| r.get(0),
            )
            .optional()?)
    }

    pub fn set_jmap_state(&self, account_id: &str, mailbox: &str, state: &str) -> Result<(), MailError> {
        self.db.execute(
            "INSERT INTO jmap_state (account_id, mailbox, state) VALUES (?1, ?2, ?3)
             ON CONFLICT(account_id, mailbox) DO UPDATE SET state = excluded.state",
            params![account_id, mailbox, state],
        )?;
        Ok(())
    }

    pub fn clear_jmap_state(&self, account_id: &str, mailbox: &str) -> Result<(), MailError> {
        self.db.execute(
            "DELETE FROM jmap_state WHERE account_id = ?1 AND mailbox = ?2",
            params![account_id, mailbox],
        )?;
        Ok(())
    }

    /// The uid already given to a JMAP email id, if any.
    pub fn jmap_uid_of(&self, account_id: &str, email_id: &str) -> Result<Option<u32>, MailError> {
        Ok(self
            .db
            .query_row(
                "SELECT uid FROM jmap_ids WHERE account_id = ?1 AND email_id = ?2",
                params![account_id, email_id],
                |r| r.get(0),
            )
            .optional()?)
    }

    pub fn jmap_mailbox_id(&self, account_id: &str, name: &str) -> Result<String, MailError> {
        self.db
            .query_row(
                "SELECT jmap_id FROM jmap_mailboxes WHERE account_id = ?1 AND name = ?2",
                params![account_id, name],
                |r| r.get(0),
            )
            .optional()?
            .ok_or_else(|| MailError::NotFound { what: format!("folder {name}") })
    }

    /// The window a JMAP sync looked at, as a date: everything cached that is
    /// at least as new as `since` (or everything, for `None`) and is not in
    /// `live` was deleted elsewhere. IMAP prunes by UID; JMAP ids carry no
    /// order, so age is the only honest boundary.
    pub fn prune_missing_since(
        &mut self,
        account_id: &str,
        mailbox: &str,
        live_uids: &[u32],
        since: Option<i64>,
    ) -> Result<usize, MailError> {
        let list = live_uids.iter().map(|u| u.to_string()).collect::<Vec<_>>().join(",");
        let since = since.unwrap_or(i64::MIN);
        let sql = format!(
            "DELETE FROM bodies WHERE account_id = ?1 AND mailbox = ?2 AND uid NOT IN ({list})
             AND uid IN (SELECT uid FROM messages WHERE account_id = ?1 AND mailbox = ?2
                         AND date_unix >= ?3)"
        );
        self.db.execute(&sql, params![account_id, mailbox, since])?;
        let sql = format!(
            "DELETE FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND uid NOT IN ({list})
             AND date_unix >= ?3"
        );
        Ok(self.db.execute(&sql, params![account_id, mailbox, since])?)
    }

    /// UIDs the server no longer lists were expunged elsewhere.
    pub fn prune_missing(
        &mut self,
        account_id: &str,
        mailbox: &str,
        live_uids: &[u32],
    ) -> Result<usize, MailError> {
        let list = live_uids
            .iter()
            .map(|u| u.to_string())
            .collect::<Vec<_>>()
            .join(",");
        let sql = format!(
            "DELETE FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND uid NOT IN ({list})"
        );
        let gone = self.db.execute(&sql, params![account_id, mailbox])?;
        let sql = format!(
            "DELETE FROM bodies WHERE account_id = ?1 AND mailbox = ?2 AND uid NOT IN ({list})"
        );
        self.db.execute(&sql, params![account_id, mailbox])?;
        Ok(gone)
    }

    pub fn headers(
        &self,
        account_id: &str,
        mailbox: &str,
        limit: u32,
        offset: u32,
    ) -> Result<Vec<MessageHeader>, MailError> {
        self.headers_sorted(account_id, mailbox, limit, offset, MessageSort::DateNewest)
    }

    /// Messages sent from `sent_mailbox` between `min_age` and `max_age` seconds
    /// ago that nothing in any other folder answers: no message whose
    /// `In-Reply-To` is theirs or whose `References` mention them.
    pub fn unanswered(
        &self,
        account_id: &str,
        sent_mailbox: &str,
        now: i64,
        min_age: i64,
        max_age: i64,
        limit: u32,
    ) -> Result<Vec<MessageHeader>, MailError> {
        let mut stmt = self.db.prepare(
            "SELECT m.account_id, m.mailbox, m.uid, m.subject, m.from_name, m.from_addr, m.to_addrs,
                    m.cc_addrs, m.reply_to, m.message_id, m.in_reply_to, m.refs,
                    m.date_unix, m.seen, m.flagged, m.has_attachments, m.preview, m.size
             FROM messages m
             WHERE m.account_id = ?1 AND m.mailbox = ?2
               AND m.date_unix BETWEEN ?3 AND ?4
               AND m.message_id != '' AND m.to_addrs != ''
               AND NOT EXISTS (
                    SELECT 1 FROM messages r
                    WHERE r.account_id = m.account_id AND r.mailbox != m.mailbox
                      AND (r.in_reply_to = m.message_id OR instr(r.refs, m.message_id) > 0))
             ORDER BY m.date_unix DESC LIMIT ?5",
        )?;
        let rows = stmt
            .query_map(params![account_id, sent_mailbox, now - max_age, now - min_age, limit], row_to_header)?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn headers_sorted(
        &self,
        account_id: &str,
        mailbox: &str,
        limit: u32,
        offset: u32,
        sort: MessageSort,
    ) -> Result<Vec<MessageHeader>, MailError> {
        let sql = format!(
            "SELECT account_id, mailbox, uid, subject, from_name, from_addr, to_addrs,
                    cc_addrs, reply_to, message_id, in_reply_to, refs,
                    date_unix, seen, flagged, has_attachments, preview, size
             FROM messages WHERE account_id = ?1 AND mailbox = ?2
             ORDER BY {} LIMIT ?3 OFFSET ?4",
            sort.order_by()
        );
        let mut stmt = self.db.prepare(&sql)?;
        let rows = stmt
            .query_map(params![account_id, mailbox, limit, offset], row_to_header)?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    /// The account's newest headers over all folders a conversation can be spread over: every one but
    /// Drafts, Trash and Junk, and `mailbox` whatever it is. Newest first.
    pub fn headers_for_conversation(&self, account_id: &str, mailbox: &str, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let mut stmt = self.db.prepare(
            "SELECT account_id, mailbox, uid, subject, from_name, from_addr, to_addrs,
                    cc_addrs, reply_to, message_id, in_reply_to, refs,
                    date_unix, seen, flagged, has_attachments, preview, size
             FROM messages WHERE account_id = ?1 AND (mailbox = ?2 OR mailbox NOT IN
                    (SELECT name FROM mailboxes WHERE account_id = ?1 AND role IN ('drafts', 'trash', 'junk')))
             ORDER BY date_unix DESC LIMIT ?3",
        )?;
        let rows = stmt.query_map(params![account_id, mailbox, limit], row_to_header)?.collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    /// What people call themselves in the letters that came from them, by address (lowercased); the
    /// newest letter that gives a name counts. A sent letter is kept with bare addresses.
    pub fn sender_names(&self, addresses: &[String]) -> Result<std::collections::HashMap<String, String>, MailError> {
        let wanted: std::collections::HashSet<String> = addresses.iter().map(|a| a.trim().to_lowercase()).collect();
        let mut out = std::collections::HashMap::new();
        let mut stmt = self.db.prepare("SELECT from_addr, from_name FROM messages WHERE from_name != '' ORDER BY date_unix")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let address = r.get::<_, String>(0)?.to_lowercase();
            if wanted.contains(&address) {
                out.insert(address, r.get(1)?);
            }
        }
        Ok(out)
    }

    /// Search over what is cached, through the FTS5 index.
    ///
    /// **Words with a prefix, not substrings, and that is a real difference.**
    /// `LIKE '%ample%'` used to find "example"; this does not, and in exchange
    /// it stops reading every row of the account on every keystroke — which is
    /// the trade the moment a folder is backfilled past its window. What a
    /// person types into a mail search is the start of a word ("invo" for
    /// "invoice"), and that is what the index answers fastest.
    ///
    /// The query is REBUILT from tokens rather than passed through: FTS5 has
    /// its own syntax (`AND`, `NEAR`, `"`, `*`, `-`), and a subject line typed
    /// into the box is not a query somebody wrote — an unpaired quote would be
    /// a syntax error where the person expects no results, and `-` in front of
    /// a word would silently exclude it.
    pub fn search(
        &self,
        account_id: &str,
        query: &str,
        limit: u32,
    ) -> Result<Vec<MessageHeader>, MailError> {
        self.search_scoped(Some(account_id), None, query, limit)
    }

    /// Search the cache: every mailbox (`account_id` none), one mailbox, or one
    /// folder of it. A folder without a mailbox is meaningless and is ignored.
    pub fn search_scoped(
        &self,
        account_id: Option<&str>,
        mailbox: Option<&str>,
        query: &str,
        limit: u32,
    ) -> Result<Vec<MessageHeader>, MailError> {
        let Some(match_query) = fts_query(query) else { return Ok(vec![]) };
        let mut stmt = self.db.prepare(
            "SELECT m.account_id, m.mailbox, m.uid, m.subject, m.from_name, m.from_addr,
                    m.to_addrs, m.cc_addrs, m.reply_to, m.message_id, m.in_reply_to, m.refs,
                    m.date_unix, m.seen, m.flagged, m.has_attachments, m.preview, m.size
             FROM messages_fts f
             JOIN messages m ON m.rowid = f.rowid
             WHERE messages_fts MATCH ?1
               AND (?2 IS NULL OR m.account_id = ?2)
               AND (?3 IS NULL OR ?2 IS NULL OR m.mailbox = ?3)
             ORDER BY m.date_unix DESC LIMIT ?4",
        )?;
        let rows = stmt
            .query_map(params![match_query, account_id, mailbox, limit], row_to_header)?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn uidvalidity(&self, account_id: &str, mailbox: &str) -> Result<u32, MailError> {
        Ok(self
            .db
            .query_row(
                "SELECT uidvalidity FROM mailboxes WHERE account_id = ?1 AND name = ?2",
                params![account_id, mailbox],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or(0))
    }

    pub fn newest_uid(&self, account_id: &str, mailbox: &str) -> Result<Option<u32>, MailError> {
        Ok(self.db.query_row(
            "SELECT max(uid) FROM messages WHERE account_id = ?1 AND mailbox = ?2",
            params![account_id, mailbox],
            |r| r.get(0),
        )?)
    }

    /// The UID `count` rows from the newest — where a flag refresh starts.
    pub fn uid_floor(&self, account_id: &str, mailbox: &str, count: u32) -> Result<Option<u32>, MailError> {
        Ok(self
            .db
            .query_row(
                "SELECT min(uid) FROM (SELECT uid FROM messages WHERE account_id = ?1 AND mailbox = ?2
                                       ORDER BY uid DESC LIMIT ?3)",
                params![account_id, mailbox, count],
                |r| r.get(0),
            )?)
    }

    /// Fold what the server says about flags and existence back into the
    /// cache: flags change, and anything in `from..` the server no longer
    /// lists was removed elsewhere.
    pub fn apply_flag_snapshot(
        &mut self,
        account_id: &str,
        mailbox: &str,
        from: u32,
        live: &[(u32, bool, bool)],
    ) -> Result<(), MailError> {
        let tx = self.db.transaction()?;
        for (uid, seen, flagged) in live {
            tx.execute(
                "UPDATE messages SET seen = ?4, flagged = ?5
                 WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3
                   AND (seen != ?4 OR flagged != ?5)",
                params![account_id, mailbox, uid, *seen as i32, *flagged as i32],
            )?;
        }
        let list = live.iter().map(|(u, _, _)| u.to_string()).collect::<Vec<_>>().join(",");
        tx.execute(
            &format!(
                "DELETE FROM bodies WHERE account_id = ?1 AND mailbox = ?2 AND uid >= ?3
                 AND uid NOT IN ({list})"
            ),
            params![account_id, mailbox, from],
        )?;
        tx.execute(
            &format!(
                "DELETE FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND uid >= ?3
                 AND uid NOT IN ({list})"
            ),
            params![account_id, mailbox, from],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// The oldest UID this folder has cached — where a backfill starts.
    /// `None` means nothing is cached yet, and then the caller wants an
    /// ordinary sync rather than a page below it.
    pub fn oldest_uid(&self, account_id: &str, mailbox: &str) -> Result<Option<u32>, MailError> {
        let uid: Option<u32> = self.db.query_row(
            "SELECT min(uid) FROM messages WHERE account_id = ?1 AND mailbox = ?2",
            params![account_id, mailbox],
            |r| r.get(0),
        )?;
        Ok(uid)
    }

    pub fn set_seen(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
        seen: bool,
    ) -> Result<(), MailError> {
        self.db.execute(
            "UPDATE messages SET seen = ?4 WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
            params![account_id, mailbox, uid, seen as i32],
        )?;
        Ok(())
    }

    pub fn set_flagged(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
        flagged: bool,
    ) -> Result<(), MailError> {
        self.db.execute(
            "UPDATE messages SET flagged = ?4 WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
            params![account_id, mailbox, uid, flagged as i32],
        )?;
        Ok(())
    }

    pub fn cached_body(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
    ) -> Result<Option<MessageBody>, MailError> {
        let row = self
            .db
            .query_row(
                "SELECT html, text, attachments FROM bodies
                 WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
                params![account_id, mailbox, uid],
                |r| {
                    let html: Option<String> = r.get(0)?;
                    let text: Option<String> = r.get(1)?;
                    let packed: String = r.get(2)?;
                    Ok((html, text, packed))
                },
            )
            .optional()?;
        Ok(row.map(|(html, text, packed)| MessageBody {
            uid,
            html,
            text,
            attachments: crate::mime::unpack_attachments(&packed),
        }))
    }

    /// A cached body whose attachment list was written before attachments could
    /// be placed in the letter, and whose raw message is kept: it is parsed again.
    pub fn body_needs_reparse(&self, account_id: &str, mailbox: &str, uid: u32) -> Result<bool, MailError> {
        let row = self
            .db
            .query_row(
                "SELECT attachments, raw IS NOT NULL FROM bodies WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
                params![account_id, mailbox, uid],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?)),
            )
            .optional()?;
        Ok(row.is_some_and(|(packed, has_raw)| has_raw && crate::mime::packed_is_legacy(&packed)))
    }

    /// `raw` is the message as it arrived; keeping it is what makes attachments
    /// work offline and without a second fetch.
    pub fn put_body(
        &self,
        account_id: &str,
        mailbox: &str,
        body: &MessageBody,
        preview: &str,
        raw: &[u8],
    ) -> Result<(), MailError> {
        self.db.execute(
            "INSERT INTO bodies (account_id, mailbox, uid, html, text, attachments, raw)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(account_id, mailbox, uid) DO UPDATE SET
                html = excluded.html, text = excluded.text,
                attachments = excluded.attachments, raw = excluded.raw",
            params![
                account_id,
                mailbox,
                body.uid,
                body.html,
                body.text,
                crate::mime::pack_attachments(&body.attachments),
                raw
            ],
        )?;
        self.db.execute(
            "UPDATE messages SET preview = ?4, has_attachments = ?5
             WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
            params![
                account_id,
                mailbox,
                body.uid,
                preview,
                !body.attachments.is_empty() as i32
            ],
        )?;
        self.put_files(account_id, mailbox, body.uid, &body.attachments)?;
        Ok(())
    }

    /// One row by UID — what a reply needs so it can quote the right message
    /// without the list having to hand it around.
    pub fn header(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
    ) -> Result<Option<MessageHeader>, MailError> {
        let row = self
            .db
            .query_row(
                "SELECT account_id, mailbox, uid, subject, from_name, from_addr, to_addrs,
                        cc_addrs, reply_to, message_id, in_reply_to, refs,
                        date_unix, seen, flagged, has_attachments, preview, size
                 FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
                params![account_id, mailbox, uid],
                row_to_header,
            )
            .optional()?;
        Ok(row)
    }

    /// The server's name for the folder that plays `role` — where a draft is
    /// saved, where a deleted message goes. `None` when the server has no such
    /// folder, which is a real case and not an error.
    pub fn mailbox_for_role(
        &self,
        account_id: &str,
        role: MailboxRole,
    ) -> Result<Option<String>, MailError> {
        let name: Option<String> = self
            .db
            .query_row(
                "SELECT name FROM mailboxes WHERE account_id = ?1 AND role = ?2 LIMIT 1",
                params![account_id, role.as_str()],
                |r| r.get(0),
            )
            .optional()?;
        Ok(name)
    }

    /// The message exactly as it arrived, if we still have it. This is what
    /// makes opening an attachment work on a plane.
    /// Every sender since `since` with the number of their letters, the date of the last one, and the newest letters
    /// of theirs that are kept whole: where to look whether it is a newsletter.
    pub fn senders_since(&self, account_id: &str, since: i64) -> Result<Vec<SenderSince>, MailError> {
        // Newest first, in one pass.
        let mut all = self.db.prepare(
            "SELECT lower(m.from_addr), m.message_id, m.mailbox, m.uid, m.from_name, m.date_unix,
                    EXISTS (SELECT 1 FROM bodies b WHERE b.account_id = m.account_id AND b.mailbox = m.mailbox AND b.uid = m.uid)
             FROM messages m JOIN mailboxes f ON f.account_id = m.account_id AND f.name = m.mailbox
             WHERE m.account_id = ?1 AND m.date_unix >= ?2 AND m.from_addr <> '' AND f.role NOT IN ('sent', 'drafts', 'trash', 'junk')
             ORDER BY m.date_unix DESC",
        )?;
        let mut senders: std::collections::HashMap<String, (std::collections::HashSet<String>, SenderSince)> = Default::default();
        let mut rows = all.query(params![account_id, since])?;
        while let Some(r) = rows.next()? {
            let (id, mailbox, uid): (String, String, u32) = (r.get(1)?, r.get(2)?, r.get(3)?);
            let addr: String = r.get(0)?;
            let (letters, sender) = senders.entry(addr.clone()).or_insert_with(|| (Default::default(), SenderSince { addr, ..Default::default() }));
            // The same letter in two folders is one.
            letters.insert(if id.is_empty() { format!("{mailbox}\u{1}{uid}") } else { id });
            sender.count = letters.len() as u32;
            sender.last_unix = sender.last_unix.max(r.get(5)?);
            if sender.kept.len() < 2 && r.get::<_, bool>(6)? {
                sender.kept.push((mailbox, uid, r.get(4)?));
            }
        }
        Ok(senders.into_values().map(|(_, s)| s).collect())
    }

    /// The first bytes of a kept letter: its head, without reading what is attached to it.
    pub fn cached_start(&self, account_id: &str, mailbox: &str, uid: u32) -> Result<Vec<u8>, MailError> {
        let row: Option<i64> = self
            .db
            .query_row(
                "SELECT rowid FROM bodies WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3 AND raw IS NOT NULL",
                params![account_id, mailbox, uid],
                |r| r.get(0),
            )
            .optional()?;
        let Some(row) = row else { return Ok(Vec::new()) };
        let blob = self.db.blob_open("main", "bodies", "raw", row, true)?;
        let mut start = vec![0; blob.len().min(65536)];
        blob.read_at_exact(&mut start, 0)?;
        Ok(start)
    }

    pub fn cached_raw(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
    ) -> Result<Option<Vec<u8>>, MailError> {
        let row = self
            .db
            .query_row(
                "SELECT raw FROM bodies WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
                params![account_id, mailbox, uid],
                |r| r.get::<_, Option<Vec<u8>>>(0),
            )
            .optional()?;
        Ok(row.flatten())
    }

    /// Drop the cached body of one message but keep its row. A transfer of a
    /// whole mailbox reads every message once; keeping all of them would copy
    /// the mailbox onto the phone.
    pub fn forget_body(&self, account_id: &str, mailbox: &str, uid: u32) -> Result<(), MailError> {
        self.db.execute(
            "DELETE FROM bodies WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
            params![account_id, mailbox, uid],
        )?;
        Ok(())
    }

    /// Forget one message locally — what a move or a delete leaves behind on
    /// this side once the server has agreed.
    pub fn remove_message(
        &self,
        account_id: &str,
        mailbox: &str,
        uid: u32,
    ) -> Result<(), MailError> {
        self.db.execute(
            "DELETE FROM bodies WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
            params![account_id, mailbox, uid],
        )?;
        self.db.execute(
            "DELETE FROM messages WHERE account_id = ?1 AND mailbox = ?2 AND uid = ?3",
            params![account_id, mailbox, uid],
        )?;
        Ok(())
    }

    /// How many rows a folder has cached. The list uses it to know whether
    /// asking for another page is worth a round trip.
    /// How many flagged messages the account has outside Trash and Junk: one
    /// query, where the badge used to read two hundred headers of every folder.
    pub fn flagged_count(&self, account_id: &str) -> Result<u32, MailError> {
        let n: u32 = self.db.query_row(
            "SELECT count(*) FROM messages m
             JOIN mailboxes b ON b.account_id = m.account_id AND b.name = m.mailbox
             WHERE m.account_id = ?1 AND m.flagged = 1 AND b.role NOT IN ('trash', 'junk')",
            params![account_id],
            |r| r.get(0),
        )?;
        Ok(n)
    }

    pub fn message_count(&self, account_id: &str, mailbox: &str) -> Result<u32, MailError> {
        let n: u32 = self.db.query_row(
            "SELECT count(*) FROM messages WHERE account_id = ?1 AND mailbox = ?2",
            params![account_id, mailbox],
            |r| r.get(0),
        )?;
        Ok(n)
    }

    /// Recount a folder's badge from what is cached. The server's own counts
    /// would need a STATUS per folder on every sync; these are honest about
    /// what the user can actually see.
    pub fn refresh_counts(&self, account_id: &str, mailbox: &str) -> Result<(), MailError> {
        self.db.execute(
            "UPDATE mailboxes SET
                total = (SELECT count(*) FROM messages
                         WHERE account_id = ?1 AND mailbox = ?2),
                unread = (SELECT count(*) FROM messages
                          WHERE account_id = ?1 AND mailbox = ?2 AND seen = 0
                            AND NOT (mailboxes.role = 'inbox' AND EXISTS (SELECT 1 FROM snoozed s
                                     WHERE s.message_id = trim(messages.message_id, '<> ') AND s.until > ?3)))
             WHERE account_id = ?1 AND name = ?2",
            params![account_id, mailbox, crate::snooze::now()],
        )?;
        Ok(())
    }
}

/// What the person typed, as an FTS5 MATCH expression: every run of letters
/// and digits becomes one prefix term, and everything else is dropped.
///
/// `None` when nothing survives — an empty box, or a search for "???". That is
/// "no results", not "match everything", and returning the query would make
/// FTS5 answer with a syntax error the caller would have to explain.
fn fts_query(query: &str) -> Option<String> {
    let terms: Vec<String> = query
        .split(|c: char| !c.is_alphanumeric())
        .filter(|t| !t.is_empty())
        // Quoted, so a term that happens to spell an FTS5 keyword (`and`,
        // `near`) is searched for rather than obeyed. The `*` stays OUTSIDE
        // the quotes, which is where the syntax puts a prefix.
        .map(|t| format!("\"{}\"*", t.replace('"', "")))
        .collect();
    if terms.is_empty() {
        return None;
    }
    // Space between terms is AND in FTS5, which is what a person means by
    // typing two words: narrower, not wider.
    Some(terms.join(" "))
}

pub(crate) fn row_to_header(r: &rusqlite::Row) -> rusqlite::Result<MessageHeader> {
    Ok(MessageHeader {
        account_id: r.get(0)?,
        mailbox: r.get(1)?,
        uid: r.get(2)?,
        subject: r.get(3)?,
        from_name: r.get(4)?,
        from_addr: r.get(5)?,
        to_addrs: r.get(6)?,
        cc_addrs: r.get(7)?,
        reply_to: r.get(8)?,
        message_id: r.get(9)?,
        in_reply_to: r.get(10)?,
        references: r.get(11)?,
        date_unix: r.get(12)?,
        seen: r.get::<_, i32>(13)? != 0,
        flagged: r.get::<_, i32>(14)? != 0,
        has_attachments: r.get::<_, i32>(15)? != 0,
        preview: r.get(16)?,
        size: r.get(17)?,
    })
}

#[cfg(test)]
mod tests {
    use super::{fts_query, Store};
    use crate::model::{MailProtocol, MessageHeader};

    fn header(uid: u32, date: i64) -> MessageHeader {
        MessageHeader {
            account_id: "a".into(),
            mailbox: "Inbox".into(),
            uid,
            subject: format!("m{uid}"),
            from_name: String::new(),
            from_addr: String::new(),
            to_addrs: String::new(),
            cc_addrs: String::new(),
            reply_to: String::new(),
            message_id: String::new(),
            in_reply_to: String::new(),
            references: String::new(),
            date_unix: date,
            seen: false,
            flagged: false,
            has_attachments: false,
            preview: String::new(),
            size: 0,
        }
    }

    #[test]
    fn newsletters_are_told_from_people_and_counted_once() {
        use crate::model::{MailboxInfo, MailboxRole, MessageBody};
        let mut s = Store::open(":memory:").unwrap();
        let boxes = [("Inbox", MailboxRole::Inbox), ("All", MailboxRole::Other), ("Trash", MailboxRole::Trash)]
            .map(|(name, role)| MailboxInfo { name: name.into(), display_name: name.into(), role, total: 0, unread: 0 });
        s.replace_mailboxes("a", &boxes).unwrap();
        let letter = |uid, date, from: &str, mailbox: &str, id: &str| MessageHeader { from_addr: from.into(), mailbox: mailbox.into(), message_id: id.into(), ..header(uid, date) };
        s.upsert_headers(&[
            letter(1, 100, "News@shop.test", "Inbox", "<1>"), letter(2, 200, "news@shop.test", "Inbox", "<2>"), letter(9, 200, "news@shop.test", "All", "<2>"),
            letter(3, 300, "anna@x.test", "Inbox", "<3>"), letter(4, 10, "old@shop.test", "Inbox", "<4>"), letter(5, 400, "gone@shop.test", "Trash", "<5>"),
        ]).unwrap();
        let list = b"From: x\r\nList-Unsubscribe: <https://shop.test/u>\r\nList-Unsubscribe-Post: List-Unsubscribe=One-Click\r\n\r\nHi" as &[u8];
        // In the text of a letter from a person: no way to leave anything.
        let person = b"From: anna\r\n\r\nList-Unsubscribe: <https://x.test/u>\r\n" as &[u8];
        for (uid, mailbox, raw) in [(1, "Inbox", list), (3, "Inbox", person), (4, "Inbox", list), (5, "Trash", list)] {
            s.put_body("a", mailbox, &MessageBody { uid, html: None, text: Some("Hi".into()), attachments: vec![] }, "Hi", raw).unwrap();
        }
        let found = crate::mime::newsletters(&std::sync::Mutex::new(s), "a", 50).unwrap();
        assert_eq!(found.len(), 1, "{found:?}");
        assert_eq!((found[0].from_addr.as_str(), found[0].count, found[0].last_unix, found[0].uid), ("news@shop.test", 2, 200, 1));
        assert!(found[0].leave.one_click);
    }

    #[test]
    fn jmap_ids_become_stable_uids_in_the_order_given() {
        let mut s = Store::open(":memory:").unwrap();
        let first = s.jmap_uids("a", &["x".into(), "y".into()]).unwrap();
        assert_eq!(first, vec![1, 2]);
        // Known ids keep their uid; a new one continues the count.
        let again = s.jmap_uids("a", &["y".into(), "z".into(), "x".into()]).unwrap();
        assert_eq!(again, vec![2, 3, 1]);
        assert_eq!(s.jmap_email_id("a", 3).unwrap(), "z");
        // Another account counts from its own start.
        assert_eq!(s.jmap_uids("b", &["x".into()]).unwrap(), vec![1]);
    }

    #[test]
    fn a_flag_snapshot_updates_flags_and_drops_what_the_server_lost() {
        let mut s = Store::open(":memory:").unwrap();
        s.upsert_headers(&[header(1, 100), header(2, 200), header(3, 300)]).unwrap();
        // Server: 1 is gone, 2 is now read, 3 is flagged.
        s.apply_flag_snapshot("a", "Inbox", 1, &[(2, true, false), (3, false, true)]).unwrap();
        let rows = s.headers("a", "Inbox", 10, 0).unwrap();
        assert_eq!(rows.iter().map(|h| h.uid).collect::<Vec<_>>(), vec![3, 2]);
        assert!(rows.iter().find(|h| h.uid == 2).unwrap().seen);
        assert!(rows.iter().find(|h| h.uid == 3).unwrap().flagged);
        // Messages below the floor are not the snapshot's business.
        s.upsert_headers(&[header(1, 50)]).unwrap();
        s.apply_flag_snapshot("a", "Inbox", 2, &[(2, true, false), (3, false, true)]).unwrap();
        assert_eq!(s.message_count("a", "Inbox").unwrap(), 3);
        // ...but above it, a message the server does not list is gone.
        s.upsert_headers(&[header(10, 400)]).unwrap();
        s.apply_flag_snapshot("a", "Inbox", 2, &[(2, true, false), (3, false, true)]).unwrap();
        assert_eq!(s.newest_uid("a", "Inbox").unwrap(), Some(3));
    }

    #[test]
    fn every_sort_orders_what_it_says() {
        use crate::model::MessageSort::*;
        let mut s = Store::open(":memory:").unwrap();
        let mut a = header(1, 100); a.from_name = "Zed".into(); a.subject = "b".into(); a.seen = true;
        let mut b = header(2, 200); b.from_addr = "amy@x.org".into(); b.subject = "C".into(); b.flagged = true;
        let mut c = header(3, 300); c.from_name = "Mia".into(); c.subject = "a".into(); c.has_attachments = true;
        s.upsert_headers(&[a, b, c]).unwrap();
        let uids = |sort| -> Vec<u32> {
            s.headers_sorted("a", "Inbox", 10, 0, sort).unwrap().iter().map(|h| h.uid).collect()
        };
        assert_eq!(uids(DateNewest), vec![3, 2, 1]);
        assert_eq!(uids(DateOldest), vec![1, 2, 3]);
        assert_eq!(uids(Sender), vec![2, 3, 1]); // amy, Mia, Zed
        assert_eq!(uids(Subject), vec![3, 1, 2]); // a, b, C
        assert_eq!(uids(UnreadFirst), vec![3, 2, 1]);
        assert_eq!(uids(FlaggedFirst)[0], 2);
        assert_eq!(uids(AttachmentsFirst)[0], 3);
    }

    #[test]
    fn flagged_counts_skip_trash_and_junk_and_other_accounts() {
        use crate::model::{MailboxInfo, MailboxRole};
        let mut s = Store::open(":memory:").unwrap();
        let boxes = [("Inbox", MailboxRole::Inbox), ("Trash", MailboxRole::Trash), ("Spam", MailboxRole::Junk)]
            .map(|(name, role)| MailboxInfo { name: name.into(), display_name: name.into(), role, total: 0, unread: 0 });
        s.replace_mailboxes("a", &boxes).unwrap();
        s.replace_mailboxes("b", &boxes).unwrap();
        let flagged = |account: &str, mailbox: &str, uid: u32| {
            let mut h = header(uid, 100);
            h.account_id = account.into();
            h.mailbox = mailbox.into();
            h.flagged = true;
            h
        };
        let mut plain = header(9, 100);
        plain.mailbox = "Inbox".into();
        s.upsert_headers(&[
            flagged("a", "Inbox", 1), flagged("a", "Inbox", 2), flagged("a", "Trash", 3),
            flagged("a", "Spam", 4), flagged("b", "Inbox", 5), plain,
        ]).unwrap();
        assert_eq!(s.flagged_count("a").unwrap(), 2);
        assert_eq!(s.flagged_count("b").unwrap(), 1);
        assert_eq!(s.flagged_count("nobody").unwrap(), 0);
    }

    #[test]
    fn pruning_by_date_keeps_what_is_older_than_the_window() {
        let mut s = Store::open(":memory:").unwrap();
        s.upsert_headers(&[header(1, 100), header(2, 200), header(3, 300), header(4, 400)]).unwrap();
        // The window covered dates >= 300 and the server lists only uid 4 there.
        s.prune_missing_since("a", "Inbox", &[4], Some(300)).unwrap();
        let left: Vec<u32> = s.headers("a", "Inbox", 10, 0).unwrap().iter().map(|h| h.uid).collect();
        assert_eq!(left, vec![4, 2, 1]);
        // A short window means the whole folder was listed.
        s.prune_missing_since("a", "Inbox", &[4], None).unwrap();
        assert_eq!(s.message_count("a", "Inbox").unwrap(), 1);
    }

    #[test]
    fn an_account_saved_before_jmap_is_read_as_imap() {
        let dir = std::env::temp_dir().join(format!("gmc-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&dir);
        {
            // The accounts table as 0.0.2 wrote it: no protocol column.
            let db = rusqlite::Connection::open(&dir).unwrap();
            db.execute_batch(
                "CREATE TABLE accounts (id TEXT PRIMARY KEY, email TEXT NOT NULL,
                    display_name TEXT NOT NULL, imap_host TEXT NOT NULL, imap_port INTEGER NOT NULL,
                    smtp_host TEXT NOT NULL, smtp_port INTEGER NOT NULL, login TEXT NOT NULL,
                    added_at INTEGER NOT NULL);
                 INSERT INTO accounts VALUES ('old','o@x.org','O','imap.x.org',993,'smtp.x.org',465,'o@x.org',1);
                 PRAGMA user_version = 3;",
            )
            .unwrap();
        }
        let s = Store::open(dir.to_str().unwrap()).unwrap();
        let a = s.account("old").unwrap();
        assert_eq!(a.protocol, MailProtocol::Imap);
        assert_eq!(a.imap_host, "imap.x.org");
        drop(s);
        let _ = std::fs::remove_file(&dir);
    }

    fn remote_calendar(id: &str, name: &str) -> crate::caldav::RemoteCalendar {
        crate::caldav::RemoteCalendar {
            id: id.into(),
            url: format!("https://x.org{id}"),
            name: name.into(),
            color: "#112233".into(),
            read_only: false,
            ctag: String::new(),
            sync_token: String::new(),
            order: 0,
            events: true,
            todos: false,
        }
    }

    fn file(href: &str, uid: &str, day: u32) -> crate::caldav::Resource {
        crate::caldav::Resource {
            href: href.into(),
            etag: "\"1\"".into(),
            ics: format!("BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:{uid}\r\nDTSTART:202612{day:02}T090000Z\r\nDTEND:202612{day:02}T100000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"),
        }
    }

    fn day(d: u32) -> i64 {
        chrono::NaiveDate::from_ymd_opt(2026, 12, d).unwrap().and_hms_opt(0, 0, 0).unwrap().and_utc().timestamp()
    }

    #[test]
    fn calendar_files_are_kept_pruned_and_found_by_time() {
        let mut s = Store::open(":memory:").unwrap();
        s.replace_calendars("a", &[remote_calendar("/w/", "Work"), remote_calendar("/h/", "Home")]).unwrap();
        s.store_calendar_window("a", "/w/", (day(1), day(20)), "t1", &[file("/w/a.ics", "a", 5), file("/w/b.ics", "b", 10)]).unwrap();
        let ids = |s: &Store, from, to| -> Vec<String> { s.calendar_files("a", "/w/", from, to).unwrap().into_iter().map(|f| f.href).collect() };
        assert_eq!(ids(&s, day(1), day(20)), vec!["/w/a.ics", "/w/b.ics"]);
        assert_eq!(ids(&s, day(6), day(20)), vec!["/w/b.ics"]);
        // The window is remembered with the server's mark.
        let cal = s.calendar("a", "/w/").unwrap();
        assert_eq!((cal.ctag.as_str(), cal.covered_from, cal.covered_to), ("t1", day(1), day(20)));

        // The server no longer lists a.ics for a window that reaches it: it is gone.
        s.store_calendar_window("a", "/w/", (day(1), day(8)), "t1", &[]).unwrap();
        assert_eq!(ids(&s, day(1), day(31)), vec!["/w/b.ics"]);
        // ...but a file outside the window stays: it was not asked about.
        s.store_calendar_window("a", "/w/", (day(1), day(8)), "t1", &[]).unwrap();
        assert_eq!(ids(&s, day(1), day(31)), vec!["/w/b.ics"]);
        // The same mark adds windows that meet; another mark starts over.
        s.store_calendar_window("a", "/w/", (day(15), day(25)), "t1", &[]).unwrap();
        let cal = s.calendar("a", "/w/").unwrap();
        assert_eq!((cal.covered_from, cal.covered_to), (day(1), day(25)));
        s.store_calendar_window("a", "/w/", (day(2), day(3)), "t2", &[]).unwrap();
        let cal = s.calendar("a", "/w/").unwrap();
        assert_eq!((cal.ctag.as_str(), cal.covered_from, cal.covered_to), ("t2", day(2), day(3)));

        // A calendar the server drops takes its files along; the other is untouched.
        s.put_calendar_file("a", "/h/", "/h/x.ics", "\"9\"", &file("/h/x.ics", "x", 3).ics).unwrap();
        s.replace_calendars("a", &[remote_calendar("/h/", "Home")]).unwrap();
        assert!(s.calendar("a", "/w/").is_err());
        assert!(s.calendar_files("a", "/w/", 0, i64::MAX).unwrap().is_empty());
        assert_eq!(s.calendar_files("a", "/h/", day(1), day(31)).unwrap().len(), 1);
        s.delete_calendar_file("a", "/h/", "/h/x.ics").unwrap();
        assert!(s.calendar_files("a", "/h/", day(1), day(31)).unwrap().is_empty());
    }

    #[test]
    fn a_repeating_file_reaches_every_window_after_it_starts() {
        let mut s = Store::open(":memory:").unwrap();
        s.replace_calendars("a", &[remote_calendar("/w/", "Work")]).unwrap();
        let mut f = file("/w/r.ics", "r", 1);
        f.ics = f.ics.replace("END:VEVENT", "RRULE:FREQ=DAILY\r\nEND:VEVENT");
        s.store_calendar_window("a", "/w/", (day(1), day(2)), "t", &[f]).unwrap();
        assert_eq!(s.calendar_files("a", "/w/", day(20) + 400 * 86400, day(21) + 400 * 86400).unwrap().len(), 1);
        assert!(s.calendar_files("a", "/w/", 0, day(1)).unwrap().is_empty(), "not before it starts");
    }

    /// The calendar cache is cache: a version bump drops it, and the accounts
    /// (which nobody else remembers) stay.
    #[test]
    fn a_schema_bump_drops_the_calendar_cache_but_not_the_accounts() {
        let path = std::env::temp_dir().join(format!("gmc-cal-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&path);
        {
            let mut s = Store::open(path.to_str().unwrap()).unwrap();
            s.upsert_account(&crate::AccountConfig { id: "keep".into(), email: "k@x.org".into(), use_calendar: true, ..Default::default() }).unwrap();
            s.replace_calendars("keep", &[remote_calendar("/w/", "Work")]).unwrap();
            s.set_calendar_home("keep", "https://x.org/cal/").unwrap();
            s.store_calendar_window("keep", "/w/", (day(1), day(20)), "t", &[file("/w/a.ics", "a", 5)]).unwrap();
            assert_eq!(s.calendars("keep").unwrap().len(), 1);
        }
        {
            let db = rusqlite::Connection::open(&path).unwrap();
            db.execute_batch("PRAGMA user_version = 1;").unwrap();
        }
        let s = Store::open(path.to_str().unwrap()).unwrap();
        let a = s.account("keep").unwrap();
        assert!(a.use_calendar);
        assert!(s.calendars("keep").unwrap().is_empty());
        assert!(s.calendar_home("keep").unwrap().is_none());
        assert!(s.calendar_files("keep", "/w/", 0, i64::MAX).unwrap().is_empty());
        // And the tables are usable again.
        let mut s = s;
        s.replace_calendars("keep", &[remote_calendar("/w/", "Work")]).unwrap();
        assert_eq!(s.calendars("keep").unwrap().len(), 1);
        drop(s);
        let _ = std::fs::remove_file(&path);
    }

    /// Deleting an account takes its calendar cache along; changing its server too.
    #[test]
    fn an_account_takes_its_calendars_with_it() {
        let mut s = Store::open(":memory:").unwrap();
        s.upsert_account(&crate::AccountConfig { id: "a".into(), email: "a@x.org".into(), ..Default::default() }).unwrap();
        s.replace_calendars("a", &[remote_calendar("/w/", "Work")]).unwrap();
        s.set_calendar_home("a", "https://x.org/").unwrap();
        s.clear_account_cache("a").unwrap();
        assert!(s.calendars("a").unwrap().is_empty());
        assert!(s.calendar_home("a").unwrap().is_none());
        assert!(s.account("a").is_ok(), "the account itself stays");
        s.replace_calendars("a", &[remote_calendar("/w/", "Work")]).unwrap();
        s.delete_account("a").unwrap();
        assert!(s.calendars("a").unwrap().is_empty());
    }

    /// What a person types is a prefix of a word, and two words mean both.
    #[test]
    fn a_typed_phrase_becomes_prefix_terms() {
        assert_eq!(fts_query("invo").unwrap(), "\"invo\"*");
        assert_eq!(fts_query("Иван счёт").unwrap(), "\"Иван\"* \"счёт\"*");
    }

    /// **FTS5 syntax typed by accident is not syntax.** A subject line carries
    /// quotes, dashes and the word "and"; passed through, an unpaired quote is
    /// a syntax error and a leading dash silently excludes the word somebody
    /// was searching for.
    #[test]
    fn the_index_syntax_is_not_reachable_from_the_search_box() {
        assert_eq!(fts_query("\"open").unwrap(), "\"open\"*");
        assert_eq!(fts_query("-urgent").unwrap(), "\"urgent\"*");
        assert_eq!(fts_query("a AND b").unwrap(), "\"a\"* \"AND\"* \"b\"*");
    }

    /// Nothing to search for is no results, and it has to be said as `None`:
    /// an empty MATCH is an error, and a `*` would be "every message you have".
    #[test]
    fn a_query_with_no_words_is_no_query() {
        assert!(fts_query("").is_none());
        assert!(fts_query("  ").is_none());
        assert!(fts_query("???").is_none());
    }
}
