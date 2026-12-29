//! Microsoft 365 / Outlook.com through Microsoft Graph — the way Microsoft
//! wants mail read now that Exchange Online is closing EWS.
//!
//! Plain HTTPS and JSON, like JMAP, so it plugs into the same engine paths:
//! folders and messages are addressed by Graph's opaque ids, and the engine's
//! store keeps the id↔`u32` uid table. There is no change feed here (Graph's
//! delta queries are per folder and paged; the window read is simpler and
//! never wrong), so every sync re-reads the newest window.

use std::collections::HashMap;
use std::time::Duration;

use serde_json::{json, Value};

use crate::error::MailError;
use crate::server_search::Wanted;
use crate::jmap::{escape, parse_rfc3339, status_error, RemoteEmail, RemoteMailbox};
use crate::model::{AccountConfig, AttachmentInfo, MailboxInfo, MailboxRole, MessageHeader};

const BASE: &str = "https://graph.microsoft.com/v1.0";

/// What a list row needs; `internetMessageHeaders` is only there to read
/// `In-Reply-To` / `References`, which Graph has no field for.
const SELECT: &str = "id,subject,from,toRecipients,ccRecipients,replyTo,internetMessageId,\
receivedDateTime,isRead,flag,hasAttachments,bodyPreview,internetMessageHeaders";

pub struct Client {
    pub(crate) http: reqwest::Client,
    pub(crate) auth: String,
    pub(crate) base: String,
}

fn http_error(e: reqwest::Error) -> MailError {
    MailError::network(e)
}

impl Client {
    pub async fn connect(config: &AccountConfig, secret: &str) -> Result<Self, MailError> {
        // An address in the settings points at another Graph cloud (a
        // government or sovereign one) — or at a stand-in server in tests.
        let base = config.jmap_url.trim();
        Self::with_base(secret, if base.is_empty() { BASE } else { base }).await
    }

    /// Same, against another origin: tests point it at a local mock.
    pub async fn with_base(secret: &str, base: &str) -> Result<Self, MailError> {
        let client = Self::for_calendar(secret, base)?;
        // The credential check: a dead token is a 401 here.
        client.get_json(&format!("{}/me/mailFolders/inbox?$select=id", client.base)).await?;
        Ok(client)
    }

