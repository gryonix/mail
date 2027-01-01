//! JMAP (RFC 8620 core, RFC 8621 mail) — the second wire protocol.
//!
//! JMAP is HTTP and JSON, so there is no session to keep alive and nothing to
//! pool: a [`Client`] is a resolved session document plus an HTTP client, and
//! any number of calls can share it. The rest of the engine speaks `u32` uids
//! and folder names; the translation to JMAP's opaque ids is done by the
//! caller (`lib.rs`) through the store, so this file knows only JMAP.

use std::collections::HashMap;
use std::time::Duration;

use base64::Engine as _;
use futures::StreamExt;
use serde_json::{json, Value};
use tokio::sync::Notify;

use crate::error::MailError;
use crate::server_search::Wanted;
use crate::model::{AccountConfig, AttachmentInfo, MailboxInfo, MailboxRole, MessageHeader};

const CORE: &str = "urn:ietf:params:jmap:core";
const MAIL: &str = "urn:ietf:params:jmap:mail";
const SUBMISSION: &str = "urn:ietf:params:jmap:submission";

/// Properties a list row needs — no body, same rule as the IMAP header fetch.
const HEADER_PROPERTIES: [&str; 16] = [
    "id",
    "mailboxIds",
    "keywords",
    "receivedAt",
    "size",
    "subject",
    "from",
    "to",
    "cc",
    "replyTo",
    "messageId",
    "inReplyTo",
    "references",
    "hasAttachment",
    "preview",
    "threadId",
];

/// A resolved session: where to send calls, and as whom.
pub struct Client {
    http: reqwest::Client,
    auth: String,
    /// JMAP's own account id, which is unrelated to ours.
    pub account_id: String,
    api_url: String,
    download_url: String,
    upload_url: String,
    event_source_url: Option<String>,
    /// How long the server holds a letter to be sent later, in seconds; 0 when it cannot.
    max_delay: i64,
}

/// One folder as the server has it.
pub struct RemoteMailbox {
    pub id: String,
    pub info: MailboxInfo,
}

/// One message row plus the JMAP id it came from.
pub struct RemoteEmail {
    pub id: String,
    pub header: MessageHeader,
    /// The JMAP ids of every folder the message is in.
    pub mailbox_ids: Vec<String>,
}

/// What changed since a state, per `Email/changes`.
pub struct Changes {
    pub new_state: String,
    pub created: Vec<String>,
    pub updated: Vec<String>,
    pub destroyed: Vec<String>,
    pub has_more: bool,
}

fn http_error(e: reqwest::Error) -> MailError {
    MailError::network(e)
}

pub(crate) fn status_error(status: reqwest::StatusCode, what: &str) -> MailError {
    if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
        MailError::Auth { message: format!("{what}: {status}") }
    } else if status.is_server_error() {
        MailError::Network { message: format!("{what}: {status}") }
    } else {
        MailError::Protocol { message: format!("{what}: {status}") }
    }
}

/// Where the session document lives. A bare origin goes through the
/// well-known path RFC 8620 §2.2 reserves for it; anything with a path is
/// taken as the session URL itself.
pub fn session_url(input: &str) -> Result<String, MailError> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Err(MailError::Protocol { message: "no JMAP server address given".into() });
    }
    let with_scheme = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };
    let after_scheme = with_scheme.find("://").map(|i| i + 3).unwrap_or(0);
    let path_start = with_scheme[after_scheme..].find('/').map(|i| i + after_scheme);
    match path_start {
        Some(i) if !with_scheme[i..].trim_matches('/').is_empty() => Ok(with_scheme),
        Some(i) => Ok(format!("{}/.well-known/jmap", &with_scheme[..i])),
        None => Ok(format!("{with_scheme}/.well-known/jmap")),
    }
}

fn origin_of(url: &str) -> String {
    let after = url.find("://").map(|i| i + 3).unwrap_or(0);
    match url[after..].find('/') {
        Some(i) => url[..after + i].to_string(),
        None => url.to_string(),
    }
}

fn absolute(origin: &str, url: &str) -> String {
    if url.starts_with('/') { format!("{origin}{url}") } else { url.to_string() }
}

/// `{name}` placeholders from RFC 6570-style templates, filled and escaped.
fn fill(template: &str, pairs: &[(&str, &str)]) -> String {
    let mut out = template.to_string();
    for (k, v) in pairs {
        out = out.replace(&format!("{{{k}}}"), &escape(v));
    }
    out
}

pub(crate) fn escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

