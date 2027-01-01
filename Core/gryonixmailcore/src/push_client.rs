//! The device side of the optional push relay.
//!
//! **What this is for, and what it costs.** With no relay, mail arrives by
//! fetching on a schedule (like Apple's own Mail for most providers). A relay
//! makes it instant: it logs into the mailbox, waits on IDLE (or the JMAP
//! event stream), and sends the phone a silent push through Apple. That
//! requires handing the relay the mailbox's password. The app says so, in
//! plain words, before this is ever called; the secret travels inside a
//! hybrid post-quantum sealed box (`sealed`) under TLS, and is stored
//! encrypted on the relay. The relay still has to read it to use it.

use serde_json::json;

use crate::error::MailError;
use crate::model::{AccountConfig, MailProtocol};
use crate::sealed::{self, PublicKeys};

/// Bound into every sealed registration, so a box made for one purpose cannot
/// be replayed as another.
pub const REGISTER_AAD: &[u8] = b"gryonixmail-register-v1";

/// Bound into every sealed list of events for the Dynamic Island.
pub const LIVE_AAD: &[u8] = b"gryonixmail-live-v1";

/// Tell the relay about the events to show on the Dynamic Island (`live/sync`), the token of an
/// activity (`live/token`) or to forget the phone (`live/clear`). `payload_json` is the plaintext the
/// relay opens; it travels in the same hybrid sealed box as a registration.
pub async fn live_post(server_url: &str, what: &str, payload_json: &str) -> Result<(), MailError> {
    if !matches!(what, "sync" | "token" | "clear") {
        return Err(MailError::Protocol { message: "unknown request".into() });
    }
    serde_json::from_str::<serde_json::Value>(payload_json).map_err(MailError::protocol)?;
    let http = client()?;
    let root = base(server_url)?;
    let key_resp = http.get(format!("{root}/v1/key")).send().await.map_err(MailError::network)?;
    check(key_resp.status(), "server key")?;
    let doc: serde_json::Value = key_resp.json().await.map_err(MailError::protocol)?;
    let key = doc
        .get("key")
        .and_then(|k| k.as_str())
        .ok_or_else(|| MailError::Protocol { message: "the server sent no key".into() })?;
    let public = PublicKeys::decode(key).map_err(|e| MailError::Protocol { message: e.to_string() })?;
    let sealed = sealed::seal(&public, payload_json.as_bytes(), LIVE_AAD).map_err(|e| MailError::Protocol { message: e.to_string() })?;
    let resp = http
        .post(format!("{root}/v1/live/{what}"))
        .json(&json!({ "sealed": hex::encode(sealed) }))
        .send()
        .await
        .map_err(MailError::network)?;
    check(resp.status(), "events")
}

/// The key a password is sealed to is read from this very address: unencrypted, anybody on the way could put
/// their own there.
fn base(server_url: &str) -> Result<String, MailError> {
    let root = server_url.trim().trim_end_matches('/').to_string();
    crate::netpolicy::check(&root)?;
    Ok(root)
}

fn client() -> Result<reqwest::Client, MailError> {
    reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(15))
        .timeout(std::time::Duration::from_secs(30))
        .user_agent("gryonixMail")
        .build()
        .map_err(MailError::network)
}

fn check(status: reqwest::StatusCode, what: &str) -> Result<(), MailError> {
    if status.is_success() {
        Ok(())
    } else if status.is_server_error() {
        Err(MailError::Network { message: format!("{what}: {status}") })
    } else {
        Err(MailError::Protocol { message: format!("{what}: {status}") })
    }
}

/// What a push may say about the mail. Every step up tells the relay (and, for
/// the encrypted steps, only the relay and the phone) more.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Detail {
    /// A silent push that only says "look now". The phone fetches the mail
    /// itself and shows the notification itself; nothing about the mail passes
    /// through the relay or Apple.
    Wake,
    /// "New mail in this mailbox", and how many.
    Fact,
    /// Who it is from and the subject.
    Sender,
    /// And the start of the text.
    Full,
}

impl Detail {
    pub fn as_str(self) -> &'static str {
        match self {
            Detail::Wake => "wake",
            Detail::Fact => "fact",
            Detail::Sender => "sender",
            Detail::Full => "full",
        }
    }

    pub fn parse(text: &str) -> Option<Self> {
        Some(match text {
            "wake" => Detail::Wake,
            "fact" => Detail::Fact,
            "sender" => Detail::Sender,
            "full" => Detail::Full,
            _ => return None,
        })
    }
}

/// The plaintext of a registration — everything the relay needs to log in.
/// `key_hex` is the 32-byte key the relay encrypts each notification with and
/// the phone's notification extension decrypts with; it is not needed (and
/// not sent) for `Wake`.
pub fn registration_payload(
    config: &AccountConfig,
    password: &str,
    device_token: &str,
    sandbox: bool,
    detail: Detail,
    key_hex: &str,
) -> serde_json::Value {
    json!({
        "v": 2,
        "detail": detail.as_str(),
        // This app understands a silent push that says "something was read elsewhere".
        "reads": true,
        "push_key": if detail == Detail::Wake { "" } else { key_hex },
        "device_token": device_token,
        "sandbox": sandbox,
        "account": {
            "id": config.id,
            "protocol": config.protocol.as_str(),
            "email": config.email,
            "login": config.login,
            "imap_host": config.imap_host,
            "imap_port": config.imap_port,
            "jmap_url": config.jmap_url,
        },
        "password": password,
    })
}

