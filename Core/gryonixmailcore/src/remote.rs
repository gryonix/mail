//! One face for every server the engine reads mail from over HTTP: JMAP,
//! Microsoft Graph and Exchange Web Services. They differ on the wire and
//! agree on what the engine asks, so `lib.rs` has a single "remote" path
//! (ids translated to `u32` uids by the store) instead of one per protocol.

use std::collections::HashMap;
use std::time::Duration;

use tokio::sync::Notify;

use crate::error::MailError;
use crate::jmap::{Changes, RemoteEmail, RemoteMailbox};
use crate::model::{AccountConfig, AttachmentInfo, MailProtocol};
use crate::server_search::Wanted;
use crate::{ews, graph, jmap};

pub enum Remote {
    Jmap(jmap::Client),
    Graph(graph::Client),
    Ews(ews::Client),
}

impl Remote {
    pub async fn connect(config: &AccountConfig, secret: &str) -> Result<Self, MailError> {
        Ok(match config.protocol {
            MailProtocol::Jmap => Self::Jmap(jmap::Client::connect(config, secret).await?),
            MailProtocol::Graph => Self::Graph(graph::Client::connect(config, secret).await?),
            MailProtocol::Ews => Self::Ews(ews::Client::connect(config, secret).await?),
            MailProtocol::Imap => {
                return Err(MailError::Protocol { message: "an IMAP account has no remote client".into() })
            }
        })
    }

    /// What the server calls this account's owner, where it can say.
    pub async fn own_name(&self, email: &str) -> Option<String> {
        match self {
            Self::Jmap(_) => None,
            Self::Graph(c) => c.own_name().await,
            Self::Ews(c) => c.own_name(email).await,
        }
    }

    pub async fn mailboxes(&self) -> Result<Vec<RemoteMailbox>, MailError> {
        match self {
            Self::Jmap(c) => c.mailboxes().await,
            Self::Graph(c) => c.mailboxes().await,
            Self::Ews(c) => c.mailboxes().await,
        }
    }

    pub async fn headers(
        &self,
        account_id: &str,
        mailbox_name: &str,
        mailbox_id: &str,
        position: u32,
        limit: u32,
    ) -> Result<(Vec<RemoteEmail>, String), MailError> {
        match self {
            Self::Jmap(c) => c.headers(account_id, mailbox_name, mailbox_id, position, limit).await,
            Self::Graph(c) => c.headers(account_id, mailbox_name, mailbox_id, position, limit).await,
            Self::Ews(c) => c.headers(account_id, mailbox_name, mailbox_id, position, limit).await,
        }
    }

    /// The letters that have what is `wanted`, in any of these folders (name, id); each row says in
    /// `mailbox_ids` where it is.
    pub async fn find(&self, account_id: &str, folders: &[(String, String)], wanted: &Wanted, limit: u32) -> Result<Vec<RemoteEmail>, MailError> {
        match self {
            Self::Jmap(c) => c.find(account_id, folders, wanted, limit).await,
            Self::Graph(c) => c.find(account_id, folders, wanted, limit).await,
            Self::Ews(c) => c.find(account_id, folders, wanted, limit).await,
        }
    }

    /// Only JMAP has a change feed; for the others "cannot say" sends the
    /// engine back to reading the newest window, which is always right.
    pub async fn changes(&self, since: &str) -> Result<Option<Changes>, MailError> {
        match self {
            Self::Jmap(c) => c.changes(since).await,
            _ => Ok(None),
        }
    }

    pub async fn emails_by_ids(
        &self,
        account_id: &str,
        mailbox_name: &str,
        ids: &[String],
    ) -> Result<Vec<RemoteEmail>, MailError> {
        match self {
            Self::Jmap(c) => c.emails_by_ids(account_id, mailbox_name, ids).await,
            _ => Ok(Vec::new()),
        }
    }

    /// What these letters carry, by the letter's id; nothing of the files themselves is fetched.
    pub async fn files_of(&self, ids: &[String]) -> Result<HashMap<String, Vec<AttachmentInfo>>, MailError> {
        match self {
            Self::Jmap(c) => c.files_of(ids).await,
            Self::Graph(c) => c.files_of(ids).await,
            Self::Ews(c) => c.files_of(ids).await,
        }
    }

    pub async fn raw(&self, id: &str) -> Result<Vec<u8>, MailError> {
        match self {
            Self::Jmap(c) => c.raw(id).await,
            Self::Graph(c) => c.raw(id).await,
            Self::Ews(c) => c.raw(id).await,
        }
    }

    pub async fn set_keyword(&self, id: &str, keyword: &str, on: bool) -> Result<(), MailError> {
        match self {
            Self::Jmap(c) => c.set_keyword(id, keyword, on).await,
            Self::Graph(c) => c.set_keyword(id, keyword, on).await,
            Self::Ews(c) => c.set_keyword(id, keyword, on).await,
        }
    }

    pub async fn move_email(&self, id: &str, from: &str, to: &str) -> Result<(), MailError> {
        match self {
            Self::Jmap(c) => c.move_email(id, from, to).await,
            Self::Graph(c) => c.move_email(id, from, to).await,
            Self::Ews(c) => c.move_email(id, from, to).await,
        }
    }