    /// A client with a token that is not for mail: nothing is asked of the server yet.
    /// `base` empty: Microsoft's own address.
    pub fn for_calendar(secret: &str, base: &str) -> Result<Self, MailError> {
        let base = if base.trim().is_empty() { BASE } else { base.trim() };
        let token = crate::auth::oauth_token(secret).ok_or_else(|| MailError::Auth {
            message: "Microsoft 365 needs a Microsoft sign-in; sign in again".into(),
        })?;
        let http = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(15))
            .user_agent("gryonixMail")
            .build()
            .map_err(http_error)?;
        Ok(Self { http, auth: format!("Bearer {token}"), base: base.trim_end_matches('/').to_string() })
    }

    async fn send(&self, req: reqwest::RequestBuilder) -> Result<reqwest::Response, MailError> {
        let resp = req
            .header("Authorization", &self.auth)
            .timeout(Duration::from_secs(60))
            .send()
            .await
            .map_err(http_error)?;
        let status = resp.status();
        if status.is_success() {
            return Ok(resp);
        }
        if status.as_u16() == 429 {
            return Err(MailError::Network { message: "graph: too many requests, try again shortly".into() });
        }
        // Graph says why in `error.message`; surface it, it is the useful part.
        let text = resp.text().await.unwrap_or_default();
        let detail = serde_json::from_str::<Value>(&text)
            .ok()
            .and_then(|v| v.pointer("/error/message").and_then(Value::as_str).map(str::to_string))
            .unwrap_or_default();
        let mut err = status_error(status, "graph");
        if !detail.is_empty() {
            if let MailError::Auth { message } | MailError::Network { message } | MailError::Protocol { message } =
                &mut err
            {
                message.push_str(&format!(" — {detail}"));
            }
        }
        Err(err)
    }

    async fn get_json(&self, url: &str) -> Result<Value, MailError> {
        let resp = self.send(self.http.get(url)).await?;
        resp.json().await.map_err(MailError::protocol)
    }

    fn url(&self, path: &str) -> String {
        format!("{}{}", self.base, path)
    }

    // MARK: - Folders

    /// The account's own display name, for signing letters. Best effort.
    pub async fn own_name(&self) -> Option<String> {
        let v = self.get_json(&self.url("/me?$select=displayName")).await.ok()?;
        v["displayName"].as_str().map(|n| n.trim().to_string()).filter(|n| !n.is_empty())
    }

    pub async fn mailboxes(&self) -> Result<Vec<RemoteMailbox>, MailError> {
        // Which folder is which comes from Graph's well-known aliases, in
        // every language the account might be in.
        let mut roles: Vec<(String, MailboxRole)> = Vec::new();
        for (alias, role) in [
            ("inbox", MailboxRole::Inbox),
            ("drafts", MailboxRole::Drafts),
            ("sentitems", MailboxRole::Sent),
            ("deleteditems", MailboxRole::Trash),
            ("junkemail", MailboxRole::Junk),
            ("archive", MailboxRole::Archive),
        ] {
            let url = self.url(&format!("/me/mailFolders/{alias}?$select=id"));
            if let Ok(v) = self.get_json(&url).await {
                if let Some(id) = v.get("id").and_then(Value::as_str) {
                    roles.push((id.to_string(), role));
                }
            }
        }

        const FIELDS: &str = "$top=100&$select=id,displayName,totalItemCount,unreadItemCount,childFolderCount";
        let mut out: Vec<RemoteMailbox> = Vec::new();
        let mut queue: Vec<(Option<String>, String)> = vec![(None, String::new())];
        let mut requests = 0;
        while let Some((parent, prefix)) = queue.pop() {
            requests += 1;
            if requests > 300 {
                break;
            }
            let path = match &parent {
                None => format!("/me/mailFolders?{FIELDS}"),
                Some(id) => format!("/me/mailFolders/{}/childFolders?{FIELDS}", escape(id)),
            };
            let mut next = Some(self.url(&path));
            while let Some(url) = next.take() {
                let page = self.get_json(&url).await?;
                for f in page.get("value").and_then(Value::as_array).cloned().unwrap_or_default() {
                    let (Some(id), Some(name)) =
                        (f.get("id").and_then(Value::as_str), f.get("displayName").and_then(Value::as_str))
                    else {
                        continue;
                    };
                    let full = if prefix.is_empty() { name.to_string() } else { format!("{prefix}/{name}") };
                    let role = roles.iter().find(|(r, _)| r == id).map(|(_, r)| *r).unwrap_or(MailboxRole::Other);
                    out.push(RemoteMailbox {
                        id: id.to_string(),
                        info: MailboxInfo {
                            name: full.clone(),
                            display_name: name.to_string(),
                            role,
                            total: f.get("totalItemCount").and_then(Value::as_u64).unwrap_or(0) as u32,
                            unread: f.get("unreadItemCount").and_then(Value::as_u64).unwrap_or(0) as u32,
                        },
                    });
                    if f.get("childFolderCount").and_then(Value::as_u64).unwrap_or(0) > 0 {
                        queue.push((Some(id.to_string()), full));
                    }
                }
                next = page.get("@odata.nextLink").and_then(Value::as_str).map(str::to_string);
            }
        }
        Ok(out)
    }

    // MARK: - Messages

    /// A page of one folder, newest first. Graph pages in chunks of its own
    /// choosing, so follow `nextLink` until `limit` rows are in.
    pub async fn headers(
        &self,
        account_id: &str,
        mailbox_name: &str,
        folder_id: &str,
        position: u32,
        limit: u32,
    ) -> Result<(Vec<RemoteEmail>, String), MailError> {
        let top = limit.clamp(1, 100);
        let mut next = Some(self.url(&format!(
            "/me/mailFolders/{}/messages?$top={top}&$skip={position}&$orderby=receivedDateTime%20desc&$select={SELECT}",
            escape(folder_id)
        )));
        let mut rows = Vec::new();
        while let Some(url) = next.take() {
            let page = self.get_json(&url).await?;
            for m in page.get("value").and_then(Value::as_array).cloned().unwrap_or_default() {
                if let Some(row) = to_header(account_id, mailbox_name, folder_id, &m) {
                    rows.push(row);
                }
            }
            if (rows.len() as u32) < limit {
                next = page.get("@odata.nextLink").and_then(Value::as_str).map(str::to_string);
            }
        }
        rows.truncate(limit as usize);
        Ok((rows, String::new()))
    }

    /// Letters that have what is wanted. `$search` looks through all folders at once and cannot be combined
    /// with an order or with a folder: the caller sorts, and keeps those of the folders it asked about.
    pub async fn find(&self, account_id: &str, folders: &[(String, String)], wanted: &Wanted, limit: u32) -> Result<Vec<RemoteEmail>, MailError> {
        let ask = match wanted {
            Wanted::Words(words) => format!("$search={}", escape(&format!("\"{}\"", words.join(" ")))),
            Wanted::Letter(id) => format!("$filter=internetMessageId%20eq%20{}", escape(&format!("'<{}>'", id.replace('\'', "''")))),
        };
        let place = match folders {
            [(_, only)] => format!("/me/mailFolders/{}/messages", escape(only)),
            _ => "/me/messages".to_string(),
        };
        let page = self.get_json(&self.url(&format!("{place}?{ask}&$top={}&$select={SELECT},parentFolderId", limit.clamp(1, 100)))).await?;
        Ok(page
            .get("value")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|m| to_header(account_id, "", m.get("parentFolderId")?.as_str()?, m))
            .collect())
    }

    /// Names, kinds and sizes of what these letters carry, by letter: a question each, as Graph sends the files
    /// themselves along when several letters are asked for.
    pub async fn files_of(&self, ids: &[String]) -> Result<HashMap<String, Vec<AttachmentInfo>>, MailError> {
        let mut out = HashMap::new();
        for id in ids {
            let page = match self.get_json(&self.url(&format!("/me/messages/{}/attachments?$select=name,contentType,size,isInline", escape(id)))).await {
                Ok(page) => page,
                // The letter is gone; the others are still there.
                Err(MailError::NotFound { .. } | MailError::Protocol { .. }) => continue,
                Err(e) => return Err(e),
            };
            let text = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_string();
            let files = page.get("value").and_then(Value::as_array).into_iter().flatten().map(|a| {
                let inline = if a.get("isInline").and_then(Value::as_bool).unwrap_or(false) { "inline" } else { "" };
                AttachmentInfo::named(&text(a, "name"), &text(a, "contentType"), a.get("size").and_then(Value::as_u64).unwrap_or(0), inline)
            });
            out.insert(id.clone(), AttachmentInfo::counted(files));
        }
        Ok(out)
    }

    pub async fn raw(&self, id: &str) -> Result<Vec<u8>, MailError> {
        let resp = self
            .send(self.http.get(self.url(&format!("/me/messages/{}/$value", escape(id)))))
            .await?;
        Ok(resp.bytes().await.map_err(http_error)?.to_vec())
    }

    async fn patch(&self, id: &str, body: Value) -> Result<(), MailError> {
        self.send(self.http.patch(self.url(&format!("/me/messages/{}", escape(id)))).json(&body)).await?;
        Ok(())
    }

    pub async fn set_keyword(&self, id: &str, keyword: &str, on: bool) -> Result<(), MailError> {
        match keyword {
            "$seen" => self.patch(id, json!({ "isRead": on })).await,
            _ => {
                let status = if on { "flagged" } else { "notFlagged" };
                self.patch(id, json!({ "flag": { "flagStatus": status } })).await
            }
        }
    }

    pub async fn move_email(&self, id: &str, _from: &str, to: &str) -> Result<(), MailError> {
        self.send(
            self.http
                .post(self.url(&format!("/me/messages/{}/move", escape(id))))
                .json(&json!({ "destinationId": to })),
        )
        .await?;
        Ok(())
    }

    /// A new top-level folder.
    pub async fn create_mailbox(&self, name: &str) -> Result<(), MailError> {
        self.send(self.http.post(self.url("/me/mailFolders")).json(&json!({ "displayName": name }))).await?;
        Ok(())
    }

    pub async fn destroy(&self, id: &str) -> Result<(), MailError> {
        self.send(self.http.delete(self.url(&format!("/me/messages/{}", escape(id))))).await?;
        Ok(())
    }

    // MARK: - Writing

    /// Send a finished RFC 822 message. Graph reads the recipients from the
    /// headers, so Bcc ones are added as a header (Exchange strips it on
    /// delivery) and the sent copy lands in Sent Items on its own.
    pub async fn submit(&self, raw: &[u8], bcc: &[String]) -> Result<(), MailError> {
        let mime = crate::remote::with_bcc(raw, bcc);
        self.send(
            self.http
                .post(self.url("/me/sendMail"))
                .header("Content-Type", "text/plain")
                .body(base64_of(&mime)),
        )
        .await
        // "Not from this address" is no question of the sign-in, though it comes as a 403.
        .map_err(|e| match e {
            MailError::Auth { message } if message.contains("ErrorSendAsDenied") || message.contains("on behalf of the specified sending account") => {
                MailError::Protocol { message }
            }
            other => other,
        })?;
        Ok(())
    }

    /// Send a finished message at `at_unix`: Exchange keeps it in Drafts until then, with this device off too.
    /// The time is the `PidTagDeferredSendTime` property, as Outlook sets it. The ticket is its `Message-ID`.
    pub async fn submit_later(&self, raw: &[u8], bcc: &[String], at_unix: i64) -> Result<String, MailError> {
        let mime = crate::remote::with_bcc(raw, bcc);
        let made: Value = self
            .send(self.http.post(self.url("/me/messages")).header("Content-Type", "text/plain").body(base64_of(&mime)))
            .await?
            .json()
            .await
            .map_err(MailError::protocol)?;
        let id = made.get("id").and_then(Value::as_str).ok_or_else(|| MailError::Protocol { message: "no id for the new message".into() })?;
        let at = self.url(&format!("/me/messages/{}", escape(id)));
        let held = async {
            self.send(self.http.patch(&at).json(&json!({
                "singleValueExtendedProperties": [{ "id": "SystemTime 0x3FEF", "value": crate::ews::iso_utc(at_unix) }]
            })))
            .await?;
            self.send(self.http.post(format!("{at}/send")).header("Content-Length", "0")).await
        }
        .await;
        if let Err(e) = held {
            // Not sent: no draft is left behind, the app still has the letter.
            let _ = self.destroy(id).await;
            return Err(e);
        }
        Ok(crate::remote::message_id_of(raw))
    }

    /// Delete a letter Exchange still holds. `false` when it is in Drafts no more: it went out.
    pub async fn cancel_later(&self, message_id: &str) -> Result<bool, MailError> {
        let filter = format!("internetMessageId eq '{}'", message_id.replace('\'', "''"));
        let page = self.get_json(&self.url(&format!("/me/mailFolders/drafts/messages?$select=id&$filter={}", escape(&filter)))).await?;
        let Some(id) = page.pointer("/value/0/id").and_then(Value::as_str) else { return Ok(false) };
        self.destroy(id).await?;
        Ok(true)
    }

    /// File a message in a folder without sending it (drafts).
    pub async fn import(&self, raw: &[u8], folder_id: &str) -> Result<(), MailError> {
        self.send(
            self.http
                .post(self.url(&format!("/me/mailFolders/{}/messages", escape(folder_id))))
                .header("Content-Type", "text/plain")
                .body(base64_of(raw)),
        )
        .await?;
        Ok(())
    }
}

