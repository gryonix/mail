//! Search on the mail server itself.
//!
//! The index in the cache (`Store::search_scoped`) knows a letter's subject, its sender and its first
//! words. A word deeper in the letter, or a letter that was never fetched, only the server can find.
//!
//! **What is found and not cached stays out of the cache.** A folder's cache is one unbroken run from its
//! newest letter down: "load older" goes on from the oldest one in it, and a letter of ten years ago stored
//! there would end that run early and hide everything between. So such a letter is only handed to the
//! caller; opening it fetches its text by uid like any other.

use std::time::Duration;

use futures::future::join_all;

use crate::error::MailError;
use crate::imap::{self, ImapSession};
use crate::model::{MailboxInfo, MailboxRole, MessageHeader};
use crate::MailEngine;

/// What is looked for.
#[derive(Clone, Debug, PartialEq)]
pub enum Wanted {
    /// Every one of these words, anywhere in the letter.
    Words(Vec<String>),
    /// The letter with this `Message-ID`, without its angle brackets.
    Letter(String),
}

impl Wanted {
    /// `None` for a search that says nothing ("", "???").
    pub fn words(query: &str) -> Option<Self> {
        let words: Vec<String> = query
            .split_whitespace()
            .map(|w| w.chars().filter(|c| !c.is_control() && !"\"\\".contains(*c)).collect::<String>())
            .filter(|w| w.chars().any(char::is_alphanumeric))
            .collect();
        (!words.is_empty()).then_some(Self::Words(words))
    }

    pub fn letter(message_id: &str) -> Option<Self> {
        let bare: String = bare_id(message_id).chars().filter(|c| !c.is_control() && !c.is_whitespace() && !"\"\\".contains(*c)).collect();
        (!bare.is_empty()).then_some(Self::Letter(bare))
    }

    /// The arguments of an IMAP `SEARCH`. `literals`: the server takes `{n+}`, the one form in which text
    /// that is not ASCII is allowed; the others mostly take it between quotes too.
    fn imap(&self, literals: bool) -> String {
        let quote = |s: &str| {
            if !s.is_ascii() && literals { format!("{{{}+}}\r\n{s}", s.len()) } else { format!("\"{s}\"") }
        };
        let keys = match self {
            Self::Words(words) => words.iter().map(|w| format!("TEXT {}", quote(w))).collect::<Vec<_>>().join(" "),
            Self::Letter(id) => format!("HEADER Message-ID {}", quote(id)),
        };
        if self.is_ascii() { keys } else { format!("CHARSET UTF-8 {keys}") }
    }

    fn is_ascii(&self) -> bool {
        match self {
            Self::Words(words) => words.iter().all(|w| w.is_ascii()),
            Self::Letter(id) => id.is_ascii(),
        }
    }
}

pub(crate) fn bare_id(message_id: &str) -> &str {
    message_id.trim().trim_start_matches('<').trim_end_matches('>')
}

/// Where people look first. One letter in two folders (Gmail's "All Mail") is shown once, in the first.
fn rank(role: MailboxRole) -> u8 {
    match role {
        MailboxRole::Inbox => 0,
        MailboxRole::Archive => 2,
        MailboxRole::Sent => 3,
        MailboxRole::Other => 1,
        MailboxRole::Drafts => 4,
        MailboxRole::Trash => 5,
        MailboxRole::Junk => 6,
    }
}

/// A server without an index of its own reads every letter for a search; one folder may take this long.
const ONE_FOLDER: Duration = Duration::from_secs(30);

async fn takes_literals(session: &mut ImapSession) -> bool {
    match session.capabilities().await {
        Ok(caps) => caps.iter().any(|c| {
            matches!(c, async_imap::types::Capability::Atom(name)
                if name.eq_ignore_ascii_case("LITERAL+") || name.eq_ignore_ascii_case("LITERAL-"))
        }),
        Err(_) => false,
    }
}