impl Client {
    /// Fetch the session document. This is also the credential check: a wrong
    /// password is a 401 here, before anything else is asked.
    pub async fn connect(config: &AccountConfig, password: &str) -> Result<Self, MailError> {
        let url = session_url(&config.jmap_url)?;
        crate::netpolicy::check(&url)?;
        let auth = if config.login.is_empty() {
            // No login at all means the secret is an API token.
            format!("Bearer {password}")
        } else {
            let pair = format!("{}:{}", config.login, password);
            format!("Basic {}", base64::engine::general_purpose::STANDARD.encode(pair))
        };
        let mut builder = crate::netpolicy::guard(reqwest::Client::builder())
            .connect_timeout(Duration::from_secs(15))
            .user_agent("gryonixMail");
        // A server whose certificate the person chose to trust.
        if !config.trusted_cert.is_empty() {
            builder = builder.use_preconfigured_tls(crate::tls::client_config(&config.trusted_cert));
        }
        let http = builder.build().map_err(http_error)?;

        let resp = http
            .get(&url)
            .header("Authorization", &auth)
            .timeout(Duration::from_secs(30))
            .send()
            .await
            .map_err(http_error)?;
        if !resp.status().is_success() {
            return Err(status_error(resp.status(), "session"));
        }
        // Redirects may have moved us; relative URLs are relative to where the
        // document finally came from.
        let origin = origin_of(resp.url().as_str());
        let doc: Value = resp.json().await.map_err(MailError::protocol)?;

        let text = |key: &str| -> Result<String, MailError> {
            let url = doc.get(key)
                .and_then(Value::as_str)
                .map(|u| absolute(&origin, u))
                .ok_or_else(|| MailError::Protocol { message: format!("the JMAP session has no {key}") })?;
            // The sign-in goes along to every one of them. A template's braces are no part of an address.
            crate::netpolicy::check(url.split('{').next().unwrap_or(&url))?;
            Ok(url)
        };
        let account_id = doc
            .pointer(&format!("/primaryAccounts/{}", MAIL.replace('/', "~1")))
            .and_then(Value::as_str)
            .ok_or_else(|| MailError::Protocol {
                message: "the server offers no JMAP mail for this user".into(),
            })?
            .to_string();

        Ok(Self {
            http,
            auth,
            api_url: text("apiUrl")?,
            download_url: text("downloadUrl")?,
            upload_url: text("uploadUrl")?,
            event_source_url: doc
                .get("eventSourceUrl")
                .and_then(Value::as_str)
                .map(|u| absolute(&origin, u))
                .filter(|u| crate::netpolicy::check(u.split('{').next().unwrap_or(u)).is_ok()),
            max_delay: max_delay(&doc, &account_id),
            account_id,
        })
    }

    /// One HTTP round trip carrying several method calls. Returns the
    /// `methodResponses` array; an error response for any call is the caller's
    /// to find with [`take`].
    async fn call(&self, calls: Vec<Value>) -> Result<Vec<Value>, MailError> {
        let body = json!({ "using": [CORE, MAIL, SUBMISSION], "methodCalls": calls });
        let resp = self
            .http
            .post(&self.api_url)
            .header("Authorization", &self.auth)
            .timeout(Duration::from_secs(60))
            .json(&body)
            .send()
            .await
            .map_err(http_error)?;
        if !resp.status().is_success() {
            return Err(status_error(resp.status(), "api"));
        }
        let doc: Value = resp.json().await.map_err(MailError::protocol)?;
        doc.get("methodResponses")
            .and_then(Value::as_array)
            .cloned()
            .ok_or_else(|| MailError::Protocol { message: "the JMAP reply has no methodResponses".into() })
    }

    fn method(&self, name: &str, mut args: Value, id: &str) -> Value {
        args["accountId"] = json!(self.account_id);
        json!([name, args, id])
    }

    // MARK: - Folders

    pub async fn mailboxes(&self) -> Result<Vec<RemoteMailbox>, MailError> {
        let out = self
            .call(vec![self.method(
                "Mailbox/get",
                json!({ "ids": null, "properties": ["id", "name", "parentId", "role", "totalEmails", "unreadEmails"] }),
                "m",
            )])
            .await?;
        let list = take(&out, "m")?
            .get("list")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();

        // A folder's name for the engine is its whole path, because two
        // folders called "2024" under different parents are different folders.
        let by_id: std::collections::HashMap<&str, &Value> = list
            .iter()
            .filter_map(|m| m.get("id").and_then(Value::as_str).map(|id| (id, m)))
            .collect();
        let path_of = |m: &Value| -> String {
            let mut parts = vec![m.get("name").and_then(Value::as_str).unwrap_or("").to_string()];
            let mut cursor = m.get("parentId").and_then(Value::as_str);
            let mut hops = 0;
            while let Some(parent) = cursor {
                let Some(p) = by_id.get(parent) else { break };
                parts.push(p.get("name").and_then(Value::as_str).unwrap_or("").to_string());
                cursor = p.get("parentId").and_then(Value::as_str);
                hops += 1;
                if hops > 32 {
                    break;
                }
            }
            parts.reverse();
            parts.join("/")
        };

        Ok(list
            .iter()
            .filter_map(|m| {
                let id = m.get("id")?.as_str()?.to_string();
                let display = m.get("name")?.as_str()?.to_string();
                let role = match m.get("role").and_then(Value::as_str) {
                    Some("inbox") => MailboxRole::Inbox,
                    Some("sent") => MailboxRole::Sent,
                    Some("drafts") => MailboxRole::Drafts,
                    Some("trash") => MailboxRole::Trash,
                    Some("junk") => MailboxRole::Junk,
                    Some("archive") => MailboxRole::Archive,
                    _ => MailboxRole::Other,
                };
                Some(RemoteMailbox {
                    id,
                    info: MailboxInfo {
                        name: path_of(m),
                        display_name: display,
                        role,
                        total: m.get("totalEmails").and_then(Value::as_u64).unwrap_or(0) as u32,
                        unread: m.get("unreadEmails").and_then(Value::as_u64).unwrap_or(0) as u32,
                    },
                })
            })
            .collect())
    }