fn base64_of(raw: &[u8]) -> String {
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD.encode(raw)
}

fn mailbox(v: Option<&Value>) -> (String, String) {
    let e = v.and_then(|v| v.get("emailAddress"));
    (
        e.and_then(|e| e.get("name")).and_then(Value::as_str).unwrap_or("").to_string(),
        e.and_then(|e| e.get("address")).and_then(Value::as_str).unwrap_or("").to_string(),
    )
}

fn joined(v: Option<&Value>) -> String {
    v.and_then(Value::as_array)
        .map(|l| l.iter().map(|a| mailbox(Some(a)).1).filter(|e| !e.is_empty()).collect::<Vec<_>>().join(", "))
        .unwrap_or_default()
}

fn header_value(m: &Value, name: &str) -> String {
    m.get("internetMessageHeaders")
        .and_then(Value::as_array)
        .and_then(|l| {
            l.iter().find(|h| {
                h.get("name").and_then(Value::as_str).map(|n| n.eq_ignore_ascii_case(name)).unwrap_or(false)
            })
        })
        .and_then(|h| h.get("value").and_then(Value::as_str))
        .unwrap_or("")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn to_header(account_id: &str, mailbox_name: &str, folder_id: &str, m: &Value) -> Option<RemoteEmail> {
    let id = m.get("id")?.as_str()?.to_string();
    let from = mailbox(m.get("from"));
    let text = |k: &str| m.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    Some(RemoteEmail {
        id,
        mailbox_ids: vec![folder_id.to_string()],
        header: MessageHeader {
            account_id: account_id.to_string(),
            mailbox: mailbox_name.to_string(),
            uid: 0,
            subject: text("subject"),
            from_name: from.0,
            from_addr: from.1,
            to_addrs: joined(m.get("toRecipients")),
            cc_addrs: joined(m.get("ccRecipients")),
            reply_to: joined(m.get("replyTo")),
            message_id: text("internetMessageId"),
            in_reply_to: header_value(m, "In-Reply-To"),
            references: header_value(m, "References"),
            date_unix: parse_rfc3339(&text("receivedDateTime")),
            seen: m.get("isRead").and_then(Value::as_bool).unwrap_or(false),
            flagged: m.pointer("/flag/flagStatus").and_then(Value::as_str) == Some("flagged"),
            has_attachments: m.get("hasAttachments").and_then(Value::as_bool).unwrap_or(false),
            preview: text("bodyPreview"),
            size: 0,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_graph_message_becomes_a_header_row() {
        let m = json!({
            "id": "AAMk=", "subject": "Hi",
            "from": {"emailAddress": {"name": "Ann", "address": "ann@x.org"}},
            "toRecipients": [{"emailAddress": {"name": "", "address": "me@x.org"}}],
            "ccRecipients": [],
            "internetMessageId": "<a@x>", "receivedDateTime": "2026-12-12T10:00:00Z",
            "isRead": false, "flag": {"flagStatus": "flagged"}, "hasAttachments": true,
            "bodyPreview": "hello",
            "internetMessageHeaders": [{"name": "In-Reply-To", "value": "<p@x>"}, {"name": "References", "value": "<p@x>\r\n <q@x>"}]
        });
        let r = to_header("acc", "Inbox", "F1", &m).unwrap();
        assert_eq!(r.header.from_addr, "ann@x.org");
        assert_eq!(r.header.to_addrs, "me@x.org");
        assert_eq!(r.header.date_unix, 1_797_069_600);
        assert!(!r.header.seen && r.header.flagged && r.header.has_attachments);
        assert_eq!(r.header.in_reply_to, "<p@x>");
        assert_eq!(r.header.references, "<p@x> <q@x>");
    }

    #[test]
    fn a_password_is_refused_with_a_sign_in_hint() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let err = rt.block_on(Client::with_base("hunter2", "http://127.0.0.1:1")).err().unwrap();
        assert!(matches!(err, MailError::Auth { .. }));
    }
}