    pub async fn create_mailbox(&self, name: &str) -> Result<(), MailError> {
        match self {
            Self::Jmap(c) => c.create_mailbox(name).await,
            Self::Graph(c) => c.create_mailbox(name).await,
            Self::Ews(c) => c.create_mailbox(name).await,
        }
    }

    pub async fn destroy(&self, id: &str) -> Result<(), MailError> {
        match self {
            Self::Jmap(c) => c.destroy(id).await,
            Self::Graph(c) => c.destroy(id).await,
            Self::Ews(c) => c.destroy(id).await,
        }
    }

    /// The signature the server keeps for this address: only JMAP has a place for one.
    pub async fn signature(&self, email: &str) -> Result<Option<String>, MailError> {
        match self {
            Self::Jmap(c) => c.signature(email).await,
            _ => Ok(None),
        }
    }

    pub async fn set_signature(&self, email: &str, text: &str) -> Result<(), MailError> {
        match self {
            Self::Jmap(c) => c.set_signature(email, text).await,
            _ => Ok(()),
        }
    }

    pub async fn import(&self, raw: &[u8], mailbox_id: &str, keywords: &[&str]) -> Result<(), MailError> {
        match self {
            Self::Jmap(c) => c.import(raw, mailbox_id, keywords).await,
            Self::Graph(c) => c.import(raw, mailbox_id).await,
            Self::Ews(c) => c.import(raw, mailbox_id).await,
        }
    }

    pub async fn submit(
        &self,
        from: &str,
        own: &str,
        raw: &[u8],
        recipients: &[String],
        bcc: &[String],
        drafts_id: &str,
        sent_id: Option<&str>,
    ) -> Result<(), MailError> {
        match self {
            Self::Jmap(c) => c.submit(from, own, raw, recipients, drafts_id, sent_id).await,
            Self::Graph(c) => c.submit(raw, bcc).await,
            Self::Ews(c) => c.submit(raw, bcc).await,
        }
    }

    /// `submit`, but the server keeps the letter until `at_unix`. `None` when it cannot.
    #[allow(clippy::too_many_arguments)]
    pub async fn submit_later(
        &self,
        from: &str,
        own: &str,
        raw: &[u8],
        recipients: &[String],
        bcc: &[String],
        drafts_id: &str,
        sent_id: Option<&str>,
        at_unix: i64,
    ) -> Result<Option<String>, MailError> {
        match self {
            Self::Jmap(c) => c.submit_later(from, own, raw, recipients, drafts_id, sent_id, at_unix).await,
            Self::Graph(c) => c.submit_later(raw, bcc, at_unix).await.map(Some),
            Self::Ews(c) => c.submit_later(raw, bcc, at_unix).await.map(Some),
        }
    }

    /// `false` when the letter has gone out already.
    pub async fn cancel_later(&self, ticket: &str, drafts_id: Option<&str>) -> Result<bool, MailError> {
        match self {
            Self::Jmap(c) => c.cancel_later(ticket).await,
            Self::Graph(c) => c.cancel_later(ticket).await,
            Self::Ews(c) => c.cancel_later(ticket, drafts_id).await,
        }
    }

    pub async fn wait_for_change(
        &self,
        known: Option<&str>,
        window: Duration,
        stop: &Notify,
    ) -> Result<bool, MailError> {
        match self {
            Self::Jmap(c) => c.wait_for_change(known, window, stop).await,
            // No push from these servers: a watch that ends on its own, so the
            // caller's loop comes round and re-reads. A minute is polite.
            _ => Ok(tokio::select! {
                _ = tokio::time::sleep(window.min(Duration::from_secs(60))) => true,
                _ = stop.notified() => false,
            }),
        }
    }
}

/// The `Message-ID` of a finished message, angle brackets included.
pub fn message_id_of(raw: &[u8]) -> String {
    let head = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap_or(raw.len());
    String::from_utf8_lossy(&raw[..head])
        .replace("\r\n ", " ")
        .replace("\r\n\t", " ")
        .lines()
        .find_map(|l| l.split_once(':').filter(|(k, _)| k.eq_ignore_ascii_case("message-id")).map(|(_, v)| v.trim().to_string()))
        .unwrap_or_default()
}

/// `raw` with a `Bcc:` header on top. Exchange takes recipients from the
/// headers of a MIME message, and strips the Bcc one on delivery.
pub fn with_bcc(raw: &[u8], bcc: &[String]) -> Vec<u8> {
    if bcc.is_empty() {
        return raw.to_vec();
    }
    let mut out = format!("Bcc: {}\r\n", bcc.join(", ")).into_bytes();
    out.extend_from_slice(raw);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bcc_goes_on_top_and_only_when_there_is_some() {
        assert_eq!(with_bcc(b"To: a\r\n\r\nhi", &[]), b"To: a\r\n\r\nhi");
        let out = with_bcc(b"To: a\r\n\r\nhi", &["b@x.org".into(), "c@x.org".into()]);
        assert!(out.starts_with(b"Bcc: b@x.org, c@x.org\r\nTo: a"));
    }
}