/// Newest first, each letter once.
fn tidy(mut found: Vec<MessageHeader>, limit: u32) -> Vec<MessageHeader> {
    let mut seen = std::collections::HashSet::new();
    found.retain(|h| h.message_id.is_empty() || seen.insert(bare_id(&h.message_id).to_string()));
    found.sort_by_key(|h| std::cmp::Reverse(h.date_unix));
    found.truncate(limit as usize);
    found
}

impl MailEngine {
    pub(crate) async fn on_server(&self, account_id: &str, mailbox: Option<&str>, wanted: Wanted, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let mut folders = self.store.lock().unwrap().mailboxes(account_id)?;
        folders.retain(|f| mailbox.is_none_or(|m| m == f.name));
        folders.sort_by_key(|f| rank(f.role));
        let found = if self.is_jmap(account_id)? {
            self.on_web_server(account_id, folders, wanted, limit).await?
        } else {
            self.on_imap_server(account_id, folders, wanted, limit).await?
        };
        Ok(tidy(self.without_removed(found), limit))
    }

    /// Folder by folder, the session given back between them: opening a letter meanwhile does not wait.
    async fn on_imap_server(&self, account_id: &str, folders: Vec<MailboxInfo>, wanted: Wanted, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let literals = !wanted.is_ascii()
            && self.with_session(account_id, |lease| Box::pin(async move { Ok(takes_literals(&mut lease.session).await) })).await?;
        let query = wanted.imap(literals);
        let one = matches!(wanted, Wanted::Letter(_));
        let (mut found, mut answered, mut failed) = (Vec::new(), false, None);
        for folder in folders {
            match tokio::time::timeout(ONE_FOLDER, self.in_folder(account_id, &folder.name, &query, limit)).await {
                Ok(Ok(rows)) => {
                    answered = true;
                    found.extend(rows);
                    if one && !found.is_empty() { break; }
                }
                // No sign-in, no connection: the next folder would only say the same.
                Ok(Err(e @ (MailError::Auth { .. } | MailError::Network { .. } | MailError::Locked { .. }))) => {
                    failed = Some(e);
                    break;
                }
                Ok(Err(e)) => failed = Some(e),
                Err(_) => failed = Some(MailError::Network { message: "the server took too long to search".into() }),
            }
        }
        match failed {
            Some(e) if !answered => Err(e),
            _ => Ok(found),
        }
    }

    async fn in_folder(&self, account_id: &str, folder: &str, query: &str, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let (name, search) = (folder.to_string(), query.to_string());
        let (validity, uids) = self
            .with_session(account_id, move |lease| {
                Box::pin(async move {
                    lease.mailbox = None;
                    let selected = imap::select(&mut lease.session, &name).await?;
                    lease.mailbox = Some(name);
                    if selected.exists == 0 { return Ok((selected.uidvalidity, vec![])); }
                    let mut uids: Vec<u32> = lease.session.uid_search(search).await?.into_iter().collect();
                    uids.sort_unstable_by(|a, b| b.cmp(a));
                    uids.truncate(limit as usize);
                    Ok((selected.uidvalidity, uids))
                })
            })
            .await?;
        let (mut rows, mut missing) = (Vec::new(), Vec::new());
        {
            let store = self.store.lock().unwrap();
            // Rows of a folder the server has numbered anew describe other letters.
            let same = store.uidvalidity(account_id, folder)? == validity;
            for uid in uids {
                match if same { store.header(account_id, folder, uid)? } else { None } {
                    Some(h) => rows.push(h),
                    None => missing.push(uid),
                }
            }
        }
        if !missing.is_empty() {
            let (id, name) = (account_id.to_string(), folder.to_string());
            rows.extend(
                self.with_session(account_id, move |lease| {
                    Box::pin(async move {
                        imap::ensure_selected(lease, &name).await?;
                        imap::fetch_headers_of(&mut lease.session, &id, &name, &missing).await
                    })
                })
                .await?,
            );
        }
        Ok(rows)
    }

