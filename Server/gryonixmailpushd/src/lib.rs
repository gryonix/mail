//! gryonixmailpushd — the optional push relay for gryonixMail.
//!
//! It exists for people who want mail to arrive instantly on a phone and are
//! willing to let a server watch their mailbox for them. Without it the app
//! fetches on a schedule. **Using it means the relay is given the mailbox's
//! password** — the app warns before that happens, the password travels in a
//! hybrid post-quantum sealed box over TLS and is stored encrypted, but the
//! relay must read it to log in, so its operator is trusted with it.
//!
//! One watcher per registration holds IMAP IDLE (or the JMAP event stream)
//! and, when something changes, tells the phone through Apple. How much the
//! push says is the person's choice per mailbox (`notice`): nothing (a silent
//! wake), just "new mail", the sender and subject, or the start of the letter.
//! Anything above "nothing" is encrypted so that Apple only carries it.

pub mod apns;
pub mod db;
pub mod keys;
pub mod live;
pub mod notice;
pub mod oauth;
pub mod server;
pub mod watch;