    // MARK: - Messages

    /// A page of one folder, newest first, starting `position` messages down.
    /// Also returns the Email state string, which is what a later push event
    /// is compared with.
    pub async fn headers(
        &self,
        account_id: &str,
        mailbox_name: &str,
        mailbox_jmap_id: &str,
        position: u32,
        limit: u32,
    ) -> Result<(Vec<RemoteEmail>, String), MailError> {
        let out = self
            .call(vec![
                self.method(
                    "Email/query",
                    json!({
                        "filter": { "inMailbox": mailbox_jmap_id },
                        "sort": [{ "property": "receivedAt", "isAscending": false }],
                        "position": position,
                        "limit": limit,
                    }),
                    "q",
                ),
                self.method(
                    "Email/get",
                    json!({
                        "#ids": { "resultOf": "q", "name": "Email/query", "path": "/ids" },
                        "properties": HEADER_PROPERTIES,
                    }),
                    "g",
                ),
            ])
            .await?;
        take(&out, "q")?;
        let got = take(&out, "g")?;
        let state = got.get("state").and_then(Value::as_str).unwrap_or("").to_string();
        let list = got.get("list").and_then(Value::as_array).cloned().unwrap_or_default();
        let rows = list
            .iter()
            .filter_map(|e| to_header(account_id, mailbox_name, e))
            .collect();
        Ok((rows, state))
    }

    /// Letters that have what is wanted, newest first. Asked over the whole mailbox; one folder alone is a filter.
    pub async fn find(&self, account_id: &str, folders: &[(String, String)], wanted: &Wanted, limit: u32) -> Result<Vec<RemoteEmail>, MailError> {
        let mut filter = match wanted {
            Wanted::Words(words) => json!({ "text": words.join(" ") }),
            Wanted::Letter(id) => json!({ "header": ["Message-ID", id] }),
        };
        if let [(_, only)] = folders {
            filter["inMailbox"] = json!(only);
        }
        let out = self
            .call(vec![
                self.method(
                    "Email/query",
                    json!({
                        "filter": filter,
                        "sort": [{ "property": "receivedAt", "isAscending": false }],
                        "limit": limit,
                    }),
                    "q",
                ),
                self.method(
                    "Email/get",
                    json!({
                        "#ids": { "resultOf": "q", "name": "Email/query", "path": "/ids" },
                        "properties": HEADER_PROPERTIES,
                    }),
                    "g",
                ),
            ])
            .await?;
        take(&out, "q")?;
        let list = take(&out, "g")?.get("list").and_then(Value::as_array).cloned().unwrap_or_default();
        Ok(list.iter().filter_map(|e| to_header(account_id, "", e)).collect())
    }

    /// Ask what changed since `since`. `None` means the server can no longer
    /// say (`cannotCalculateChanges`) and the caller must read the window again.
    pub async fn changes(&self, since: &str) -> Result<Option<Changes>, MailError> {
        let out = self
            .call(vec![self.method(
                "Email/changes",
                json!({ "sinceState": since, "maxChanges": 500 }),
                "c",
            )])
            .await?;
        let found = out
            .iter()
            .find(|r| r.get(2).and_then(Value::as_str) == Some("c"))
            .ok_or_else(|| MailError::Protocol { message: "no reply to Email/changes".into() })?;
        if found.get(0).and_then(Value::as_str) == Some("error") {
            let kind = found[1].get("type").and_then(Value::as_str).unwrap_or("");
            if kind == "cannotCalculateChanges" {
                return Ok(None);
            }
            return Err(MailError::Protocol { message: format!("Email/changes: {kind}") });
        }
        let r = &found[1];
        Ok(Some(Changes {
            new_state: r.get("newState").and_then(Value::as_str).unwrap_or("").to_string(),
            created: id_list(r.get("created")),
            updated: id_list(r.get("updated")),
            destroyed: id_list(r.get("destroyed")),
            has_more: r.get("hasMoreChanges").and_then(Value::as_bool).unwrap_or(false),
        }))
    }

    /// Header rows for specific emails, in chunks the server will accept.
    pub async fn emails_by_ids(
        &self,
        account_id: &str,
        mailbox_name: &str,
        ids: &[String],
    ) -> Result<Vec<RemoteEmail>, MailError> {
        let mut rows = Vec::new();
        for chunk in ids.chunks(100) {
            let out = self
                .call(vec![self.method(
                    "Email/get",
                    json!({ "ids": chunk, "properties": HEADER_PROPERTIES }),
                    "g",
                )])
                .await?;
            let list = take(&out, "g")?.get("list").and_then(Value::as_array).cloned().unwrap_or_default();
            rows.extend(list.iter().filter_map(|e| to_header(account_id, mailbox_name, e)));
        }
        Ok(rows)
    }

