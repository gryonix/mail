//! Exchange Web Services — SOAP over HTTPS, for Exchange servers a company
//! runs itself (Exchange Online has moved to Graph; see `graph.rs`).
//!
//! Only what mail needs: folders, a page of headers, the raw message, flags,
//! move, delete, send and save-as-draft. Requests are written by hand and
//! answers are read with a namespace-blind XML tree, so a server that adds
//! elements we do not know changes nothing.
//!
//! Sign-in is Basic (login and password), a Bearer token, or — for servers
//! that switched Basic off and accept only NTLM — NTLMv2 (`ntlm.rs`), tried
//! when the server's first refusal offers nothing else. Kerberos is not
//! supported and is named as such in the error instead of a bare 401.

mod people;

use std::collections::HashMap;
use std::time::Duration;

use base64::Engine as _;

use crate::error::MailError;
use crate::server_search::Wanted;
use crate::jmap::{parse_rfc3339, RemoteEmail, RemoteMailbox};
use crate::model::{AccountConfig, AttachmentInfo, MailboxInfo, MailboxRole, MessageHeader};

pub struct Client {
    http: reqwest::Client,
    auth: String,
    url: String,
    /// The login and password, when there is no token: what NTLM signs with.
    creds: Option<crate::ntlm::Creds>,
    /// Set once the server has shown that it wants NTLM.
    ntlm: std::sync::atomic::AtomicBool,
}

/// A trace of each EWS request when `GRYONIXMAIL_DEBUG_EWS` is set: address, sign-in kind,
/// status and offered sign-ins. Never the password or the Authorization value.
fn trace(what: &str, url: &str, resp: &reqwest::Response) {
    if std::env::var_os("GRYONIXMAIL_DEBUG_EWS").is_some() {
        eprintln!("[ews] {what} {url} -> {} offers {:?}", resp.status(), www_authenticate(resp));
    }
}

fn http_error(e: reqwest::Error) -> MailError {
    MailError::network(e)
}

/// NTLM: our opening, the server's challenge in its 401, then the request
/// itself carrying the answer. All on one connection, which is what the
/// server ties the sign-in to.
async fn ntlm_request(
    http: &reqwest::Client, url: &str, creds: &crate::ntlm::Creds, body: String, timeout: Duration,
) -> Result<reqwest::Response, MailError> {
    let first = http
        .post(url)
        .header("Authorization", crate::ntlm::header(&crate::ntlm::negotiate()))
        .header("Content-Type", "text/xml; charset=utf-8")
        // An empty body goes out with no length at all, and IIS answers such a POST with
        // 411 Length Required instead of a challenge (the school's Exchange did).
        .header("Content-Length", "0")
        .timeout(Duration::from_secs(30))
        .body(Vec::new())
        .send()
        .await
        .map_err(http_error)?;
    trace(&format!("NTLM open (user {:?}, domain {:?})", creds.user, creds.domain), url, &first);
    let challenge = crate::ntlm::challenge_from(&www_authenticate(&first)).ok_or_else(|| MailError::Auth {
        message: format!("the Exchange server did not answer the NTLM sign-in (HTTP {})", first.status().as_u16()),
    })?;
    let answer = crate::ntlm::authenticate(&challenge, creds).map_err(|message| MailError::Protocol { message })?;
    let resp = http
        .post(url)
        .header("Authorization", crate::ntlm::header(&answer))
        .header("Content-Type", "text/xml; charset=utf-8")
        .timeout(timeout)
        .body(body)
        .send()
        .await
        .map_err(http_error)?;
    trace("NTLM answer", url, &resp);
    Ok(resp)
}

/// The values of every `WWW-Authenticate` header of a response.
fn www_authenticate(resp: &reqwest::Response) -> Vec<String> {
    resp.headers().get_all("www-authenticate").iter().filter_map(|v| v.to_str().ok()).map(str::to_string).collect()
}

pub fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

/// The EWS endpoint for what the user typed: a bare host, or a full URL.
pub fn endpoint(input: &str) -> String {
    let t = input.trim().trim_end_matches('/');
    let with = if t.contains("://") { t.to_string() } else { format!("https://{t}") };
    let after = with.find("://").map(|i| i + 3).unwrap_or(0);
    if with[after..].contains('/') { with } else { format!("{with}/EWS/Exchange.asmx") }
}

fn basic(login: &str, password: &str) -> String {
    format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD.encode(format!("{login}:{password}"))
    )
}

fn auth_header(config: &AccountConfig, secret: &str) -> String {
    match crate::auth::oauth_token(secret) {
        Some(t) => format!("Bearer {t}"),
        None => {
            let login = if config.login.is_empty() { &config.email } else { &config.login };
            basic(login, secret)
        }
    }
}

impl Client {
    pub async fn connect(config: &AccountConfig, secret: &str) -> Result<Self, MailError> {
        let mut builder = crate::netpolicy::guard(reqwest::Client::builder())
            .connect_timeout(Duration::from_secs(15))
            .user_agent("gryonixMail")
            // NTLM belongs to one connection; HTTP/2 has none to give it.
            .http1_only();
        // A server whose certificate the person chose to trust.
        if !config.trusted_cert.is_empty() {
            builder = builder.use_preconfigured_tls(crate::tls::client_config(&config.trusted_cert));
        }
        let http = builder.build().map_err(http_error)?;
        let auth = auth_header(config, secret);
        let creds = if crate::auth::oauth_token(secret).is_some() {
            None
        } else {
            let login = if config.login.is_empty() { &config.email } else { &config.login };
            Some(crate::ntlm::Creds::parse(login, secret))
        };
        let url = if config.jmap_url.trim().is_empty() {
            autodiscover(&http, &config.email, &auth, creds.as_ref()).await?
        } else {
            endpoint(&config.jmap_url)
        };
        crate::netpolicy::check(&url)?;
        let client = Self { http, auth, url, creds, ntlm: Default::default() };
        // The credential check, and a check that this really is EWS.
        client.folder_ids(&["inbox"]).await?;
        Ok(client)
    }

    async fn soap(&self, body: &str) -> Result<String, MailError> {
        let envelope = format!(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<soap:Envelope xmlns:soap=\"http://schemas.xmlsoap.org/soap/envelope/\" \
xmlns:t=\"http://schemas.microsoft.com/exchange/services/2006/types\" \
xmlns:m=\"http://schemas.microsoft.com/exchange/services/2006/messages\">\
<soap:Header><t:RequestServerVersion Version=\"Exchange2013_SP1\"/></soap:Header>\
<soap:Body>{body}</soap:Body></soap:Envelope>"
        );
        let resp = self.post(envelope).await?;
        let status = resp.status();
        if status.as_u16() == 401 {
            let offered = www_authenticate(&resp);
            return Err(MailError::Auth {
                message: if self.ntlm.load(std::sync::atomic::Ordering::Relaxed) {
                    "Exchange refused the login or password (NTLM)".into()
                } else if crate::ntlm::only_ntlm(&offered) {
                    "this Exchange server accepts only Kerberos sign-in, which the app does not support; ask the administrator to enable Basic or NTLM authentication for EWS".into()
                } else {
                    "Exchange refused the login or password".into()
                },
            });
        }
        let final_url = resp.url().to_string();
        let content_type = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string();
        let text = resp.text().await.map_err(http_error)?;
        if status.is_server_error() && !text.contains("ResponseCode") {
            return Err(MailError::Network { message: format!("exchange: {status}") });
        }
        if !status.is_success() && !text.trim_start().starts_with('<') {
            return Err(MailError::Protocol { message: format!("exchange: {status}") });
        }
        // Not XML at all: a web page stands where EWS should answer. Say which
        // address answered and what the page is, so the cause can be read off.
        let is_soap = roxmltree::Document::parse(&text)
            .map(|d| d.root_element().tag_name().name() == "Envelope")
            .unwrap_or(false);
        if !is_soap {
            return Err(not_exchange(&self.url, &final_url, status.as_u16(), &content_type, &text));
        }
        Ok(text)
    }

    /// One request, signed in the way the server has shown it wants: Basic or
    /// Bearer first, and NTLM from the moment a refusal offers only that.
    async fn post(&self, envelope: String) -> Result<reqwest::Response, MailError> {
        use std::sync::atomic::Ordering;
        if !self.ntlm.load(Ordering::Relaxed) {
            let resp = self
                .http
                .post(&self.url)
                .header("Authorization", &self.auth)
                .header("Content-Type", "text/xml; charset=utf-8")
                .timeout(Duration::from_secs(90))
                .body(envelope.clone())
                .send()
                .await
                .map_err(http_error)?;
            trace(&format!("{} first", self.auth.split(' ').next().unwrap_or("")), &self.url, &resp);
            if resp.status().as_u16() != 401 || self.creds.is_none() {
                return Ok(resp);
            }
            let offered = www_authenticate(&resp);
            if crate::ntlm::only_ntlm(&offered) {
                self.ntlm.store(true, Ordering::Relaxed);
            } else if crate::ntlm::offers_ntlm(&offered) {
                // Basic was refused but NTLM is on offer too (a school's Exchange often takes only
                // NTLM from people, though it lists Basic): the way Apple's own Mail signs in.
                let resp = self.post_ntlm(envelope).await?;
                if resp.status().as_u16() != 401 {
                    self.ntlm.store(true, Ordering::Relaxed);
                }
                return Ok(resp);
            } else {
                return Ok(resp);
            }
        }
        self.post_ntlm(envelope).await
    }

    async fn post_ntlm(&self, envelope: String) -> Result<reqwest::Response, MailError> {
        let creds = self.creds.as_ref().expect("NTLM is only chosen when there is a password");
        ntlm_request(&self.http, &self.url, creds, envelope, Duration::from_secs(90)).await
    }

    /// `response_error`, naming the server when its answer was not EWS at all:
    /// "which address answered, and with what" is the first thing to know.
    fn response_error(&self, doc: &roxmltree::Document) -> MailError {
        let err = response_error(doc);
        if let MailError::Protocol { message } = &err {
            if message == "the server's answer is not an Exchange reply" {
                let host = self.url.split('/').nth(2).unwrap_or(&self.url);
                let root = doc.root_element().tag_name().name();
                return MailError::Protocol {
                    message: format!(
                        "{host} did not answer with Exchange data (it sent <{root}>: usually a web sign-in page, e.g. Microsoft 365 with Basic sign-in turned off — then use the Microsoft sign-in instead)"
                    ),
                };
            }
        }
        err
    }

    // MARK: - Folders

    /// Ids of well-known folders, in the order asked; `None` where the server
    /// has no such folder (an archive folder, say).
    async fn folder_ids(&self, names: &[&str]) -> Result<Vec<Option<String>>, MailError> {
        let ids: String =
            names.iter().map(|n| format!("<t:DistinguishedFolderId Id=\"{n}\"/>")).collect();
        let text = self
            .soap(&format!(
                "<m:GetFolder><m:FolderShape><t:BaseShape>IdOnly</t:BaseShape></m:FolderShape>\
<m:FolderIds>{ids}</m:FolderIds></m:GetFolder>"
            ))
            .await?;
        let doc = parse(&text)?;
        let mut out = Vec::new();
        for r in doc.descendants().filter(|n| n.tag_name().name() == "GetFolderResponseMessage") {
            let ok = r.attribute("ResponseClass") == Some("Success");
            let id = r
                .descendants()
                .find(|n| n.tag_name().name() == "FolderId")
                .and_then(|n| n.attribute("Id"))
                .map(str::to_string);
            out.push(if ok { id } else { None });
        }
        if out.len() < names.len() {
            // Sign-in worked but the answer is not what EWS says: a login
            // page, a proxy. Say so rather than "no inbox".
            if names.len() == 1 && out.is_empty() {
                return Err(self.response_error(&doc));
            }
            out.resize(names.len(), None);
        }
        if names.len() == 1 && out[0].is_none() {
            return Err(self.response_error(&doc));
        }
        Ok(out)
    }

