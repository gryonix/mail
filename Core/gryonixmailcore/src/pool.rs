//! Keeps IMAP sessions alive between operations.
//!
//! Before this, every read opened a TLS connection, logged in, did one thing
//! and logged out — three round trips of overhead on a one-round-trip request,
//! and on a phone that is most of the wait. Sessions now go back into the pool
//! and the next operation reuses them, keeping the folder it already selected.
//!
//! The pool holds only *idle* sessions: a checked-out one is owned by whoever
//! took it, so there is no shared mutable session and no locking beyond the
//! map itself, which is never held across an await.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::imap::ImapSession;

/// Idle sessions kept per account. Two is enough for the one pattern that
/// actually overlaps: an IDLE watcher parked on the inbox while the user reads.
const MAX_IDLE_PER_ACCOUNT: usize = 2;

/// Past this, a pooled session is assumed dead and dropped unread. Servers cut
/// idle IMAP connections at 30 minutes; we are far more pessimistic because
/// reconnecting is cheap and a stalled command is not.
const MAX_IDLE_AGE: Duration = Duration::from_secs(4 * 60);

/// Under this, the session was in use moments ago and is handed out as is.
/// Above it, a NOOP proves the socket is still there before we trust it with a
/// real command.
const TRUST_WITHOUT_NOOP: Duration = Duration::from_secs(20);

/// A session checked out of the pool, plus the folder it has selected — the
/// point of remembering that is skipping the SELECT on the common case of
/// operating on the same folder twice.
pub struct Lease {
    pub session: ImapSession,
    pub mailbox: Option<String>,
}

impl Lease {
    pub fn new(session: ImapSession) -> Self {
        Self { session, mailbox: None }
    }
}

struct Parked {
    lease: Lease,
    since: Instant,
}

#[derive(Default)]
pub struct Pool {
    idle: Mutex<HashMap<String, Vec<Parked>>>,
}

/// What a caller must do with a session the pool just handed back.
pub enum Checkout {
    /// Fresh enough to use immediately.
    Ready(Lease),
    /// Probably alive, but old enough that it needs a NOOP first.
    Probe(Lease),
    /// Nothing usable parked; open a new connection.
    Empty,
}

impl Pool {
    pub fn new() -> Self {
        Self::default()
    }

    /// Newest first: a session used seconds ago is likelier to still be up
    /// than one that has been sitting since the last sync.
    pub fn take(&self, account_id: &str) -> Checkout {
        let mut map = self.idle.lock().unwrap();
        let Some(list) = map.get_mut(account_id) else { return Checkout::Empty };
        let Some(parked) = list.pop() else { return Checkout::Empty };
        let age = parked.since.elapsed();
        if age > MAX_IDLE_AGE {
            // Everything still parked was returned before this one, so nothing
            // left in here is any fresher.
            list.clear();
            return Checkout::Empty;
        }
        if age < TRUST_WITHOUT_NOOP {
            Checkout::Ready(parked.lease)
        } else {
            Checkout::Probe(parked.lease)
        }
    }

    /// Give a healthy session back. A full pool drops the extra: closing the
    /// socket without LOGOUT is rude but harmless, and the alternative is an
    /// unbounded number of logged-in connections to someone's mail server.
    pub fn put(&self, account_id: &str, lease: Lease) {
        let mut map = self.idle.lock().unwrap();
        let list = map.entry(account_id.to_string()).or_default();
        if list.len() < MAX_IDLE_PER_ACCOUNT {
            list.push(Parked { lease, since: Instant::now() });
        }
    }

    /// Called when an account goes away or its password changes: every parked
    /// session is authenticated as the old credentials.
    pub fn evict(&self, account_id: &str) {
        self.idle.lock().unwrap().remove(account_id);
    }
}