    /// Names, kinds and sizes of what these letters carry, by letter.
    pub async fn files_of(&self, ids: &[String]) -> Result<HashMap<String, Vec<AttachmentInfo>>, MailError> {
        let ask = json!({ "ids": ids, "properties": ["id", "attachments"], "bodyProperties": ["name", "type", "size", "cid"] });
        let out = self.call(vec![self.method("Email/get", ask, "g")]).await?;
        let list = take(&out, "g")?.get("list").and_then(Value::as_array).cloned().unwrap_or_default();
        let text = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_string();
        Ok(list
            .iter()
            .map(|e| {
                let files = e.get("attachments").and_then(Value::as_array).into_iter().flatten();
                let files = files.map(|a| AttachmentInfo::named(&text(a, "name"), &text(a, "type"), a.get("size").and_then(Value::as_u64).unwrap_or(0), &text(a, "cid")));
                (text(e, "id"), AttachmentInfo::counted(files))
            })
            .collect())
    }

    /// The whole message as RFC 5322 bytes, so the existing MIME reader and the
    /// offline attachment path work unchanged.
    pub async fn raw(&self, email_id: &str) -> Result<Vec<u8>, MailError> {
        let out = self
            .call(vec![self.method(
                "Email/get",
                json!({ "ids": [email_id], "properties": ["blobId"] }),
                "g",
            )])
            .await?;
        let blob = take(&out, "g")?
            .pointer("/list/0/blobId")
            .and_then(Value::as_str)
            .ok_or_else(|| MailError::NotFound { what: format!("message {email_id}") })?
            .to_string();

        let url = fill(
            &self.download_url,
            &[
                ("accountId", &self.account_id),
                ("blobId", &blob),
                ("type", "message/rfc822"),
                ("name", "message.eml"),
            ],
        );
        let resp = self
            .http
            .get(url)
            .header("Authorization", &self.auth)
            .timeout(Duration::from_secs(120))
            .send()
            .await
            .map_err(http_error)?;
        if !resp.status().is_success() {
            return Err(status_error(resp.status(), "download"));
        }
        Ok(resp.bytes().await.map_err(http_error)?.to_vec())
    }

    // MARK: - Changes

    /// Set or clear one keyword (`$seen`, `$flagged`).
    pub async fn set_keyword(&self, email_id: &str, keyword: &str, on: bool) -> Result<(), MailError> {
        let patch = json!({ format!("keywords/{keyword}"): if on { json!(true) } else { Value::Null } });
        self.update(email_id, patch).await
    }

    /// Move between folders by patching `mailboxIds`: one call, atomic on the
    /// server — there is no COPY-then-EXPUNGE window where the message is in
    /// both or neither.
    pub async fn move_email(&self, email_id: &str, from: &str, to: &str) -> Result<(), MailError> {
        let patch = json!({ format!("mailboxIds/{from}"): Value::Null, format!("mailboxIds/{to}"): true });
        self.update(email_id, patch).await
    }

    /// A new top-level folder.
    pub async fn create_mailbox(&self, name: &str) -> Result<(), MailError> {
        let out = self
            .call(vec![self.method(
                "Mailbox/set",
                json!({ "create": { "n": { "name": name, "parentId": Value::Null } } }),
                "c",
            )])
            .await?;
        let r = take(&out, "c")?;
        if let Some(err) = r.pointer("/notCreated/n") {
            return Err(set_error(err));
        }
        Ok(())
    }

    pub async fn destroy(&self, email_id: &str) -> Result<(), MailError> {
        let out = self
            .call(vec![self.method("Email/set", json!({ "destroy": [email_id] }), "d")])
            .await?;
        let r = take(&out, "d")?;
        if let Some(err) = r.pointer(&format!("/notDestroyed/{email_id}")) {
            return Err(set_error(err));
        }
        Ok(())
    }

    async fn update(&self, email_id: &str, patch: Value) -> Result<(), MailError> {
        let out = self
            .call(vec![self.method("Email/set", json!({ "update": { email_id: patch } }), "u")])
            .await?;
        let r = take(&out, "u")?;
        if let Some(err) = r.pointer(&format!("/notUpdated/{email_id}")) {
            return Err(set_error(err));
        }
        Ok(())
    }

    // MARK: - Writing

    async fn upload(&self, raw: &[u8]) -> Result<String, MailError> {
        let url = fill(&self.upload_url, &[("accountId", &self.account_id)]);
        let resp = self
            .http
            .post(url)
            .header("Authorization", &self.auth)
            .header("Content-Type", "message/rfc822")
            .timeout(Duration::from_secs(300))
            .body(raw.to_vec())
            .send()
            .await
            .map_err(http_error)?;
        if !resp.status().is_success() {
            return Err(status_error(resp.status(), "upload"));
        }
        let doc: Value = resp.json().await.map_err(MailError::protocol)?;
        doc.get("blobId")
            .and_then(Value::as_str)
            .map(str::to_string)
            .ok_or_else(|| MailError::Protocol { message: "the server returned no blobId".into() })
    }