    /// The name the directory has for this address ("Anna Muster"), so a
    /// letter is signed with it without anyone typing it in. Best effort: a
    /// server that will not say gives `None`.
    pub async fn own_name(&self, email: &str) -> Option<String> {
        let text = self
            .soap(&format!(
                "<m:ResolveNames ReturnFullContactData=\"false\" SearchScope=\"ActiveDirectory\">\
<m:UnresolvedEntry>{}</m:UnresolvedEntry></m:ResolveNames>",
                xml_escape(email)
            ))
            .await
            .ok()?;
        let doc = parse(&text).ok()?;
        let mut first = None;
        for mailbox in doc.descendants().filter(|n| n.tag_name().name() == "Mailbox") {
            let child = |tag: &str| {
                mailbox
                    .children()
                    .find(|n| n.tag_name().name() == tag)
                    .and_then(|n| n.text())
                    .map(|t| t.trim().to_string())
                    .filter(|t| !t.is_empty())
            };
            let Some(name) = child("Name") else { continue };
            if child("EmailAddress").is_some_and(|a| a.eq_ignore_ascii_case(email)) {
                return Some(name);
            }
            first.get_or_insert(name);
        }
        // An address the directory resolved to one entry only.
        first.filter(|n| !n.contains('@'))
    }

    pub async fn mailboxes(&self) -> Result<Vec<RemoteMailbox>, MailError> {
        let special = self
            .folder_ids(&["inbox", "drafts", "sentitems", "deleteditems", "junkemail", "archivemsgfolderroot"])
            .await?;
        let roles = [
            MailboxRole::Inbox,
            MailboxRole::Drafts,
            MailboxRole::Sent,
            MailboxRole::Trash,
            MailboxRole::Junk,
            MailboxRole::Archive,
        ];
        let text = self
            .soap(
                "<m:FindFolder Traversal=\"Deep\"><m:FolderShape><t:BaseShape>Default</t:BaseShape>\
<t:AdditionalProperties><t:FieldURI FieldURI=\"folder:ParentFolderId\"/></t:AdditionalProperties></m:FolderShape>\
<m:ParentFolderIds><t:DistinguishedFolderId Id=\"msgfolderroot\"/></m:ParentFolderIds></m:FindFolder>",
            )
            .await?;
        let doc = parse(&text)?;
        check(&doc, "FindFolderResponseMessage")?;

        struct F {
            id: String,
            parent: String,
            name: String,
            total: u32,
            unread: u32,
        }
        let mut all: Vec<F> = Vec::new();
        for f in doc.descendants().filter(|n| n.tag_name().name() == "Folder") {
            // Only mail folders: calendars, contacts and tasks share the tree.
            let class = child_text(f, "FolderClass");
            if !(class.is_empty() || class.starts_with("IPF.Note")) {
                continue;
            }
            let id = f.children().find(|n| n.tag_name().name() == "FolderId").and_then(|n| n.attribute("Id"));
            let parent =
                f.children().find(|n| n.tag_name().name() == "ParentFolderId").and_then(|n| n.attribute("Id"));
            let (Some(id), name) = (id, child_text(f, "DisplayName")) else { continue };
            if name.is_empty() {
                continue;
            }
            all.push(F {
                id: id.to_string(),
                parent: parent.unwrap_or("").to_string(),
                name,
                total: child_text(f, "TotalCount").parse().unwrap_or(0),
                unread: child_text(f, "UnreadCount").parse().unwrap_or(0),
            });
        }

        let path_of = |f: &F| -> String {
            let mut parts = vec![f.name.clone()];
            let mut cursor = f.parent.clone();
            for _ in 0..32 {
                match all.iter().find(|p| p.id == cursor) {
                    Some(p) => {
                        parts.push(p.name.clone());
                        cursor = p.parent.clone();
                    }
                    None => break,
                }
            }
            parts.reverse();
            parts.join("/")
        };

        Ok(all
            .iter()
            .map(|f| {
                let role = special
                    .iter()
                    .position(|s| s.as_deref() == Some(f.id.as_str()))
                    .map(|i| roles[i])
                    .unwrap_or(MailboxRole::Other);
                RemoteMailbox {
                    id: f.id.clone(),
                    info: MailboxInfo {
                        name: path_of(f),
                        display_name: f.name.clone(),
                        role,
                        total: f.total,
                        unread: f.unread,
                    },
                }
            })
            .collect())
    }

    // MARK: - Messages