/// Register one mailbox. Returns the token that later removes it.
/// `bell`: where the relay is to ring instead of asking Apple itself, for an app whose Apple key it
/// does not hold (the App Store edition); empty when it holds one.
#[allow(clippy::too_many_arguments)]
pub async fn register(
    server_url: &str,
    config: &AccountConfig,
    password: &str,
    device_token: &str,
    sandbox: bool,
    detail: Detail,
    key_hex: &str,
    bell: &str,
) -> Result<String, MailError> {
    register_with(server_url, config, password, device_token, sandbox, detail, key_hex, None, bell).await
}

/// Register a mailbox signed in with Microsoft. There is no password: the relay is given the
/// refresh token and the app's client id (`oauth_json`: `provider`, `client_id`, `refresh_token`),
/// inside the same sealed box, and trades them for access tokens itself, for reading only.
#[allow(clippy::too_many_arguments)]
pub async fn register_oauth(
    server_url: &str,
    config: &AccountConfig,
    device_token: &str,
    sandbox: bool,
    detail: Detail,
    key_hex: &str,
    oauth_json: &str,
    bell: &str,
) -> Result<String, MailError> {
    let oauth: serde_json::Value = serde_json::from_str(oauth_json).map_err(MailError::protocol)?;
    let provider = oauth["provider"].as_str().unwrap_or("");
    if !matches!(provider, "microsoft" | "microsoftGraph")
        || oauth["client_id"].as_str().unwrap_or("").is_empty()
        || oauth["refresh_token"].as_str().unwrap_or("").is_empty()
    {
        return Err(MailError::Protocol { message: "only a Microsoft sign-in can use push".into() });
    }
    register_with(server_url, config, "", device_token, sandbox, detail, key_hex, Some(oauth), bell).await
}

#[allow(clippy::too_many_arguments)]
async fn register_with(
    server_url: &str,
    config: &AccountConfig,
    password: &str,
    device_token: &str,
    sandbox: bool,
    detail: Detail,
    key_hex: &str,
    oauth: Option<serde_json::Value>,
    bell: &str,
) -> Result<String, MailError> {
    if detail != Detail::Wake && !(key_hex.len() == 64 && key_hex.chars().all(|c| c.is_ascii_hexdigit())) {
        return Err(MailError::Protocol { message: "the notification key must be 32 bytes".into() });
    }
    if crate::auth::oauth_token(password).is_some() {
        // An access token lasts an hour; only a refresh token (`register_oauth`) can keep the relay signed in.
        return Err(MailError::Protocol { message: "a mailbox signed in with Google or Microsoft needs its refresh token to use push".into() });
    }
    if oauth.is_none() && matches!(config.protocol, MailProtocol::Graph | MailProtocol::Ews) {
        return Err(MailError::Protocol { message: "an Exchange mailbox cannot use push; it is fetched".into() });
    }
    if config.protocol == MailProtocol::Ews {
        return Err(MailError::Protocol { message: "an Exchange (EWS) mailbox cannot use push; it is fetched".into() });
    }
    if oauth.is_none() && config.protocol == MailProtocol::Imap && config.imap_host.is_empty() {
        return Err(MailError::Protocol { message: "the mailbox has no server address".into() });
    }
    let http = client()?;
    let root = base(server_url)?;

    let key_resp = http.get(format!("{root}/v1/key")).send().await.map_err(MailError::network)?;
    check(key_resp.status(), "server key")?;
    let doc: serde_json::Value = key_resp.json().await.map_err(MailError::protocol)?;
    let key = doc
        .get("key")
        .and_then(|k| k.as_str())
        .ok_or_else(|| MailError::Protocol { message: "the server sent no key".into() })?;
    let public = PublicKeys::decode(key).map_err(|e| MailError::Protocol { message: e.to_string() })?;

    let mut payload = registration_payload(config, password, device_token, sandbox, detail, key_hex);
    if let Some(oauth) = oauth {
        payload["oauth"] = oauth;
    }
    if !bell.is_empty() {
        payload["bell"] = json!(bell);
    }
    let sealed = sealed::seal(&public, payload.to_string().as_bytes(), REGISTER_AAD)
        .map_err(|e| MailError::Protocol { message: e.to_string() })?;

    let resp = http
        .post(format!("{root}/v1/register"))
        .json(&json!({ "sealed": hex::encode(sealed) }))
        .send()
        .await
        .map_err(MailError::network)?;
    let status = resp.status();
    if !status.is_success() {
        // The relay says why in `{"error": "..."}`: show it, a bare "400" tells no one anything.
        let why = resp
            .json::<serde_json::Value>()
            .await
            .ok()
            .and_then(|d| d["error"].as_str().map(str::to_string))
            .unwrap_or_default();
        let message = if why.is_empty() { format!("registration: {status}") } else { format!("registration: {status}: {why}") };
        return Err(if status.is_server_error() { MailError::Network { message } } else { MailError::Protocol { message } });
    }
    let out: serde_json::Value = resp.json().await.map_err(MailError::protocol)?;
    out.get("manage_token")
        .and_then(|t| t.as_str())
        .map(str::to_string)
        .ok_or_else(|| MailError::Protocol { message: "the server returned no token".into() })
}

/// Take a mailbox off the relay. The relay forgets the password at once.
pub async fn unregister(
    server_url: &str,
    account_id: &str,
    device_token: &str,
    manage_token: &str,
) -> Result<(), MailError> {
    let resp = client()?
        .post(format!("{}/v1/unregister", base(server_url)?))
        .json(&json!({
            "account_id": account_id,
            "device_token": device_token,
            "manage_token": manage_token,
        }))
        .send()
        .await
        .map_err(MailError::network)?;
    check(resp.status(), "removal from the server")
}