    /// File a message in a folder without sending it — a draft, or the copy of
    /// something sent elsewhere.
    pub async fn import(&self, raw: &[u8], mailbox_id: &str, keywords: &[&str]) -> Result<(), MailError> {
        let blob = self.upload(raw).await?;
        let kw: serde_json::Map<String, Value> =
            keywords.iter().map(|k| (k.to_string(), json!(true))).collect();
        let out = self
            .call(vec![self.method(
                "Email/import",
                json!({ "emails": { "i": {
                    "blobId": blob,
                    "mailboxIds": { mailbox_id: true },
                    "keywords": kw,
                } } }),
                "i",
            )])
            .await?;
        let r = take(&out, "i")?;
        if let Some(err) = r.pointer("/notCreated/i") {
            return Err(set_error(err));
        }
        Ok(())
    }

    /// Hand a message to the server for delivery and file it in Sent.
    ///
    /// Import into Drafts as `$draft`, submit, and let the server move it to
    /// Sent on success: that is the one sequence every RFC 8621 server
    /// accepts, and it leaves a message in Drafts — not a lost one — if the
    /// submission is refused.
    ///
    /// `own` is the mailbox's main address. The envelope names the address of the identity the letter goes out
    /// under, not always the one in `From:`: a server refuses an envelope that is not its identity's
    /// ("forbiddenFrom"), and it has an identity only for the addresses it knows as this mailbox's.
    pub async fn submit(
        &self,
        from_email: &str,
        own: &str,
        raw: &[u8],
        recipients: &[String],
        drafts_id: &str,
        sent_id: Option<&str>,
    ) -> Result<(), MailError> {
        self.submit_with(from_email, own, raw, recipients, drafts_id, sent_id, None).await.map(|_| ())
    }

    /// `submit`, held by the server until `at_unix` (FUTURERELEASE, RFC 4865, as RFC 8621 §7 uses it). `None`
    /// when this server does not, or not for so long. The ticket names the submission and the letter.
    #[allow(clippy::too_many_arguments)]
    pub async fn submit_later(
        &self,
        from_email: &str,
        own: &str,
        raw: &[u8],
        recipients: &[String],
        drafts_id: &str,
        sent_id: Option<&str>,
        at_unix: i64,
    ) -> Result<Option<String>, MailError> {
        let wait = at_unix - chrono::Utc::now().timestamp();
        if wait < 1 || wait > self.max_delay {
            return Ok(None);
        }
        self.submit_with(from_email, own, raw, recipients, drafts_id, sent_id, Some(wait)).await.map(Some)
    }

    /// Stop a held submission and take the letter off the server. `false`: it is no longer held.
    pub async fn cancel_later(&self, ticket: &str) -> Result<bool, MailError> {
        let Some((submission, email)) = ticket.split_once(' ') else {
            return Err(MailError::Protocol { message: "not a ticket of this server".into() });
        };
        let out = self
            .call(vec![self.method(
                "EmailSubmission/set",
                json!({ "update": { submission: { "undoStatus": "canceled" } } }),
                "c",
            )])
            .await?;
        if take(&out, "c")?.pointer("/updated").and_then(|u| u.get(submission)).is_none() {
            return Ok(false);
        }
        // Stopped: from here on nothing may turn this into "it went out".
        let _ = self.destroy(email).await;
        Ok(true)
    }

    #[allow(clippy::too_many_arguments)]
    async fn submit_with(
        &self,
        from_email: &str,
        own: &str,
        raw: &[u8],
        recipients: &[String],
        drafts_id: &str,
        sent_id: Option<&str>,
        hold: Option<i64>,
    ) -> Result<String, MailError> {
        let (identity, envelope_from) = self.identity(from_email, own).await?;
        let blob = self.upload(raw).await?;

        let mut on_success = serde_json::Map::new();
        on_success.insert("keywords/$draft".into(), Value::Null);
        on_success.insert(format!("mailboxIds/{drafts_id}"), Value::Null);
        if let Some(sent) = sent_id {
            on_success.insert(format!("mailboxIds/{sent}"), json!(true));
        } else {
            // No Sent folder to move to: keep it where it is, no longer a draft.
            on_success.remove(&format!("mailboxIds/{drafts_id}"));
        }

        let mut mail_from = json!({ "email": envelope_from });
        if let Some(seconds) = hold {
            mail_from["parameters"] = json!({ "HOLDFOR": seconds.to_string() });
        }
        let rcpt: Vec<Value> = recipients.iter().map(|r| json!({ "email": r })).collect();
        let out = self
            .call(vec![
                self.method(
                    "Email/import",
                    json!({ "emails": { "m": {
                        "blobId": blob,
                        "mailboxIds": { drafts_id: true },
                        "keywords": { "$draft": true, "$seen": true },
                    } } }),
                    "i",
                ),
                self.method(
                    "EmailSubmission/set",
                    json!({
                        "create": { "s": {
                            "identityId": identity,
                            "emailId": "#m",
                            // Explicit, so a Bcc: recipient gets the message
                            // without any header naming them.
                            "envelope": { "mailFrom": mail_from, "rcptTo": rcpt },
                        } },
                        "onSuccessUpdateEmail": { "#s": Value::Object(on_success) },
                    }),
                    "s",
                ),
            ])
            .await?;
        let imported = take(&out, "i")?;
        if let Some(err) = imported.pointer("/notCreated/m") {
            return Err(set_error(err));
        }
        let sub = take(&out, "s")?;
        if let Some(err) = sub.pointer("/notCreated/s") {
            return Err(set_error(err));
        }
        let id = |doc: &Value, at: &str| doc.pointer(at).and_then(Value::as_str).unwrap_or_default().to_string();
        Ok(format!("{} {}", id(sub, "/created/s/id"), id(imported, "/created/m/id")))
    }