    pub async fn headers(
        &self,
        account_id: &str,
        mailbox_name: &str,
        folder_id: &str,
        position: u32,
        limit: u32,
    ) -> Result<(Vec<RemoteEmail>, String), MailError> {
        let props = header_fields();
        let text = self
            .soap(&format!(
                "<m:FindItem Traversal=\"Shallow\"><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape>\
<t:AdditionalProperties>{props}</t:AdditionalProperties></m:ItemShape>\
<m:IndexedPageItemView MaxEntriesReturned=\"{limit}\" Offset=\"{position}\" BasePoint=\"Beginning\"/>\
<m:SortOrder><t:FieldOrder Order=\"Descending\"><t:FieldURI FieldURI=\"item:DateTimeReceived\"/></t:FieldOrder></m:SortOrder>\
<m:ParentFolderIds><t:FolderId Id=\"{}\"/></m:ParentFolderIds></m:FindItem>",
                xml_escape(folder_id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "FindItemResponseMessage")?;
        let rows = doc
            .descendants()
            .filter(|n| n.tag_name().name() == "Message")
            .filter_map(|m| to_header(account_id, mailbox_name, folder_id, m))
            .collect();
        Ok((rows, String::new()))
    }

    /// Letters that have what is wanted, in all these folders with one question: Exchange answers folder by
    /// folder, in the order asked.
    pub async fn find(&self, account_id: &str, folders: &[(String, String)], wanted: &Wanted, limit: u32) -> Result<Vec<RemoteEmail>, MailError> {
        // The order of the parts is the schema's: a restriction stands before the folders, the words after them.
        let (restriction, words) = match wanted {
            Wanted::Words(words) => {
                // Exchange's query language: what has a meaning in it is only a gap between words here.
                let plain = words.join(" ").replace([':', '(', ')', '<', '>', '='], " ");
                (String::new(), format!("<m:QueryString>{}</m:QueryString>", xml_escape(&plain)))
            }
            Wanted::Letter(id) => (
                format!(
                    "<m:Restriction><t:IsEqualTo><t:FieldURI FieldURI=\"message:InternetMessageId\"/><t:FieldURIOrConstant>\
<t:Constant Value=\"{}\"/></t:FieldURIOrConstant></t:IsEqualTo></m:Restriction>",
                    xml_escape(&format!("<{id}>"))
                ),
                String::new(),
            ),
        };
        let ids: String = folders.iter().map(|(_, id)| format!("<t:FolderId Id=\"{}\"/>", xml_escape(id))).collect();
        let props = header_fields();
        let text = self
            .soap(&format!(
                "<m:FindItem Traversal=\"Shallow\"><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape>\
<t:AdditionalProperties>{props}</t:AdditionalProperties></m:ItemShape>\
<m:IndexedPageItemView MaxEntriesReturned=\"{limit}\" Offset=\"0\" BasePoint=\"Beginning\"/>{restriction}\
<m:SortOrder><t:FieldOrder Order=\"Descending\"><t:FieldURI FieldURI=\"item:DateTimeReceived\"/></t:FieldOrder></m:SortOrder>\
<m:ParentFolderIds>{ids}</m:ParentFolderIds>{words}</m:FindItem>"
            ))
            .await?;
        let doc = parse(&text)?;
        let answers: Vec<_> = doc.descendants().filter(|n| n.tag_name().name() == "FindItemResponseMessage").collect();
        // One folder that cannot be searched does not spoil the others.
        if !answers.iter().any(|a| a.attribute("ResponseClass") != Some("Error")) {
            check(&doc, "FindItemResponseMessage")?;
        }
        Ok(answers
            .iter()
            .zip(folders)
            .flat_map(|(answer, (_, folder))| {
                answer.descendants().filter(|n| n.tag_name().name() == "Message").filter_map(move |m| to_header(account_id, "", folder, m))
            })
            .collect())
    }

    /// Names, kinds and sizes of what these letters carry, by letter. Without `GetAttachment` Exchange tells no more.
    pub async fn files_of(&self, ids: &[String]) -> Result<HashMap<String, Vec<AttachmentInfo>>, MailError> {
        let items: String = ids.iter().map(|id| format!("<t:ItemId Id=\"{}\"/>", xml_escape(id))).collect();
        let text = self
            .soap(&format!(
                "<m:GetItem><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape><t:AdditionalProperties>\
<t:FieldURI FieldURI=\"item:Attachments\"/></t:AdditionalProperties></m:ItemShape><m:ItemIds>{items}</m:ItemIds></m:GetItem>"
            ))
            .await?;
        let doc = parse(&text)?;
        // In the order asked; a letter that is gone answers with an error of its own.
        let answers = doc.descendants().filter(|n| n.tag_name().name() == "GetItemResponseMessage");
        Ok(ids
            .iter()
            .cloned()
            .zip(answers.map(|answer| {
                let files = answer.descendants().filter(|n| matches!(n.tag_name().name(), "FileAttachment" | "ItemAttachment")).map(|a| {
                    let kind = child_text(a, "ContentType");
                    let kind = if kind.is_empty() && a.tag_name().name() == "ItemAttachment" { "message/rfc822".into() } else { kind };
                    let inline = if child_text(a, "IsInline") == "true" { "inline" } else { "" };
                    AttachmentInfo::named(&child_text(a, "Name"), &kind, child_text(a, "Size").parse().unwrap_or(0), inline)
                });
                AttachmentInfo::counted(files)
            }))
            .collect())
    }

    pub async fn raw(&self, id: &str) -> Result<Vec<u8>, MailError> {
        let text = self
            .soap(&format!(
                "<m:GetItem><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape>\
<t:IncludeMimeContent>true</t:IncludeMimeContent></m:ItemShape>\
<m:ItemIds><t:ItemId Id=\"{}\"/></m:ItemIds></m:GetItem>",
                xml_escape(id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "GetItemResponseMessage")?;
        let b64 = doc
            .descendants()
            .find(|n| n.tag_name().name() == "MimeContent")
            .and_then(|n| n.text())
            .ok_or_else(|| MailError::Protocol { message: "the server sent no message content".into() })?;
        let clean: String = b64.chars().filter(|c| !c.is_whitespace()).collect();
        base64::engine::general_purpose::STANDARD.decode(clean).map_err(MailError::protocol)
    }

    async fn update(&self, id: &str, field: &str, element: &str) -> Result<(), MailError> {
        let text = self
            .soap(&format!(
                "<m:UpdateItem MessageDisposition=\"SaveOnly\" ConflictResolution=\"AlwaysOverwrite\">\
<m:ItemChanges><t:ItemChange><t:ItemId Id=\"{}\"/><t:Updates><t:SetItemField>\
<t:FieldURI FieldURI=\"{field}\"/><t:Message>{element}</t:Message></t:SetItemField></t:Updates>\
</t:ItemChange></m:ItemChanges></m:UpdateItem>",
                xml_escape(id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "UpdateItemResponseMessage")
    }

    pub async fn set_keyword(&self, id: &str, keyword: &str, on: bool) -> Result<(), MailError> {
        match keyword {
            "$seen" => self.update(id, "message:IsRead", &format!("<t:IsRead>{on}</t:IsRead>")).await,
            _ => {
                let status = if on { "Flagged" } else { "NotFlagged" };
                self.update(id, "item:Flag", &format!("<t:Flag><t:FlagStatus>{status}</t:FlagStatus></t:Flag>")).await
            }
        }
    }

    pub async fn move_email(&self, id: &str, _from: &str, to: &str) -> Result<(), MailError> {
        let text = self
            .soap(&format!(
                "<m:MoveItem><m:ToFolderId><t:FolderId Id=\"{}\"/></m:ToFolderId>\
<m:ItemIds><t:ItemId Id=\"{}\"/></m:ItemIds></m:MoveItem>",
                xml_escape(to),
                xml_escape(id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "MoveItemResponseMessage")
    }

    pub async fn destroy(&self, id: &str) -> Result<(), MailError> {
        let text = self
            .soap(&format!(
                "<m:DeleteItem DeleteType=\"HardDelete\"><m:ItemIds><t:ItemId Id=\"{}\"/></m:ItemIds></m:DeleteItem>",
                xml_escape(id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "DeleteItemResponseMessage")
    }

    // MARK: - Writing

    pub async fn submit(&self, raw: &[u8], bcc: &[String]) -> Result<(), MailError> {
        let mime = crate::remote::with_bcc(raw, bcc);
        let b64 = base64::engine::general_purpose::STANDARD.encode(&mime);
        let text = self
            .soap(&format!(
                "<m:CreateItem MessageDisposition=\"SendAndSaveCopy\"><m:SavedItemFolderId>\
<t:DistinguishedFolderId Id=\"sentitems\"/></m:SavedItemFolderId><m:Items><t:Message>\
<t:MimeContent CharacterSet=\"UTF-8\">{b64}</t:MimeContent></t:Message></m:Items></m:CreateItem>"
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "CreateItemResponseMessage")
    }

    /// Send a finished message at `at_unix`: Exchange keeps it in Drafts until then, with this device off too.
    /// The time is the `PidTagDeferredSendTime` property, as Outlook sets it. The ticket is its `Message-ID`.
    pub async fn submit_later(&self, raw: &[u8], bcc: &[String], at_unix: i64) -> Result<String, MailError> {
        let b64 = base64::engine::general_purpose::STANDARD.encode(crate::remote::with_bcc(raw, bcc));
        let text = self
            .soap(&format!(
                "<m:CreateItem MessageDisposition=\"SendAndSaveCopy\"><m:SavedItemFolderId>\
<t:DistinguishedFolderId Id=\"sentitems\"/></m:SavedItemFolderId><m:Items><t:Message>\
<t:MimeContent CharacterSet=\"UTF-8\">{b64}</t:MimeContent><t:ExtendedProperty>\
<t:ExtendedFieldURI PropertyTag=\"0x3FEF\" PropertyType=\"SystemTime\"/><t:Value>{}</t:Value></t:ExtendedProperty>\
</t:Message></m:Items></m:CreateItem>",
                iso_utc(at_unix)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "CreateItemResponseMessage")?;
        Ok(crate::remote::message_id_of(raw))
    }

    /// Delete a letter Exchange still holds. `false` when it is in Drafts no more: it went out.
    pub async fn cancel_later(&self, message_id: &str, drafts_id: Option<&str>) -> Result<bool, MailError> {
        let folder = match drafts_id {
            Some(id) => format!("<t:FolderId Id=\"{}\"/>", xml_escape(id)),
            None => "<t:DistinguishedFolderId Id=\"drafts\"/>".into(),
        };
        let text = self
            .soap(&format!(
                "<m:FindItem Traversal=\"Shallow\"><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape></m:ItemShape>\
<m:Restriction><t:IsEqualTo><t:FieldURI FieldURI=\"message:InternetMessageId\"/><t:FieldURIOrConstant>\
<t:Constant Value=\"{}\"/></t:FieldURIOrConstant></t:IsEqualTo></m:Restriction>\
<m:ParentFolderIds>{folder}</m:ParentFolderIds></m:FindItem>",
                xml_escape(message_id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "FindItemResponseMessage")?;
        let Some(id) = item_id_of(&doc) else { return Ok(false) };
        self.destroy(&id).await?;
        Ok(true)
    }

    /// A new folder under the top of the mailbox.
    pub async fn create_mailbox(&self, name: &str) -> Result<(), MailError> {
        let text = self
            .soap(&format!(
                "<m:CreateFolder><m:ParentFolderId><t:DistinguishedFolderId Id=\"msgfolderroot\"/>\
</m:ParentFolderId><m:Folders><t:Folder><t:DisplayName>{}</t:DisplayName></t:Folder></m:Folders></m:CreateFolder>",
                xml_escape(name)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "CreateFolderResponseMessage")
    }

    /// A new calendar beside the mailbox's own. Its id.
    pub async fn create_calendar(&self, name: &str) -> Result<String, MailError> {
        let text = self
            .soap(&format!(
                "<m:CreateFolder><m:ParentFolderId><t:DistinguishedFolderId Id=\"calendar\"/>\
</m:ParentFolderId><m:Folders><t:CalendarFolder><t:DisplayName>{}</t:DisplayName></t:CalendarFolder></m:Folders></m:CreateFolder>",
                xml_escape(name)
            ))
            .await?;
        made_folder(&text)
    }

    pub async fn import(&self, raw: &[u8], folder_id: &str) -> Result<(), MailError> {
        let b64 = base64::engine::general_purpose::STANDARD.encode(raw);
        let text = self
            .soap(&format!(
                "<m:CreateItem MessageDisposition=\"SaveOnly\"><m:SavedItemFolderId>\
<t:FolderId Id=\"{}\"/></m:SavedItemFolderId><m:Items><t:Message>\
<t:MimeContent CharacterSet=\"UTF-8\">{b64}</t:MimeContent></t:Message></m:Items></m:CreateItem>",
                xml_escape(folder_id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "CreateItemResponseMessage")
    }
}

/// Where the server keeps EWS, found the way Outlook finds it: ask the
/// Autodiscover service of the address's domain (following its redirects to
/// another address or URL). Where the domain publishes none — common for a
/// university or a small company — the usual webmail names are probed: a
/// server that answers an unsigned EWS request with a 401 that offers a
/// sign-in is taken to be Exchange. Every address tried and what it said goes
/// into the error, so a failure can be read off instead of guessed at.
async fn autodiscover(
    http: &reqwest::Client, email: &str, auth: &str, creds: Option<&crate::ntlm::Creds>,
) -> Result<String, MailError> {
    let domain = email.rsplit_once('@').map(|(_, d)| d).unwrap_or("");
    if domain.is_empty() {
        return Err(MailError::Protocol { message: "enter the server address or a full email address".into() });
    }
    let mut tried: Vec<String> = Vec::new();
    let mut last_auth = false;
    let mut address = email.to_string();
    let mut direct: Option<String> = None;
    // At most three hops: Autodiscover may say "ask for another address".
    for _ in 0..3 {
        let dom = address.rsplit_once('@').map(|(_, d)| d.to_string()).unwrap_or_else(|| domain.to_string());
        let body = format!(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<Autodiscover xmlns=\"http://schemas.microsoft.com/exchange/autodiscover/outlook/requestschema/2006\">\
<Request><EMailAddress>{}</EMailAddress>\
<AcceptableResponseSchema>http://schemas.microsoft.com/exchange/autodiscover/outlook/responseschema/2006a</AcceptableResponseSchema>\
</Request></Autodiscover>",
            xml_escape(&address)
        );
        let mut urls = vec![
            format!("https://autodiscover.{dom}/autodiscover/autodiscover.xml"),
            format!("https://{dom}/autodiscover/autodiscover.xml"),
        ];
        if let Some(u) = direct.take() {
            urls.insert(0, u);
        }
        let mut redirected = false;
        for url in urls {
            if let Err(why) = asks_for_sign_in(http, &url, !url.starts_with("https://autodiscover.")).await {
                tried.push(format!("{}: {why}", short_url(&url)));
                continue;
            }
            let resp = match http
                .post(&url)
                .header("Authorization", auth)
                .header("Content-Type", "text/xml; charset=utf-8")
                .timeout(Duration::from_secs(20))
                .body(body.clone())
                .send()
                .await
            {
                Ok(r) => r,
                Err(e) => {
                    tried.push(format!("{}: {}", short_url(&url), if e.is_timeout() { "no answer (timeout)" } else if e.is_connect() { "cannot connect" } else { "failed" }));
                    continue;
                }
            };
            let mut resp = resp;
            // A server that wants NTLM gets it, as for the mail requests.
            if resp.status().as_u16() == 401 && crate::ntlm::only_ntlm(&www_authenticate(&resp)) {
                if let Some(creds) = creds {
                    match ntlm_request(http, &url, creds, body.clone(), Duration::from_secs(20)).await {
                        Ok(r) => resp = r,
                        Err(_) => {
                            tried.push(format!("{}: NTLM sign-in failed", short_url(&url)));
                            continue;
                        }
                    }
                }
            }
            let status = resp.status().as_u16();
            if status == 401 {
                last_auth = true;
                tried.push(format!("{}: 401, offers {}", short_url(&url), schemes(&www_authenticate(&resp))));
                continue;
            }
            if !resp.status().is_success() {
                tried.push(format!("{}: HTTP {status}", short_url(&url)));
                continue;
            }
            let Ok(text) = resp.text().await else { continue };
            let Ok(doc) = roxmltree::Document::parse(&text) else {
                tried.push(format!("{}: a web page, not Autodiscover data", short_url(&url)));
                continue;
            };
            let field = |name: &str| {
                doc.descendants()
                    .filter(|n| n.tag_name().name() == name)
                    .find_map(|n| n.text())
                    .map(|t| t.trim().to_string())
                    .filter(|t| !t.is_empty())
            };
            if let Some(u) = doc
                .descendants()
                .filter(|n| n.tag_name().name() == "EwsUrl")
                .filter_map(|n| n.text())
                .find(|u| u.starts_with("https://"))
            {
                return Ok(u.to_string());
            }
            match field("Action").as_deref() {
                Some("redirectAddr") => {
                    if let Some(a) = field("RedirectAddr").filter(|a| a.contains('@')) {
                        address = a;
                        redirected = true;
                        break;
                    }
                }
                Some("redirectUrl") => {
                    if let Some(u) = field("RedirectUrl").filter(|u| u.starts_with("https://")) {
                        direct = Some(u);
                        redirected = true;
                        break;
                    }
                }
                _ => {}
            }
            tried.push(format!("{}: answered, but names no EWS address", short_url(&url)));
        }
        if !redirected {
            break;
        }
    }

    // No Autodiscover: look for EWS under the usual names, on the domain and
    // on its parent (stud.example.edu → example.edu).
    let mut bases = vec![domain.to_string()];
    bases.extend(crate::caldav::parent_domains(domain).into_iter().next());
    for base in &bases {
        for host in ["mail", "webmail", "owa", "exchange", "outlook", ""] {
            let host = if host.is_empty() { base.clone() } else { format!("{host}.{base}") };
            let url = format!("https://{host}/EWS/Exchange.asmx");
            if asks_for_sign_in(http, &url, host == *base).await.is_ok() {
                return Ok(url);
            }
        }
    }
    let seen = if tried.is_empty() { "no answer from any address".to_string() } else { tried.join("; ") };
    if last_auth {
        return Err(MailError::Auth { message: format!("Exchange refused the login or password ({seen})") });
    }
    Err(MailError::Protocol {
        message: format!(
            "could not find the Exchange server automatically — enter its address (the one webmail opens on). Tried: {seen}"
        ),
    })
}

/// Whether the address may be given the password. It is asked without one first, and has to ask for a sign-in
/// itself, under its own name. A domain's own website (`website`) also has to show that it is Exchange: it is
/// often somebody else's host.
async fn asks_for_sign_in(http: &reqwest::Client, url: &str, website: bool) -> Result<(), String> {
    let resp = http
        .post(url)
        .header("Content-Type", "text/xml; charset=utf-8")
        .header("Content-Length", "0")
        .timeout(Duration::from_secs(10))
        .body(Vec::new())
        .send()
        .await
        .map_err(|e| if e.is_timeout() { "no answer (timeout)" } else if e.is_connect() { "cannot connect" } else { "failed" }.to_string())?;
    let host = |u: &str| reqwest::Url::parse(u).ok().and_then(|u| u.host_str().map(str::to_string));
    if host(resp.url().as_str()) != host(url) {
        return Err(format!("leads to {}", short_url(resp.url().as_str())));
    }
    if resp.status().as_u16() != 401 {
        return Err(format!("HTTP {}, no sign-in asked for", resp.status().as_u16()));
    }
    let offered: Vec<String> = www_authenticate(&resp).iter().map(|h| h.to_ascii_lowercase()).collect();
    let offers = |kinds: &[&str]| offered.iter().any(|h| kinds.iter().any(|k| h.starts_with(k)));
    let exchange = offers(&["ntlm", "negotiate"])
        || ["x-feserver", "x-owa-version", "x-calculatedbetarget", "x-besku"].iter().any(|h| resp.headers().contains_key(*h));
    if website && !exchange {
        return Err("asks for a sign-in, but is not Exchange".into());
    }
    if offers(&["basic", "ntlm", "negotiate", "bearer"]) { Ok(()) } else { Err("401, offers no sign-in".into()) }
}

fn short_url(u: &str) -> String {
    let rest = u.split("://").nth(1).unwrap_or(u);
    rest.split(['?', '#']).next().unwrap_or(rest).to_string()
}

/// "Basic, NTLM" out of the raw `WWW-Authenticate` values.
fn schemes(headers: &[String]) -> String {
    let names: Vec<String> =
        headers.iter().filter_map(|h| h.split_whitespace().next()).map(str::to_string).collect();
    if names.is_empty() { "no sign-in method".into() } else { names.join(", ") }
}

/// The error for "a web page answered instead of Exchange": the address asked,
/// where the request ended up after redirects, the HTTP status, and the page's
/// title (the quickest clue: "Sign in", "Outlook", a proxy's name).
fn not_exchange(asked: &str, ended: &str, status: u16, content_type: &str, body: &str) -> MailError {
    let short = |u: &str| -> String {
        let rest = u.split("://").nth(1).unwrap_or(u);
        rest.split(['?', '#']).next().unwrap_or(rest).to_string()
    };
    let lower = body.to_ascii_lowercase();
    let title = lower.find("<title>").and_then(|i| {
        let from = i + 7;
        lower[from..].find("</title>").map(|j| body[from..from + j].split_whitespace().collect::<Vec<_>>().join(" "))
    });
    let mut message = format!("{} answered HTTP {status}", short(asked));
    if short(ended) != short(asked) {
        message.push_str(&format!(" after a redirect to {}", short(ended)));
    }
    message.push_str(", but with a web page, not Exchange data");
    if let Some(t) = title.filter(|t| !t.is_empty()) {
        let t: String = t.chars().take(80).collect();
        message.push_str(&format!(" (page title: \"{t}\")"));
    } else if !content_type.is_empty() {
        message.push_str(&format!(" ({content_type})"));
    }
    message.push_str(". Usually a web sign-in or a proxy in front of EWS; the server may need another address");
    MailError::Protocol { message }
}

fn parse(text: &str) -> Result<roxmltree::Document<'_>, MailError> {
    roxmltree::Document::parse(text).map_err(|_| MailError::Protocol {
        message: "the server's answer is not an Exchange reply (a sign-in page or a proxy?)".into(),
    })
}

fn child_text(n: roxmltree::Node, name: &str) -> String {
    n.children()
        .find(|c| c.tag_name().name() == name)
        .and_then(|c| c.text())
        .unwrap_or("")
        .trim()
        .to_string()
}

/// The first non-success answer in a reply, as an error; `Ok` when every
/// `kind` message succeeded.
fn check(doc: &roxmltree::Document, kind: &str) -> Result<(), MailError> {
    let mut seen = false;
    for r in doc.descendants().filter(|n| n.tag_name().name() == kind) {
        seen = true;
        if r.attribute("ResponseClass") != Some("Success") {
            return Err(response_error_of(r));
        }
    }
    if !seen {
        return Err(response_error(doc));
    }
    Ok(())
}

fn response_error(doc: &roxmltree::Document) -> MailError {
    if let Some(f) = doc.descendants().find(|n| n.tag_name().name() == "faultstring") {
        return MailError::Protocol { message: f.text().unwrap_or("fault").trim().to_string() };
    }
    match doc.descendants().find(|n| n.attribute("ResponseClass") == Some("Error")) {
        Some(r) => response_error_of(r),
        None => MailError::Protocol { message: "the server's answer is not an Exchange reply".into() },
    }
}

fn response_error_of(r: roxmltree::Node) -> MailError {
    let code = child_text(r, "ResponseCode");
    let text = child_text(r, "MessageText");
    if code == "ErrorAccessDenied" || code == "ErrorInvalidCredentials" {
        return MailError::Auth { message: format!("{code} {text}").trim().to_string() };
    }
    MailError::Protocol { message: format!("{code} {text}").trim().to_string() }
}

fn mailbox_of(n: roxmltree::Node) -> (String, String) {
    let m = n.descendants().find(|c| c.tag_name().name() == "Mailbox").unwrap_or(n);
    (child_text(m, "Name"), child_text(m, "EmailAddress"))
}

fn recipients(n: roxmltree::Node, name: &str) -> String {
    n.children()
        .find(|c| c.tag_name().name() == name)
        .map(|list| {
            list.children()
                .filter(|c| c.tag_name().name() == "Mailbox")
                .map(|m| child_text(m, "EmailAddress"))
                .filter(|e| !e.is_empty())
                .collect::<Vec<_>>()
                .join(", ")
        })
        .unwrap_or_default()
}

/// What a row of a list is made of.
fn header_fields() -> String {
    let fields = [
        "item:Subject",
        "item:DateTimeReceived",
        "item:HasAttachments",
        "item:Size",
        "item:Flag",
        "item:Preview",
        "message:From",
        "message:ToRecipients",
        "message:CcRecipients",
        "message:ReplyTo",
        "message:InternetMessageId",
        "message:InReplyTo",
        "message:References",
        "message:IsRead",
    ];
    fields.iter().map(|f| format!("<t:FieldURI FieldURI=\"{f}\"/>")).collect()
}

fn to_header(account_id: &str, mailbox_name: &str, folder_id: &str, m: roxmltree::Node) -> Option<RemoteEmail> {
    let id = m.children().find(|c| c.tag_name().name() == "ItemId")?.attribute("Id")?.to_string();
    let from = m
        .children()
        .find(|c| c.tag_name().name() == "From")
        .map(mailbox_of)
        .unwrap_or_default();
    let flagged = m
        .children()
        .find(|c| c.tag_name().name() == "Flag")
        .map(|f| child_text(f, "FlagStatus") == "Flagged")
        .unwrap_or(false);
    let refs = child_text(m, "References").split_whitespace().collect::<Vec<_>>().join(" ");
    Some(RemoteEmail {
        id,
        mailbox_ids: vec![folder_id.to_string()],
        header: MessageHeader {
            account_id: account_id.to_string(),
            mailbox: mailbox_name.to_string(),
            uid: 0,
            subject: child_text(m, "Subject"),
            from_name: from.0,
            from_addr: from.1,
            to_addrs: recipients(m, "ToRecipients"),
            cc_addrs: recipients(m, "CcRecipients"),
            reply_to: recipients(m, "ReplyTo"),
            message_id: child_text(m, "InternetMessageId"),
            in_reply_to: child_text(m, "InReplyTo"),
            references: refs,
            date_unix: parse_rfc3339(&child_text(m, "DateTimeReceived")),
            seen: child_text(m, "IsRead") == "true",
            flagged,
            has_attachments: child_text(m, "HasAttachments") == "true",
            preview: child_text(m, "Preview"),
            size: child_text(m, "Size").parse().unwrap_or(0),
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One answer to every request; whether a password came along is said by the second.
    async fn server(answer: &'static str) -> (String, std::sync::Arc<std::sync::atomic::AtomicBool>) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/autodiscover/autodiscover.xml", l.local_addr().unwrap());
        let told = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let t = told.clone();
        tokio::spawn(async move {
            while let Ok((mut c, _)) = l.accept().await {
                let mut b = [0u8; 4096];
                let n = c.read(&mut b).await.unwrap_or(0);
                if String::from_utf8_lossy(&b[..n]).to_ascii_lowercase().contains("authorization:") { t.store(true, std::sync::atomic::Ordering::SeqCst); }
                let _ = c.write_all(format!("HTTP/1.1 {answer}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).await;
            }
        });
        (url, told)
    }

    #[tokio::test]
    async fn a_website_is_not_given_the_password() {
        let http = reqwest::Client::new();
        for (answer, website, may) in [
            ("200 OK", true, false),
            ("404 Not Found", false, false),
            ("401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"shop\"", true, false),
            ("401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"", false, true),
            ("401 Unauthorized\r\nX-FEServer: EX1\r\nWWW-Authenticate: Basic realm=\"x\"", true, true),
            ("401 Unauthorized\r\nWWW-Authenticate: NTLM", true, true),
        ] {
            let (url, told) = server(answer).await;
            assert_eq!(asks_for_sign_in(&http, &url, website).await.is_ok(), may, "{answer}");
            assert!(!told.load(std::sync::atomic::Ordering::SeqCst), "{answer}");
        }
    }

    #[test]
    fn a_failed_search_is_told_in_plain_words() {
        assert_eq!(short_url("https://mail.uni.de/autodiscover/autodiscover.xml?x=1"), "mail.uni.de/autodiscover/autodiscover.xml");
        assert_eq!(schemes(&["Negotiate".into(), "NTLM realm=\"x\"".into()]), "Negotiate, NTLM");
        assert_eq!(schemes(&[]), "no sign-in method");
    }

    #[test]
    fn a_bare_host_gets_the_ews_path() {
        assert_eq!(endpoint("mail.corp.example"), "https://mail.corp.example/EWS/Exchange.asmx");
        assert_eq!(endpoint("https://mail.corp.example/"), "https://mail.corp.example/EWS/Exchange.asmx");
        assert_eq!(endpoint("https://x.example/ews/exchange.asmx"), "https://x.example/ews/exchange.asmx");
    }

    #[test]
    fn a_find_item_answer_becomes_header_rows() {
        let xml = r#"<s:Envelope xmlns:s="x" xmlns:t="t" xmlns:m="m"><s:Body><m:FindItemResponse>
<m:ResponseMessages><m:FindItemResponseMessage ResponseClass="Success"><m:ResponseCode>NoError</m:ResponseCode>
<m:RootFolder><t:Items><t:Message>
<t:ItemId Id="AAA=" ChangeKey="k"/><t:Subject>Hi &amp; bye</t:Subject>
<t:DateTimeReceived>2026-12-12T10:00:00Z</t:DateTimeReceived><t:Size>1234</t:Size>
<t:HasAttachments>true</t:HasAttachments><t:Flag><t:FlagStatus>Flagged</t:FlagStatus></t:Flag>
<t:From><t:Mailbox><t:Name>Ann</t:Name><t:EmailAddress>ann@x.org</t:EmailAddress></t:Mailbox></t:From>
<t:ToRecipients><t:Mailbox><t:Name>Me</t:Name><t:EmailAddress>me@x.org</t:EmailAddress></t:Mailbox></t:ToRecipients>
<t:InternetMessageId>&lt;a@x&gt;</t:InternetMessageId><t:IsRead>false</t:IsRead>
</t:Message></t:Items></m:RootFolder></m:FindItemResponseMessage></m:ResponseMessages></m:FindItemResponse></s:Body></s:Envelope>"#;
        let doc = roxmltree::Document::parse(xml).unwrap();
        check(&doc, "FindItemResponseMessage").unwrap();
        let m = doc.descendants().find(|n| n.tag_name().name() == "Message").unwrap();
        let r = to_header("acc", "Inbox", "F", m).unwrap();
        assert_eq!(r.id, "AAA=");
        assert_eq!(r.header.subject, "Hi & bye");
        assert_eq!(r.header.from_addr, "ann@x.org");
        assert_eq!(r.header.to_addrs, "me@x.org");
        assert_eq!(r.header.message_id, "<a@x>");
        assert_eq!(r.header.date_unix, 1_797_069_600);
        assert!(r.header.flagged && r.header.has_attachments && !r.header.seen);
        assert_eq!(r.header.size, 1234);
    }

    #[test]
    fn an_error_answer_is_named() {
        let xml = r#"<s:Envelope xmlns:s="x" xmlns:m="m"><s:Body><m:GetItemResponse><m:ResponseMessages>
<m:GetItemResponseMessage ResponseClass="Error"><m:MessageText>Access is denied.</m:MessageText>
<m:ResponseCode>ErrorAccessDenied</m:ResponseCode></m:GetItemResponseMessage></m:ResponseMessages></m:GetItemResponse></s:Body></s:Envelope>"#;
        let doc = roxmltree::Document::parse(xml).unwrap();
        assert!(matches!(check(&doc, "GetItemResponseMessage"), Err(MailError::Auth { .. })));
    }

    #[test]
    fn xml_special_characters_are_escaped() {
        assert_eq!(xml_escape("a<b>&\"c"), "a&lt;b&gt;&amp;&quot;c");
    }
}

// MARK: - Calendar (read only)

/// A calendar folder of an Exchange mailbox.
pub struct CalendarFolder {
    pub id: String,
    pub name: String,
}

/// Seconds since 1970 → (year, month, day, hour, minute, second) in UTC
/// (Howard Hinnant's civil-from-days).
fn civil(unix: i64) -> (i64, i64, i64, i64, i64, i64) {
    let days = unix.div_euclid(86_400);
    let rest = unix.rem_euclid(86_400);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
    (y, m, d, rest / 3600, rest % 3600 / 60, rest % 60)
}

pub(crate) fn iso_utc(unix: i64) -> String {
    let (y, m, d, h, mi, s) = civil(unix);
    format!("{y:04}-{m:02}-{d:02}T{h:02}:{mi:02}:{s:02}Z")
}

fn ics_utc(unix: i64) -> String {
    let (y, m, d, h, mi, s) = civil(unix);
    format!("{y:04}{m:02}{d:02}T{h:02}{mi:02}{s:02}Z")
}

fn ics_date(unix: i64) -> String {
    let (y, m, d, ..) = civil(unix);
    format!("{y:04}{m:02}{d:02}")
}

fn ics_text(s: &str) -> String {
    s.replace('\\', "\\\\").replace(';', "\\;").replace(',', "\\,").replace("\r\n", "\\n").replace('\n', "\\n").replace('\r', "")
}

/// The id of the folder an answer to `CreateFolder` tells of.
fn made_folder(text: &str) -> Result<String, MailError> {
    let doc = parse(text)?;
    check(&doc, "CreateFolderResponseMessage")?;
    let id = doc.descendants().find(|n| n.tag_name().name() == "FolderId").and_then(|n| n.attribute("Id"));
    id.map(str::to_string).ok_or_else(|| MailError::Protocol { message: "Exchange made a calendar and did not name it".into() })
}

/// One occurrence as an iCalendar file: the server has already expanded repeats
/// (`CalendarView`), so each is a plain event of its own.
pub(crate) fn occurrence_ics(item_id: &str, uid: &str, subject: &str, location: &str, notes: &str, start: i64, end: i64, all_day: bool, repeats: bool, alarm_minutes: Option<i64>) -> String {
    let (dtstart, dtend) = if all_day {
        // An all-day event starts at the mailbox's local midnight, which UTC shows as the evening
        // before (or the morning of): half a day later is always the right date.
        (format!("DTSTART;VALUE=DATE:{}", ics_date(start + 43_200)), format!("DTEND;VALUE=DATE:{}", ics_date(end.max(start + 86_400 - 43_200) + 43_200)))
    } else {
        (format!("DTSTART:{}", ics_utc(start)), format!("DTEND:{}", ics_utc(end.max(start))))
    };
    let mut out = String::from("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//gryonixMail//EWS//EN\r\nBEGIN:VEVENT\r\n");
    // The item id differs per occurrence; the series' own UID would repeat.
    let unique = if uid.is_empty() { item_id.to_string() } else { format!("{uid}-{start}") };
    out.push_str(&format!("UID:{}\r\nDTSTAMP:{}\r\n{dtstart}\r\n{dtend}\r\n", ics_text(&unique), ics_utc(start)));
    out.push_str(&format!("SUMMARY:{}\r\n", ics_text(subject)));
    if !location.is_empty() {
        out.push_str(&format!("LOCATION:{}\r\n", ics_text(location)));
    }
    if !notes.trim().is_empty() {
        out.push_str(&format!("DESCRIPTION:{}\r\n", ics_text(notes.trim_end())));
    }
    if let Some(m) = alarm_minutes.filter(|m| *m >= 0) {
        out.push_str(&format!("BEGIN:VALARM\r\nTRIGGER:-PT{m}M\r\nACTION:DISPLAY\r\nDESCRIPTION:Reminder\r\nEND:VALARM\r\n"));
    }
    if repeats {
        // Not part of iCalendar: tells the app this one belongs to a series on the server.
        out.push_str("X-GM-REPEAT:1\r\n");
    }
    out.push_str("END:VEVENT\r\nEND:VCALENDAR\r\n");
    out
}

/// The Windows domain an Exchange server signs people in to, read from its NTLM answer to an
/// opening message (no password involved): the `HDS` of `HDS\\name`.
pub async fn ntlm_domain(url: &str) -> Option<String> {
    let http = reqwest::Client::builder().http1_only().connect_timeout(Duration::from_secs(10)).timeout(Duration::from_secs(15)).build().ok()?;
    let resp = http
        .post(url)
        .header("Authorization", crate::ntlm::header(&crate::ntlm::negotiate()))
        .header("Content-Type", "text/xml; charset=utf-8")
        .header("Content-Length", "0")
        .body(Vec::new())
        .send()
        .await
        .ok()?;
    let challenge = crate::ntlm::challenge_from(&www_authenticate(&resp))?;
    crate::ntlm::netbios_domain(&challenge)
}

impl Client {
    /// `connect` to one known EWS address (no Autodiscover).
    pub async fn connect_at(config: &AccountConfig, secret: &str, url: &str) -> Result<Self, MailError> {
        let mut c = config.clone();
        c.jmap_url = url.to_string();
        Self::connect(&c, secret).await
    }

    /// The mailbox's own calendar and any calendar folders under it.
    /// The mailbox's calendars, the main one first; `true` when the second request (the
    /// other calendars) answered too. Without it the list holds the main calendar only,
    /// which does NOT mean the others are gone.
    pub async fn calendar_folders(&self) -> Result<(Vec<CalendarFolder>, bool), MailError> {
        let text = self
            .soap(
                "<m:GetFolder><m:FolderShape><t:BaseShape>IdOnly</t:BaseShape><t:AdditionalProperties>\
<t:FieldURI FieldURI=\"folder:DisplayName\"/></t:AdditionalProperties></m:FolderShape>\
<m:FolderIds><t:DistinguishedFolderId Id=\"calendar\"/></m:FolderIds></m:GetFolder>",
            )
            .await?;
        let doc = parse(&text)?;
        check(&doc, "GetFolderResponseMessage")?;
        let mut out = Vec::new();
        if let Some(f) = doc.descendants().find(|n| n.tag_name().name() == "CalendarFolder") {
            let id = f.descendants().find(|n| n.tag_name().name() == "FolderId").and_then(|n| n.attribute("Id"));
            if let Some(id) = id {
                let name = child_text(f, "DisplayName");
                out.push(CalendarFolder { id: id.to_string(), name: if name.is_empty() { "Calendar".into() } else { name } });
            }
        }
        // Other calendars of the mailbox: best effort, the main one is enough on its own.
        let mut complete = false;
        if let Ok(text) = self
            .soap(
                "<m:FindFolder Traversal=\"Deep\"><m:FolderShape><t:BaseShape>IdOnly</t:BaseShape><t:AdditionalProperties>\
<t:FieldURI FieldURI=\"folder:DisplayName\"/><t:FieldURI FieldURI=\"folder:FolderClass\"/></t:AdditionalProperties></m:FolderShape>\
<m:ParentFolderIds><t:DistinguishedFolderId Id=\"calendar\"/></m:ParentFolderIds></m:FindFolder>",
            )
            .await
        {
            if let Ok(doc) = parse(&text) {
                complete = check(&doc, "FindFolderResponseMessage").is_ok();
                for f in doc.descendants().filter(|n| n.tag_name().name() == "CalendarFolder") {
                    let id = f.descendants().find(|n| n.tag_name().name() == "FolderId").and_then(|n| n.attribute("Id"));
                    if let Some(id) = id {
                        if !out.iter().any(|c| c.id == id) {
                            out.push(CalendarFolder { id: id.to_string(), name: child_text(f, "DisplayName") });
                        }
                    }
                }
            }
        }
        Ok((out, complete))
    }

    /// The occurrences in `from..to` of one calendar folder, repeats expanded by
    /// the server, as event files the calendar cache already knows how to read.
    pub async fn calendar_view(&self, folder_id: &str, me: &str, from: i64, to: i64) -> Result<Vec<crate::caldav::Resource>, MailError> {
        const SPAN: i64 = 365 * 86_400;
        let mut out: Vec<crate::caldav::Resource> = Vec::new();
        // (item id, uid, subject, location, start, end, all day, repeats, alarm) of what the list gave.
        let mut found: Vec<(String, String, String, String, i64, i64, bool, bool, Option<i64>)> = Vec::new();
        // The lines of a meeting somebody else asked the person to, by item id.
        let mut asked: std::collections::HashMap<String, String> = Default::default();
        let mut a = from;
        while a < to {
            let b = (a + SPAN).min(to);
            let text = self
                .soap(&format!(
                    "<m:FindItem Traversal=\"Shallow\"><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape><t:AdditionalProperties>\
<t:FieldURI FieldURI=\"item:Subject\"/><t:FieldURI FieldURI=\"calendar:Start\"/><t:FieldURI FieldURI=\"calendar:End\"/>\
<t:FieldURI FieldURI=\"calendar:IsAllDayEvent\"/><t:FieldURI FieldURI=\"calendar:Location\"/><t:FieldURI FieldURI=\"calendar:UID\"/>\
<t:FieldURI FieldURI=\"calendar:IsCancelled\"/><t:FieldURI FieldURI=\"calendar:CalendarItemType\"/>\
<t:FieldURI FieldURI=\"calendar:Organizer\"/><t:FieldURI FieldURI=\"calendar:MyResponseType\"/>\
<t:FieldURI FieldURI=\"item:ReminderIsSet\"/><t:FieldURI FieldURI=\"item:ReminderMinutesBeforeStart\"/></t:AdditionalProperties></m:ItemShape>\
<m:CalendarView MaxEntriesReturned=\"2000\" StartDate=\"{}\" EndDate=\"{}\"/>\
<m:ParentFolderIds><t:FolderId Id=\"{}\"/></m:ParentFolderIds></m:FindItem>",
                    iso_utc(a),
                    iso_utc(b),
                    xml_escape(folder_id)
                ))
                .await?;
            let doc = parse(&text)?;
            check(&doc, "FindItemResponseMessage")?;
            for item in doc.descendants().filter(|n| n.tag_name().name() == "CalendarItem") {
                if child_text(item, "IsCancelled") == "true" {
                    continue;
                }
                let Some(id) = item.descendants().find(|n| n.tag_name().name() == "ItemId").and_then(|n| n.attribute("Id")) else { continue };
                let start = parse_rfc3339(&child_text(item, "Start"));
                let end = parse_rfc3339(&child_text(item, "End"));
                if start == 0 {
                    continue;
                }
                let subject = child_text(item, "Subject");
                if let Some(lines) = invitation_lines(item, me) {
                    asked.insert(id.to_string(), lines);
                }
                found.push((
                    id.to_string(),
                    child_text(item, "UID"),
                    subject,
                    child_text(item, "Location"),
                    start,
                    end,
                    child_text(item, "IsAllDayEvent") == "true",
                    matches!(child_text(item, "CalendarItemType").as_str(), "Occurrence" | "Exception" | "RecurringMaster"),
                    if child_text(item, "ReminderIsSet") == "true" { child_text(item, "ReminderMinutesBeforeStart").parse().ok() } else { None },
                ));
            }
            a = b;
        }
        // The list never carries the notes: they come from the items themselves.
        let ids: Vec<String> = found.iter().map(|f| f.0.clone()).collect();
        let notes = self.item_notes(&ids).await;
        for (id, uid, subject, location, start, end, all_day, repeats, alarm) in found {
            let mut ics = occurrence_ics(
                &id,
                &uid,
                if subject.is_empty() { "(no title)" } else { &subject },
                &location,
                notes.get(&id).map(String::as_str).unwrap_or(""),
                start,
                end,
                all_day,
                repeats,
                alarm,
            );
            if let Some(lines) = asked.get(&id) {
                ics = ics.replacen("END:VEVENT\r\n", &format!("{lines}END:VEVENT\r\n"), 1);
            }
            out.push(crate::caldav::Resource { href: id, etag: String::new(), ics });
        }
        Ok(out)
    }

    /// The notes (the body as plain text) of calendar items, by item id. What the server does not
    /// give stays out: an event is shown without notes rather than not at all.
    pub async fn item_notes(&self, ids: &[String]) -> std::collections::HashMap<String, String> {
        let mut out = std::collections::HashMap::new();
        for chunk in ids.chunks(50) {
            let list: String = chunk.iter().map(|i| format!("<t:ItemId Id=\"{}\"/>", xml_escape(i))).collect();
            let Ok(text) = self
                .soap(&format!(
                    "<m:GetItem><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape><t:BodyType>Text</t:BodyType>\
<t:AdditionalProperties><t:FieldURI FieldURI=\"item:Body\"/></t:AdditionalProperties></m:ItemShape>\
<m:ItemIds>{list}</m:ItemIds></m:GetItem>"
                ))
                .await
            else {
                continue;
            };
            let Ok(doc) = parse(&text) else { continue };
            for item in doc.descendants().filter(|n| n.tag_name().name() == "CalendarItem") {
                let Some(id) = item.descendants().find(|n| n.tag_name().name() == "ItemId").and_then(|n| n.attribute("Id")) else { continue };
                let body = child_text(item, "Body");
                if !body.trim().is_empty() {
                    out.insert(id.to_string(), body);
                }
            }
        }
        out
    }
}

// MARK: - Calendar writes

/// What an event is made of, as Exchange is told it.
#[derive(Debug, Clone)]
pub struct EventFields {
    pub title: String,
    pub location: String,
    pub notes: String,
    pub start: i64,
    /// For a whole-day event: the start of the day after its last day.
    pub end: i64,
    pub all_day: bool,
    pub tz: Option<chrono_tz::Tz>,
    /// `None`: leave the reminder alone. `Some(-1)`: none. `Some(n)`: n minutes before.
    pub alarm_minutes: Option<i32>,
}

/// How a series ends.
#[derive(Debug, Clone, PartialEq)]
pub enum RecurrenceEnd {
    Never,
    /// The last day, `YYYY-MM-DD`.
    Until(String),
    Count(u32),
}

/// The repeat of a series on the server: the pattern element kept as XML so it goes back as it came.
#[derive(Debug, Clone)]
pub struct Recurrence {
    pub pattern_xml: String,
    /// `YYYY-MM-DD`.
    pub start_date: String,
    pub end: RecurrenceEnd,
}

impl Recurrence {
    pub fn xml(&self) -> String {
        let range = match &self.end {
            RecurrenceEnd::Never => format!("<t:NoEndRecurrence><t:StartDate>{}</t:StartDate></t:NoEndRecurrence>", self.start_date),
            RecurrenceEnd::Until(d) => format!(
                "<t:EndDateRecurrence><t:StartDate>{}</t:StartDate><t:EndDate>{d}</t:EndDate></t:EndDateRecurrence>",
                self.start_date
            ),
            RecurrenceEnd::Count(n) => format!(
                "<t:NumberedRecurrence><t:StartDate>{}</t:StartDate><t:NumberOfOccurrences>{n}</t:NumberOfOccurrences></t:NumberedRecurrence>",
                self.start_date
            ),
        };
        format!("<t:Recurrence>{}{range}</t:Recurrence>", self.pattern_xml)
    }
}

/// The master of a series, found from one of its occurrences.
#[derive(Debug, Clone)]
pub struct SeriesMaster {
    pub id: String,
    pub start: i64,
    pub end: i64,
    pub recurrence: Option<Recurrence>,
}

/// Windows names of the zones people most often use; Exchange wants these, not the IANA ones.
pub(crate) fn windows_zone(iana: &str) -> Option<&'static str> {
    Some(match iana {
        "UTC" | "Etc/UTC" | "GMT" | "Etc/GMT" => "UTC",
        "Europe/Berlin" | "Europe/Vienna" | "Europe/Zurich" | "Europe/Amsterdam" | "Europe/Rome" | "Europe/Madrid" | "Europe/Paris"
        | "Europe/Brussels" | "Europe/Stockholm" | "Europe/Oslo" | "Europe/Copenhagen" | "Europe/Luxembourg" | "Europe/Monaco" => "W. Europe Standard Time",
        "Europe/Prague" | "Europe/Budapest" | "Europe/Belgrade" | "Europe/Ljubljana" | "Europe/Bratislava" | "Europe/Zagreb" | "Europe/Tirane" => "Central Europe Standard Time",
        "Europe/Warsaw" | "Europe/Sarajevo" | "Europe/Skopje" => "Central European Standard Time",
        "Europe/London" | "Europe/Dublin" => "GMT Standard Time",
        "Europe/Lisbon" => "GMT Standard Time",
        "Europe/Helsinki" | "Europe/Kyiv" | "Europe/Kiev" | "Europe/Riga" | "Europe/Tallinn" | "Europe/Vilnius" | "Europe/Sofia" => "FLE Standard Time",
        "Europe/Athens" | "Europe/Bucharest" => "GTB Standard Time",
        "Europe/Istanbul" => "Turkey Standard Time",
        "Europe/Moscow" | "Europe/Minsk" => "Russian Standard Time",
        "Asia/Jerusalem" => "Israel Standard Time",
        "Asia/Dubai" => "Arabian Standard Time",
        "Asia/Kolkata" | "Asia/Calcutta" => "India Standard Time",
        "Asia/Bangkok" => "SE Asia Standard Time",
        "Asia/Shanghai" | "Asia/Hong_Kong" => "China Standard Time",
        "Asia/Singapore" => "Singapore Standard Time",
        "Asia/Tokyo" => "Tokyo Standard Time",
        "Asia/Seoul" => "Korea Standard Time",
        "Australia/Sydney" | "Australia/Melbourne" => "AUS Eastern Standard Time",
        "Pacific/Auckland" => "New Zealand Standard Time",
        "America/New_York" | "America/Toronto" => "Eastern Standard Time",
        "America/Chicago" => "Central Standard Time",
        "America/Denver" => "Mountain Standard Time",
        "America/Phoenix" => "US Mountain Standard Time",
        "America/Los_Angeles" | "America/Vancouver" => "Pacific Standard Time",
        "America/Sao_Paulo" => "E. South America Standard Time",
        _ => return None,
    })
}

/// The day `unix` falls on in the event's own zone (the person's clock for a whole-day one).
pub fn local_date(f: &EventFields, unix: i64) -> chrono::NaiveDate {
    use crate::ical::{wall_in, Zone};
    let zone = if f.all_day { Zone::Floating } else { f.tz.map(Zone::Named).unwrap_or(Zone::Floating) };
    wall_in(unix, zone).date()
}

fn ews_time(f: &EventFields, unix: i64) -> String {
    if f.all_day {
        crate::ical::wall_in(unix, crate::ical::Zone::Floating).format("%Y-%m-%dT00:00:00").to_string()
    } else {
        iso_utc(unix)
    }
}

/// The zone elements of an event: the person's zone when Exchange knows its name; UTC for a
/// whole-day event or a series whose zone has no Windows name (a series has to be in some zone).
fn zone_xml(f: &EventFields, needed: bool) -> String {
    let id = f.tz.and_then(|t| windows_zone(t.name())).or(if f.all_day || needed { Some("UTC") } else { None });
    match id {
        Some(id) => format!("<t:StartTimeZone Id=\"{id}\"/><t:EndTimeZone Id=\"{id}\"/>"),
        None => String::new(),
    }
}

fn weekday_name(code: &str) -> Option<&'static str> {
    Some(match code {
        "MO" => "Monday",
        "TU" => "Tuesday",
        "WE" => "Wednesday",
        "TH" => "Thursday",
        "FR" => "Friday",
        "SA" => "Saturday",
        "SU" => "Sunday",
        _ => return None,
    })
}

const MONTHS: [&str; 12] = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];

fn index_name(n: i32) -> Option<&'static str> {
    Some(match n {
        1 => "First",
        2 => "Second",
        3 => "Third",
        4 => "Fourth",
        -1 | 5 => "Last",
        _ => return None,
    })
}

/// A repeat rule (`FREQ=WEEKLY;BYDAY=MO,WE`) as Exchange's recurrence, starting on the
/// date of the event's first occurrence.
pub fn recurrence_of_rule(rule: &str, start: &EventFields) -> Result<Recurrence, MailError> {
    use crate::ical::{wall_in, Zone};
    use chrono::Datelike;
    let bad = |why: &str| MailError::Protocol { message: format!("Exchange cannot repeat like this ({why}): {rule}") };
    let zone = if start.all_day { Zone::Floating } else { start.tz.map(Zone::Named).unwrap_or(Zone::Floating) };
    let first = wall_in(start.start, zone).date();
    let mut freq = String::new();
    let (mut interval, mut count, mut until) = (1u32, None::<u32>, None::<String>);
    let (mut by_day, mut by_month_day, mut by_month, mut by_set_pos) = (Vec::<String>::new(), None::<i32>, None::<u32>, None::<i32>);
    for part in rule.trim().trim_start_matches("RRULE:").split(';') {
        let Some((k, v)) = part.split_once('=') else { continue };
        match k.trim().to_ascii_uppercase().as_str() {
            "FREQ" => freq = v.trim().to_ascii_uppercase(),
            "INTERVAL" => interval = v.trim().parse().unwrap_or(1).max(1),
            "COUNT" => count = v.trim().parse().ok(),
            "UNTIL" => {
                let d: String = v.trim().chars().take(8).collect();
                if d.len() == 8 && d.chars().all(|c| c.is_ascii_digit()) {
                    until = Some(format!("{}-{}-{}", &d[..4], &d[4..6], &d[6..8]));
                }
            }
            "BYDAY" => by_day = v.split(',').map(|x| x.trim().to_ascii_uppercase()).filter(|x| !x.is_empty()).collect(),
            "BYMONTHDAY" => by_month_day = v.trim().parse().ok(),
            "BYMONTH" => by_month = v.trim().parse().ok(),
            "BYSETPOS" => by_set_pos = v.trim().parse().ok(),
            _ => {}
        }
    }
    // MO / 2TU / -1FR: the day, and which one of the month it is, if said.
    let split_day = |d: &str| -> Option<(Option<i32>, &'static str)> {
        let code = d.get(d.len().saturating_sub(2)..)?;
        let name = weekday_name(code)?;
        let ord = d[..d.len() - 2].trim_start_matches('+');
        Some((if ord.is_empty() { None } else { ord.parse().ok() }, name))
    };
    let name_of_first = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"][first.weekday().num_days_from_monday() as usize];
    let pattern = match freq.as_str() {
        "DAILY" => format!("<t:DailyRecurrence><t:Interval>{interval}</t:Interval></t:DailyRecurrence>"),
        "WEEKLY" => {
            let mut days: Vec<&str> = by_day.iter().filter_map(|d| split_day(d).map(|(_, n)| n)).collect();
            if days.is_empty() {
                days.push(name_of_first);
            }
            format!(
                "<t:WeeklyRecurrence><t:Interval>{interval}</t:Interval><t:DaysOfWeek>{}</t:DaysOfWeek><t:FirstDayOfWeek>Monday</t:FirstDayOfWeek></t:WeeklyRecurrence>",
                days.join(" ")
            )
        }
        "MONTHLY" | "YEARLY" => {
            let relative = by_day.first().and_then(|d| split_day(d)).map(|(ord, name)| (ord.or(by_set_pos), name));
            let yearly = freq == "YEARLY";
            let month = MONTHS[(by_month.unwrap_or(first.month()).clamp(1, 12) - 1) as usize];
            match relative {
                Some((Some(n), name)) => {
                    let idx = index_name(n).ok_or_else(|| bad("which day of the month"))?;
                    if yearly {
                        format!("<t:RelativeYearlyRecurrence><t:DaysOfWeek>{name}</t:DaysOfWeek><t:DayOfWeekIndex>{idx}</t:DayOfWeekIndex><t:Month>{month}</t:Month></t:RelativeYearlyRecurrence>")
                    } else {
                        format!("<t:RelativeMonthlyRecurrence><t:Interval>{interval}</t:Interval><t:DaysOfWeek>{name}</t:DaysOfWeek><t:DayOfWeekIndex>{idx}</t:DayOfWeekIndex></t:RelativeMonthlyRecurrence>")
                    }
                }
                Some((None, _)) => return Err(bad("a weekday without which one of the month")),
                None => {
                    let day = by_month_day.unwrap_or(first.day() as i32);
                    if !(1..=31).contains(&day) {
                        return Err(bad("the day of the month"));
                    }
                    if yearly {
                        format!("<t:AbsoluteYearlyRecurrence><t:DayOfMonth>{day}</t:DayOfMonth><t:Month>{month}</t:Month></t:AbsoluteYearlyRecurrence>")
                    } else {
                        format!("<t:AbsoluteMonthlyRecurrence><t:Interval>{interval}</t:Interval><t:DayOfMonth>{day}</t:DayOfMonth></t:AbsoluteMonthlyRecurrence>")
                    }
                }
            }
        }
        _ => return Err(bad("the frequency")),
    };
    Ok(Recurrence {
        pattern_xml: pattern,
        start_date: first.format("%Y-%m-%d").to_string(),
        end: match (count, until) {
            (Some(n), _) if n > 0 => RecurrenceEnd::Count(n),
            (_, Some(d)) => RecurrenceEnd::Until(d),
            _ => RecurrenceEnd::Never,
        },
    })
}

/// An element and everything in it, written again with the `t:` prefix.
fn node_xml(n: roxmltree::Node) -> String {
    let name = n.tag_name().name();
    let mut s = format!("<t:{name}");
    for a in n.attributes() {
        s.push_str(&format!(" {}=\"{}\"", a.name(), xml_escape(a.value())));
    }
    s.push('>');
    for c in n.children() {
        if c.is_element() {
            s.push_str(&node_xml(c));
        } else if let Some(t) = c.text() {
            s.push_str(&xml_escape(t));
        }
    }
    s.push_str(&format!("</t:{name}>"));
    s
}

fn recurrence_from(item: roxmltree::Node) -> Option<Recurrence> {
    let rec = item.descendants().find(|n| n.tag_name().name() == "Recurrence")?;
    let mut pattern = None;
    let (mut start_date, mut end) = (String::new(), RecurrenceEnd::Never);
    for c in rec.children().filter(|c| c.is_element()) {
        let day = |t: String| t.trim_end_matches('Z').split(['+', 'T']).next().unwrap_or("").to_string();
        match c.tag_name().name() {
            "NoEndRecurrence" => start_date = day(child_text(c, "StartDate")),
            "EndDateRecurrence" => {
                start_date = day(child_text(c, "StartDate"));
                end = RecurrenceEnd::Until(day(child_text(c, "EndDate")));
            }
            "NumberedRecurrence" => {
                start_date = day(child_text(c, "StartDate"));
                end = RecurrenceEnd::Count(child_text(c, "NumberOfOccurrences").parse().unwrap_or(0));
            }
            _ => pattern = Some(node_xml(c)),
        }
    }
    Some(Recurrence { pattern_xml: pattern?, start_date, end })
}

fn event_body(f: &EventFields, recurrence: Option<&Recurrence>) -> String {
    let mut x = String::new();
    x.push_str(&format!("<t:Subject>{}</t:Subject>", xml_escape(&f.title)));
    x.push_str(&format!("<t:Body BodyType=\"Text\">{}</t:Body>", xml_escape(&f.notes)));
    match f.alarm_minutes {
        Some(n) if n >= 0 => x.push_str(&format!("<t:ReminderIsSet>true</t:ReminderIsSet><t:ReminderMinutesBeforeStart>{n}</t:ReminderMinutesBeforeStart>")),
        Some(_) => x.push_str("<t:ReminderIsSet>false</t:ReminderIsSet>"),
        None => {}
    }
    x.push_str(&format!("<t:Start>{}</t:Start><t:End>{}</t:End>", ews_time(f, f.start), ews_time(f, f.end.max(f.start))));
    x.push_str(&format!("<t:IsAllDayEvent>{}</t:IsAllDayEvent>", f.all_day));
    x.push_str(&format!("<t:Location>{}</t:Location>", xml_escape(&f.location)));
    if let Some(r) = recurrence {
        x.push_str(&r.xml());
    }
    x.push_str(&zone_xml(f, recurrence.is_some()));
    x
}

fn set_field(uri: &str, element: &str) -> String {
    format!("<t:SetItemField><t:FieldURI FieldURI=\"{uri}\"/><t:CalendarItem>{element}</t:CalendarItem></t:SetItemField>")
}

/// Who asked the person to a meeting, and what they answered so far, as iCalendar lines;
/// `None` for the person's own events.
fn invitation_lines(item: roxmltree::Node, me: &str) -> Option<String> {
    let status = match child_text(item, "MyResponseType").as_str() {
        "NoResponseReceived" => "NEEDS-ACTION",
        "Accept" => "ACCEPTED",
        "Tentative" => "TENTATIVE",
        "Decline" => "DECLINED",
        _ => return None,
    };
    if me.is_empty() {
        return None;
    }
    let organizer = item.children().find(|c| c.tag_name().name() == "Organizer").and_then(|o| o.children().find(|c| c.tag_name().name() == "Mailbox"));
    let mut out = String::new();
    if let Some(m) = organizer {
        let name = child_text(m, "Name").replace(['"', '\r', '\n'], "");
        // Inside a company the address may be a directory path, which is no address to write to.
        let address = child_text(m, "EmailAddress");
        let address = if address.contains('@') { address.replace(['\r', '\n'], "") } else { String::new() };
        out.push_str(&format!("ORGANIZER;CN=\"{name}\":mailto:{address}\r\n"));
    }
    out.push_str(&format!("ATTENDEE;PARTSTAT={status}:mailto:{me}\r\n"));
    Some(out)
}

/// The answer to an invitation, as `CreateItem` takes it.
fn answer_body(id: &str, change_key: &str, status: &str, comment: &str) -> String {
    let kind = match status {
        "ACCEPTED" => "AcceptItem",
        "TENTATIVE" => "TentativelyAcceptItem",
        _ => "DeclineItem",
    };
    let body = if comment.trim().is_empty() { String::new() } else { format!("<t:Body BodyType=\"Text\">{}</t:Body>", xml_escape(comment.trim())) };
    format!(
        "<m:CreateItem MessageDisposition=\"SendAndSaveCopy\"><m:Items><t:{kind}>{body}<t:ReferenceItemId Id=\"{}\" ChangeKey=\"{}\"/></t:{kind}></m:Items></m:CreateItem>",
        xml_escape(id),
        xml_escape(change_key)
    )
}

fn item_id_of(doc: &roxmltree::Document) -> Option<String> {
    doc.descendants().find(|n| n.tag_name().name() == "ItemId").and_then(|n| n.attribute("Id")).map(str::to_string)
}

impl Client {
    /// A new event in a calendar folder; its item id. Nobody is invited or told.
    pub async fn create_event(&self, folder_id: &str, f: &EventFields, recurrence: Option<&Recurrence>) -> Result<String, MailError> {
        let text = self
            .soap(&format!(
                "<m:CreateItem SendMeetingInvitations=\"SendToNone\"><m:SavedItemFolderId><t:FolderId Id=\"{}\"/></m:SavedItemFolderId>\
<m:Items><t:CalendarItem>{}</t:CalendarItem></m:Items></m:CreateItem>",
                xml_escape(folder_id),
                event_body(f, recurrence)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "CreateItemResponseMessage")?;
        item_id_of(&doc).ok_or_else(|| MailError::Protocol { message: "Exchange saved the event but sent no id for it".into() })
    }

    /// Change one item (a single event, one occurrence of a series, or a series' master).
    /// `start_end` false leaves the time alone. Returns the item's id as it is now.
    pub async fn update_event(&self, item_id: &str, f: &EventFields, start_end: bool, recurrence: Option<&Recurrence>) -> Result<String, MailError> {
        let mut u = String::new();
        u.push_str(&set_field("item:Subject", &format!("<t:Subject>{}</t:Subject>", xml_escape(&f.title))));
        // The list never carries notes, so an empty field means "not looked at", not "emptied".
        if !f.notes.is_empty() {
            u.push_str(&set_field("item:Body", &format!("<t:Body BodyType=\"Text\">{}</t:Body>", xml_escape(&f.notes))));
        }
        u.push_str(&set_field("calendar:Location", &format!("<t:Location>{}</t:Location>", xml_escape(&f.location))));
        match f.alarm_minutes {
            Some(n) if n >= 0 => {
                u.push_str(&set_field("item:ReminderIsSet", "<t:ReminderIsSet>true</t:ReminderIsSet>"));
                u.push_str(&set_field("item:ReminderMinutesBeforeStart", &format!("<t:ReminderMinutesBeforeStart>{n}</t:ReminderMinutesBeforeStart>")));
            }
            Some(_) => u.push_str(&set_field("item:ReminderIsSet", "<t:ReminderIsSet>false</t:ReminderIsSet>")),
            None => {}
        }
        if start_end {
            u.push_str(&set_field("calendar:IsAllDayEvent", &format!("<t:IsAllDayEvent>{}</t:IsAllDayEvent>", f.all_day)));
            u.push_str(&set_field("calendar:Start", &format!("<t:Start>{}</t:Start>", ews_time(f, f.start))));
            u.push_str(&set_field("calendar:End", &format!("<t:End>{}</t:End>", ews_time(f, f.end.max(f.start)))));
            let z = zone_xml(f, recurrence.is_some());
            if let Some(id) = z.split("StartTimeZone Id=\"").nth(1).and_then(|r| r.split('"').next()) {
                u.push_str(&set_field("calendar:StartTimeZone", &format!("<t:StartTimeZone Id=\"{id}\"/>")));
                u.push_str(&set_field("calendar:EndTimeZone", &format!("<t:EndTimeZone Id=\"{id}\"/>")));
            }
        }
        if let Some(r) = recurrence {
            u.push_str(&set_field("calendar:Recurrence", &r.xml()));
        }
        let text = self
            .soap(&format!(
                "<m:UpdateItem MessageDisposition=\"SaveOnly\" ConflictResolution=\"AlwaysOverwrite\" SendMeetingInvitationsOrCancellations=\"SendToNone\">\
<m:ItemChanges><t:ItemChange><t:ItemId Id=\"{}\"/><t:Updates>{u}</t:Updates></t:ItemChange></m:ItemChanges></m:UpdateItem>",
                xml_escape(item_id)
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "UpdateItemResponseMessage")?;
        Ok(item_id_of(&doc).unwrap_or_else(|| item_id.to_string()))
    }

    /// Replace only the repeat of a series' master (to end it earlier, say).
    pub async fn set_recurrence(&self, master_id: &str, r: &Recurrence) -> Result<(), MailError> {
        let text = self
            .soap(&format!(
                "<m:UpdateItem MessageDisposition=\"SaveOnly\" ConflictResolution=\"AlwaysOverwrite\" SendMeetingInvitationsOrCancellations=\"SendToNone\">\
<m:ItemChanges><t:ItemChange><t:ItemId Id=\"{}\"/><t:Updates>{}</t:Updates></t:ItemChange></m:ItemChanges></m:UpdateItem>",
                xml_escape(master_id),
                set_field("calendar:Recurrence", &r.xml())
            ))
            .await?;
        let doc = parse(&text)?;
        check(&doc, "UpdateItemResponseMessage")
    }

    /// Answer an invitation; Exchange writes to the organiser itself.
    pub async fn answer_event(&self, item_id: &str, status: &str, comment: &str) -> Result<(), MailError> {
        // Exchange wants the item's present version with the answer.
        let text = self
            .soap(&format!(
                "<m:GetItem><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape></m:ItemShape><m:ItemIds><t:ItemId Id=\"{}\"/></m:ItemIds></m:GetItem>",
                xml_escape(item_id)
            ))
            .await?;
        let body = {
            let doc = parse(&text)?;
            check(&doc, "GetItemResponseMessage")?;
            let key = doc.descendants().find(|n| n.tag_name().name() == "ItemId").and_then(|n| n.attribute("ChangeKey")).unwrap_or("");
            answer_body(item_id, key, status, comment)
        };
        let text = self.soap(&body).await?;
        check(&parse(&text)?, "CreateItemResponseMessage")
    }

    /// Take an item out of the calendar (into Deleted Items). One that is already gone is not an error.
    pub async fn delete_event(&self, item_id: &str) -> Result<(), MailError> {
        let text = self
            .soap(&format!(
                "<m:DeleteItem DeleteType=\"MoveToDeletedItems\" SendMeetingCancellations=\"SendToNone\"><m:ItemIds><t:ItemId Id=\"{}\"/></m:ItemIds></m:DeleteItem>",
                xml_escape(item_id)
            ))
            .await?;
        let doc = parse(&text)?;
        match check(&doc, "DeleteItemResponseMessage") {
            Err(MailError::Protocol { message }) if message.contains("ErrorItemNotFound") => Ok(()),
            other => other,
        }
    }

    /// The series an occurrence belongs to; `None` when the item is not part of one.
    pub async fn series_master(&self, occurrence_id: &str) -> Result<Option<SeriesMaster>, MailError> {
        let text = self
            .soap(&format!(
                "<m:GetItem><m:ItemShape><t:BaseShape>IdOnly</t:BaseShape><t:AdditionalProperties>\
<t:FieldURI FieldURI=\"calendar:Start\"/><t:FieldURI FieldURI=\"calendar:End\"/><t:FieldURI FieldURI=\"calendar:Recurrence\"/>\
</t:AdditionalProperties></m:ItemShape><m:ItemIds><t:RecurringMasterItemId OccurrenceId=\"{}\"/></m:ItemIds></m:GetItem>",
                xml_escape(occurrence_id)
            ))
            .await?;
        let doc = parse(&text)?;
        match check(&doc, "GetItemResponseMessage") {
            Ok(()) => {}
            Err(MailError::Protocol { message }) if message.contains("Recurr") || message.contains("Occurrence") || message.contains("ErrorItemNotFound") => return Ok(None),
            Err(e) => return Err(e),
        }
        let Some(item) = doc.descendants().find(|n| n.tag_name().name() == "CalendarItem") else { return Ok(None) };
        let Some(id) = item.descendants().find(|n| n.tag_name().name() == "ItemId").and_then(|n| n.attribute("Id")) else { return Ok(None) };
        Ok(Some(SeriesMaster {
            id: id.to_string(),
            start: parse_rfc3339(&child_text(item, "Start")),
            end: parse_rfc3339(&child_text(item, "End")),
            recurrence: recurrence_from(item),
        }))
    }
}

#[cfg(test)]
mod calendar_tests {
    use super::*;

    #[test]
    fn a_new_calendar_is_told_by_its_id() {
        let answer = |class: &str, code: &str, inside: &str| {
            format!("<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" xmlns:m=\"http://schemas.microsoft.com/exchange/services/2006/messages\" xmlns:t=\"http://schemas.microsoft.com/exchange/services/2006/types\"><s:Body><m:CreateFolderResponse><m:ResponseMessages><m:CreateFolderResponseMessage ResponseClass=\"{class}\"><m:ResponseCode>{code}</m:ResponseCode>{inside}</m:CreateFolderResponseMessage></m:ResponseMessages></m:CreateFolderResponse></s:Body></s:Envelope>")
        };
        let good = answer("Success", "NoError", "<m:Folders><t:CalendarFolder><t:FolderId Id=\"AAMk=\" ChangeKey=\"x\"/></t:CalendarFolder></m:Folders>");
        assert_eq!(made_folder(&good).unwrap(), "AAMk=");
        assert!(made_folder(&answer("Error", "ErrorFolderExists", "")).is_err());
        assert!(made_folder(&answer("Success", "NoError", "")).is_err());
    }

    #[test]
    fn times_round_trip_through_the_text_forms() {
        let t = parse_rfc3339("2026-12-15T09:30:00Z");
        assert_eq!(iso_utc(t), "2026-12-15T09:30:00Z");
        assert_eq!(ics_utc(t), "20261215T093000Z");
        assert_eq!(ics_date(t), "20261215");
    }

    fn fields(start: i64) -> EventFields {
        EventFields { title: String::new(), location: String::new(), notes: String::new(), start, end: start + 3600, all_day: false, tz: Some(chrono_tz::Tz::Europe__Berlin), alarm_minutes: None }
    }

    #[test]
    fn repeat_rules_become_exchange_recurrences() {
        let tue = parse_rfc3339("2026-12-22T09:00:00Z");
        let monthly = recurrence_of_rule("FREQ=MONTHLY;BYDAY=2TU", &fields(tue)).unwrap();
        assert!(monthly.pattern_xml.contains("<t:RelativeMonthlyRecurrence><t:Interval>1</t:Interval><t:DaysOfWeek>Tuesday</t:DaysOfWeek><t:DayOfWeekIndex>Second</t:DayOfWeekIndex>"), "{monthly:?}");
        let last = recurrence_of_rule("FREQ=MONTHLY;BYDAY=FR;BYSETPOS=-1", &fields(tue)).unwrap();
        assert!(last.pattern_xml.contains("<t:DayOfWeekIndex>Last</t:DayOfWeekIndex>"));
        let abs = recurrence_of_rule("FREQ=MONTHLY;INTERVAL=3", &fields(tue)).unwrap();
        assert!(abs.pattern_xml.contains("<t:AbsoluteMonthlyRecurrence><t:Interval>3</t:Interval><t:DayOfMonth>22</t:DayOfMonth>"));
        let yearly = recurrence_of_rule("FREQ=YEARLY;UNTIL=20301231T000000Z", &fields(tue)).unwrap();
        assert!(yearly.pattern_xml.contains("<t:Month>December</t:Month>"));
        assert_eq!(yearly.end, RecurrenceEnd::Until("2030-12-31".into()));
        assert!(yearly.xml().contains("<t:EndDateRecurrence><t:StartDate>2026-12-22</t:StartDate><t:EndDate>2030-12-31</t:EndDate>"));
        let daily = recurrence_of_rule("FREQ=DAILY", &fields(tue)).unwrap();
        assert_eq!(daily.end, RecurrenceEnd::Never);
        // The weekday defaults to the start's own.
        let weekly = recurrence_of_rule("FREQ=WEEKLY", &fields(tue)).unwrap();
        assert!(weekly.pattern_xml.contains("<t:DaysOfWeek>Tuesday</t:DaysOfWeek>"));
        assert!(recurrence_of_rule("FREQ=SECONDLY", &fields(tue)).is_err());
        assert!(recurrence_of_rule("FREQ=MONTHLY;BYDAY=TU", &fields(tue)).is_err());
    }

    #[test]
    fn a_series_pattern_read_from_the_server_goes_back_unchanged() {
        let xml = "<m:Items xmlns:m=\"m\" xmlns:t=\"t\"><t:CalendarItem><t:Recurrence><t:AbsoluteYearlyRecurrence><t:DayOfMonth>5</t:DayOfMonth><t:Month>May</t:Month></t:AbsoluteYearlyRecurrence><t:EndDateRecurrence><t:StartDate>2020-05-05Z</t:StartDate><t:EndDate>2030-05-05Z</t:EndDate></t:EndDateRecurrence></t:Recurrence></t:CalendarItem></m:Items>";
        let doc = roxmltree::Document::parse(xml).unwrap();
        let r = recurrence_from(doc.root_element()).unwrap();
        assert_eq!(r.start_date, "2020-05-05");
        assert_eq!(r.end, RecurrenceEnd::Until("2030-05-05".into()));
        assert_eq!(r.pattern_xml, "<t:AbsoluteYearlyRecurrence><t:DayOfMonth>5</t:DayOfMonth><t:Month>May</t:Month></t:AbsoluteYearlyRecurrence>");
    }

    #[test]
    fn an_all_day_event_keeps_its_date_whatever_the_zone() {
        // Midnight in Berlin (UTC+1) is 23:00 UTC the evening before.
        let start = parse_rfc3339("2026-12-14T23:00:00Z");
        let end = parse_rfc3339("2026-12-15T23:00:00Z");
        let xml = r#"<t:CalendarItem xmlns:t="x"><t:Organizer><t:Mailbox><t:Name>Anna "A" Berg</t:Name><t:EmailAddress>anna@x.org</t:EmailAddress></t:Mailbox></t:Organizer><t:MyResponseType>NoResponseReceived</t:MyResponseType></t:CalendarItem>"#;
        let doc = roxmltree::Document::parse(xml).unwrap();
        let lines = invitation_lines(doc.root_element(), "me@x.org").unwrap();
        assert_eq!(lines, "ORGANIZER;CN=\"Anna A Berg\":mailto:anna@x.org\r\nATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:me@x.org\r\n");
        let own = xml.replace("NoResponseReceived", "Organizer");
        assert!(invitation_lines(roxmltree::Document::parse(&own).unwrap().root_element(), "me@x.org").is_none());
        let kept = occurrence_ics("i", "u", "T", "", "", 1_700_000_000, 1_700_003_600, false, false, None).replacen("END:VEVENT\r\n", &format!("{lines}END:VEVENT\r\n"), 1);
        let (yes, who) = crate::ical::set_partstat(&kept, &["me@x.org".to_string()], "ACCEPTED").unwrap();
        assert_eq!(who, "me@x.org");
        let e = &crate::ical::parse_events(&yes)[0];
        assert_eq!((e.organizer_email.as_str(), e.attendees.len()), ("anna@x.org", 1));
        assert!(answer_body("a&b", "k", "DECLINED", "no <time>").contains("<t:DeclineItem><t:Body BodyType=\"Text\">no &lt;time&gt;</t:Body><t:ReferenceItemId Id=\"a&amp;b\" ChangeKey=\"k\"/></t:DeclineItem>"));

        let ics = occurrence_ics("id1", "uid1", "Holiday, day", "", "", start, end, true, false, None);
        assert!(ics.contains("DTSTART;VALUE=DATE:20261215"), "{ics}");
        assert!(ics.contains("DTEND;VALUE=DATE:20261216"), "{ics}");
        assert!(ics.contains("SUMMARY:Holiday\\, day"));
    }
}