    async fn on_web_server(&self, account_id: &str, folders: Vec<MailboxInfo>, wanted: Wanted, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let known: Vec<(String, String)> = {
            let store = self.store.lock().unwrap();
            folders.iter().filter_map(|f| Some((f.name.clone(), store.jmap_mailbox_id(account_id, &f.name).ok()?))).collect()
        };
        if known.is_empty() { return Ok(vec![]); }
        let (id, places) = (account_id.to_string(), known.clone());
        let rows = self.jmap(account_id, move |c| async move { c.find(&id, &places, &wanted, limit).await }).await?;
        // In the order of `known`: the first of a letter's folders is the one people look in first.
        let rows: Vec<_> = rows
            .into_iter()
            .filter_map(|mut r| {
                r.header.mailbox = known.iter().find(|(_, id)| r.mailbox_ids.contains(id))?.0.clone();
                Some(r)
            })
            .collect();
        let mut store = self.store.lock().unwrap();
        let ids: Vec<String> = rows.iter().rev().map(|r| r.id.clone()).collect();
        let mut uids = store.jmap_uids(account_id, &ids)?;
        uids.reverse();
        Ok(rows.into_iter().zip(uids).map(|(r, uid)| MessageHeader { uid, ..r.header }).collect())
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// The letters of one mailbox (or of one folder of it) that have every word of `query` anywhere in
    /// them, as the server finds them, newest first. Those not in the cache are not put there.
    pub async fn search_server(&self, account_id: String, mailbox: Option<String>, query: String, limit: u32) -> Result<Vec<MessageHeader>, MailError> {
        let Some(wanted) = Wanted::words(&query) else { return Ok(vec![]) };
        self.on_server(&account_id, mailbox.as_deref(), wanted, limit.clamp(1, 200)).await
    }

    /// The letter with this `Message-ID` in any folder of any mailbox: from the cache, else asked of the
    /// servers. `None` when every server that answered has no such letter; an error when none answered.
    pub async fn find_letter(&self, message_id: String) -> Result<Option<MessageHeader>, MailError> {
        let Some(wanted) = Wanted::letter(&message_id) else { return Ok(None) };
        if let Some(h) = self.store.lock().unwrap().letter_with_id(bare_id(&message_id))? {
            return Ok(Some(h));
        }
        let accounts = self.accounts()?;
        let answers = join_all(accounts.iter().filter(|a| a.use_mail).map(|a| self.on_server(&a.id, None, wanted.clone(), 5))).await;
        let (mut answered, mut failed) = (false, None);
        for a in answers {
            match a {
                Ok(rows) => {
                    answered = true;
                    if let Some(h) = rows.into_iter().next() { return Ok(Some(h)); }
                }
                Err(e) => failed = Some(e),
            }
        }
        match failed {
            Some(e) if !answered => Err(e),
            _ => Ok(None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn words_are_asked_for_one_by_one_and_cannot_break_out_of_the_command() {
        assert_eq!(Wanted::words("tent  big").unwrap().imap(false), "TEXT \"tent\" TEXT \"big\"");
        assert_eq!(Wanted::words("a\" ALL\r\nX LOGOUT \\").unwrap().imap(false), "TEXT \"a\" TEXT \"ALL\" TEXT \"X\" TEXT \"LOGOUT\"");
        assert!(Wanted::words(" ??? \" ").is_none());
    }

    #[test]
    fn other_alphabets_name_their_charset_and_use_a_literal_where_the_server_takes_it() {
        let w = Wanted::words("палатка big").unwrap();
        assert_eq!(w.imap(true), "CHARSET UTF-8 TEXT {14+}\r\nпалатка TEXT \"big\"");
        assert_eq!(w.imap(false), "CHARSET UTF-8 TEXT \"палатка\" TEXT \"big\"");
    }

    #[test]
    fn a_letter_is_asked_for_without_its_brackets() {
        assert_eq!(Wanted::letter(" <a@x> ").unwrap().imap(false), "HEADER Message-ID \"a@x\"");
        assert!(Wanted::letter("<>").is_none());
    }
}