    /// The identity to send as, and its address: the one of `email`, made if the server lets us, else the
    /// one of the mailbox's own address, else the first.
    async fn identity(&self, email: &str, own: &str) -> Result<(String, String), MailError> {
        let out = self
            .call(vec![self.method("Identity/get", json!({ "ids": null }), "id")])
            .await?;
        let list = take(&out, "id")?
            .get("list")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        if let Some(found) = identity_of(&list, email) {
            return Ok(found);
        }
        // None for this address: ask for one. RFC 8621 lets a client create identities, and plenty of small
        // servers accept it.
        let out = self
            .call(vec![self.method(
                "Identity/set",
                json!({ "create": { "n": { "name": "", "email": email } } }),
                "n",
            )])
            .await?;
        let made = take(&out, "n")?;
        if let Some(err) = made.pointer("/notCreated/n") {
            // The server will not make one for this address: the mailbox's own is the best that is left.
            let first = list.first().and_then(|i| i.get("email")).and_then(Value::as_str).unwrap_or_default();
            return identity_of(&list, own).or_else(|| identity_of(&list, first)).ok_or_else(|| set_error(err));
        }
        made.pointer("/created/n/id")
            .and_then(Value::as_str)
            .map(|id| (id.to_string(), email.to_string()))
            .ok_or_else(|| MailError::Protocol { message: "the server has no sender identity".into() })
    }

    // MARK: - Signature

    /// The text signature the server keeps on the identity of this address (RFC 8621 `Identity.textSignature`),
    /// `None` when there is no such identity or the server keeps no signature (an empty one is `Some("")`).
    pub async fn signature(&self, email: &str) -> Result<Option<String>, MailError> {
        let out = self
            .call(vec![self.method(
                "Identity/get",
                json!({ "ids": null, "properties": ["id", "email", "textSignature"] }),
                "sg",
            )])
            .await?;
        let list = take(&out, "sg")?.get("list").and_then(Value::as_array).cloned().unwrap_or_default();
        Ok(signature_of(&list, email))
    }

    /// Write the signature to the identity of this address, making the identity if the server has none.
    pub async fn set_signature(&self, email: &str, text: &str) -> Result<(), MailError> {
        let (id, _) = self.identity(email, email).await?;
        let out = self
            .call(vec![self.method(
                "Identity/set",
                json!({ "update": { id.clone(): { "textSignature": text } } }),
                "ss",
            )])
            .await?;
        let r = take(&out, "ss")?;
        if let Some(err) = r.pointer(&format!("/notUpdated/{id}")) {
            return Err(set_error(err));
        }
        Ok(())
    }

    // MARK: - Push

    /// Park on the server's event stream until the Email state moves away from
    /// `known`, `window` runs out, or `stop` fires. `true` means "re-sync".
    ///
    /// `known` is the state the last sync saw. A server that sends a state
    /// event the moment the stream opens would otherwise make this return at
    /// once, forever; comparing against what we already have turns that event
    /// into the no-op it is.
    pub async fn wait_for_change(
        &self,
        known: Option<&str>,
        window: Duration,
        stop: &Notify,
    ) -> Result<bool, MailError> {
        let Some(template) = &self.event_source_url else {
            // No push on this server: behave like a watch that timed out, and
            // let the caller's loop come back around.
            return Ok(tokio::select! {
                _ = tokio::time::sleep(window.min(Duration::from_secs(60))) => true,
                _ = stop.notified() => false,
            });
        };
        let url = fill(template, &[("types", "Email"), ("closeafter", "no"), ("ping", "30")]);
        let resp = self
            .http
            .get(url)
            .header("Authorization", &self.auth)
            .header("Accept", "text/event-stream")
            .send()
            .await
            .map_err(http_error)?;
        if !resp.status().is_success() {
            return Err(status_error(resp.status(), "events"));
        }
        let mut stream = resp.bytes_stream();
        let mut buf = String::new();
        let deadline = tokio::time::sleep(window);
        tokio::pin!(deadline);

        loop {
            tokio::select! {
                _ = &mut deadline => return Ok(false),
                _ = stop.notified() => return Ok(false),
                chunk = stream.next() => {
                    let Some(chunk) = chunk else { return Ok(false) };
                    buf.push_str(&String::from_utf8_lossy(&chunk.map_err(http_error)?));
                    while let Some(end) = buf.find("\n\n") {
                        let event: String = buf.drain(..end + 2).collect();
                        if event_moves_email(&event, &self.account_id, known) {
                            return Ok(true);
                        }
                    }
                }
            }
        }
    }
}

/// Does one SSE event say the Email state differs from `known`?
fn event_moves_email(event: &str, account_id: &str, known: Option<&str>) -> bool {
    if !event.lines().any(|l| l.trim() == "event: state") {
        return false;
    }
    let data: String = event
        .lines()
        .filter_map(|l| l.strip_prefix("data:"))
        .map(str::trim)
        .collect::<Vec<_>>()
        .join("");
    let Ok(doc) = serde_json::from_str::<Value>(&data) else { return false };
    match doc.pointer(&format!("/changed/{account_id}/Email")).and_then(Value::as_str) {
        Some(now) => known != Some(now),
        None => false,
    }
}

/// Find the response to call `id`, turning a JMAP error response into ours.
/// The id and address of the identity whose address is `email`.
fn identity_of(list: &[Value], email: &str) -> Option<(String, String)> {
    list.iter().find_map(|i| {
        let address = i.get("email")?.as_str()?;
        address.eq_ignore_ascii_case(email).then_some((i.get("id")?.as_str()?.to_string(), address.to_string()))
    })
}

/// The signature of the identity whose address is `email`, else of the first one that has the field.
fn signature_of(list: &[Value], email: &str) -> Option<String> {
    let own = list.iter().find(|i| i.get("email").and_then(Value::as_str).is_some_and(|e| e.eq_ignore_ascii_case(email)));
    own.or_else(|| list.first()).and_then(|i| i.get("textSignature")).and_then(Value::as_str).map(str::to_string)
}

fn take<'a>(responses: &'a [Value], id: &str) -> Result<&'a Value, MailError> {
    let found = responses
        .iter()
        .find(|r| r.get(2).and_then(Value::as_str) == Some(id))
        .ok_or_else(|| MailError::Protocol { message: format!("no reply to call {id}") })?;
    if found.get(0).and_then(Value::as_str) == Some("error") {
        let err = &found[1];
        let kind = err.get("type").and_then(Value::as_str).unwrap_or("error");
        let detail = err.get("description").and_then(Value::as_str).unwrap_or("");
        return Err(MailError::Protocol { message: format!("{kind} {detail}").trim().to_string() });
    }
    Ok(&found[1])
}

/// What the session says about holding letters: seconds, 0 when the server does not offer FUTURERELEASE.
fn max_delay(session: &Value, account_id: &str) -> i64 {
    let submission = &session["accounts"][account_id]["accountCapabilities"][SUBMISSION];
    let offered = submission["submissionExtensions"]
        .as_object()
        .is_some_and(|m| m.keys().any(|k| k.eq_ignore_ascii_case("FUTURERELEASE")));
    if offered { submission["maxDelayedSend"].as_i64().unwrap_or(0) } else { 0 }
}

fn set_error(err: &Value) -> MailError {
    let kind = err.get("type").and_then(Value::as_str).unwrap_or("error");
    let detail = err.get("description").and_then(Value::as_str).unwrap_or("");
    MailError::Protocol { message: format!("{kind} {detail}").trim().to_string() }
}

fn addresses(v: Option<&Value>) -> Vec<(String, String)> {
    v.and_then(Value::as_array)
        .map(|list| {
            list.iter()
                .map(|a| {
                    (
                        a.get("name").and_then(Value::as_str).unwrap_or("").to_string(),
                        a.get("email").and_then(Value::as_str).unwrap_or("").to_string(),
                    )
                })
                .collect()
        })
        .unwrap_or_default()
}

fn joined(v: Option<&Value>) -> String {
    addresses(v).into_iter().map(|(_, e)| e).filter(|e| !e.is_empty()).collect::<Vec<_>>().join(", ")
}

fn id_list(v: Option<&Value>) -> Vec<String> {
    v.and_then(Value::as_array)
        .map(|l| l.iter().filter_map(|x| x.as_str().map(str::to_string)).collect())
        .unwrap_or_default()
}

/// RFC 3339 `receivedAt` to epoch seconds, without a date crate: the format is
/// fixed (`YYYY-MM-DDTHH:MM:SS[.fff]Z` or with an offset), and a parse failure
/// is "unknown date" — zero — not an error that hides the message.
pub fn parse_rfc3339(s: &str) -> i64 {
    let b = s.as_bytes();
    if b.len() < 19 {
        return 0;
    }
    let num = |a: usize, z: usize| s.get(a..z).and_then(|x| x.parse::<i64>().ok());
    let (Some(y), Some(mo), Some(d), Some(h), Some(mi), Some(se)) =
        (num(0, 4), num(5, 7), num(8, 10), num(11, 13), num(14, 16), num(17, 19))
    else {
        return 0;
    };
    // Days from civil (Howard Hinnant's algorithm).
    let y2 = if mo <= 2 { y - 1 } else { y };
    let era = y2.div_euclid(400);
    let yoe = y2 - era * 400;
    let doy = (153 * (if mo > 2 { mo - 3 } else { mo + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let mut t = days * 86_400 + h * 3600 + mi * 60 + se;

    // Skip fractional seconds, then read an optional ±hh:mm offset.
    let mut rest = &s[19..];
    if let Some(stripped) = rest.strip_prefix('.') {
        rest = stripped.trim_start_matches(|c: char| c.is_ascii_digit());
    }
    if let Some(sign) = rest.chars().next().filter(|c| *c == '+' || *c == '-') {
        let oh = rest.get(1..3).and_then(|x| x.parse::<i64>().ok()).unwrap_or(0);
        let om = rest.get(4..6).and_then(|x| x.parse::<i64>().ok()).unwrap_or(0);
        let off = oh * 3600 + om * 60;
        t -= if sign == '+' { off } else { -off };
    }
    t
}

fn to_header(account_id: &str, mailbox: &str, e: &Value) -> Option<RemoteEmail> {
    let id = e.get("id")?.as_str()?.to_string();
    let mailbox_ids: Vec<String> = e
        .get("mailboxIds")
        .and_then(Value::as_object)
        .map(|m| m.iter().filter(|(_, v)| v.as_bool() == Some(true)).map(|(k, _)| k.clone()).collect())
        .unwrap_or_default();
    let keywords = e.get("keywords");
    let has = |k: &str| keywords.and_then(|m| m.get(k)).and_then(Value::as_bool).unwrap_or(false);
    let from = addresses(e.get("from")).into_iter().next().unwrap_or_default();
    let text = |k: &str| e.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    let ids = |k: &str| id_list(e.get(k)).join(" ");

    Some(RemoteEmail {
        id,
        mailbox_ids,
        header: MessageHeader {
            account_id: account_id.to_string(),
            mailbox: mailbox.to_string(),
            uid: 0,
            subject: text("subject"),
            from_name: from.0,
            from_addr: from.1,
            to_addrs: joined(e.get("to")),
            cc_addrs: joined(e.get("cc")),
            reply_to: joined(e.get("replyTo")),
            message_id: id_list(e.get("messageId")).into_iter().next().unwrap_or_default(),
            in_reply_to: ids("inReplyTo"),
            references: ids("references"),
            date_unix: parse_rfc3339(&text("receivedAt")),
            seen: has("$seen"),
            flagged: has("$flagged"),
            has_attachments: e.get("hasAttachment").and_then(Value::as_bool).unwrap_or(false),
            preview: text("preview"),
            size: e.get("size").and_then(Value::as_u64).unwrap_or(0) as u32,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_bare_host_goes_through_well_known() {
        assert_eq!(session_url("mail.example.org").unwrap(), "https://mail.example.org/.well-known/jmap");
        assert_eq!(session_url("https://mail.example.org/").unwrap(), "https://mail.example.org/.well-known/jmap");
    }

    #[test]
    fn a_full_session_url_is_kept() {
        assert_eq!(
            session_url("https://api.fastmail.com/jmap/session").unwrap(),
            "https://api.fastmail.com/jmap/session"
        );
        assert!(session_url("  ").is_err());
    }

    #[test]
    fn dates_parse_with_offsets_and_fractions() {
        assert_eq!(parse_rfc3339("1970-01-01T00:00:00Z"), 0);
        assert_eq!(parse_rfc3339("2026-12-12T10:00:00Z"), 1_797_069_600);
        assert_eq!(parse_rfc3339("2026-12-12T10:00:00.250Z"), 1_797_069_600);
        assert_eq!(parse_rfc3339("2026-12-12T12:00:00+02:00"), 1_797_069_600);
        assert_eq!(parse_rfc3339("nonsense"), 0);
    }

    #[test]
    fn a_state_event_for_a_known_state_is_not_a_change() {
        let ev = "event: state\ndata: {\"changed\":{\"A1\":{\"Email\":\"s5\"}}}\n\n";
        assert!(!event_moves_email(ev, "A1", Some("s5")));
        assert!(event_moves_email(ev, "A1", Some("s4")));
        assert!(event_moves_email(ev, "A1", None));
        assert!(!event_moves_email("event: ping\ndata: {}\n\n", "A1", None));
    }

    #[test]
    fn a_message_becomes_a_header() {
        let e = json!({
            "id": "M1", "receivedAt": "2026-12-12T10:00:00Z", "size": 1200,
            "subject": "Hi", "from": [{"name": "Ann", "email": "ann@example.org"}],
            "to": [{"email": "me@example.org"}], "messageId": ["abc@example.org"],
            "references": ["r1@x", "r2@x"], "keywords": {"$seen": true},
            "hasAttachment": true, "preview": "hello"
        });
        let r = to_header("acc", "INBOX", &e).unwrap();
        assert_eq!(r.id, "M1");
        assert_eq!(r.header.from_name, "Ann");
        assert_eq!(r.header.to_addrs, "me@example.org");
        assert_eq!(r.header.references, "r1@x r2@x");
        assert!(r.header.seen && !r.header.flagged && r.header.has_attachments);
        assert_eq!(r.header.preview, "hello");
    }
}

#[cfg(test)]
mod signature_tests {
    use super::*;

    #[test]
    fn the_signature_comes_from_the_identity_of_our_address() {
        let list = vec![
            json!({ "id": "a", "email": "other@x.org", "textSignature": "Other" }),
            json!({ "id": "b", "email": "Me@X.org", "textSignature": "Best,\nMe" }),
        ];
        assert_eq!(signature_of(&list, "me@x.org").as_deref(), Some("Best,\nMe"));
        // No identity of ours: the first one stands in.
        assert_eq!(signature_of(&list, "new@x.org").as_deref(), Some("Other"));
        assert_eq!(signature_of(&[], "me@x.org"), None);
        // A server that keeps no signature says nothing.
        assert_eq!(signature_of(&[json!({ "id": "c", "email": "me@x.org" })], "me@x.org"), None);
    }
}
