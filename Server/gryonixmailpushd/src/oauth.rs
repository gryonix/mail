//! Mailboxes signed in with Microsoft: the relay holds the phone's refresh token (inside the
//! same sealed, encrypted-at-rest registration as a password would be) and the app's client
//! id, and trades them for short-lived access tokens itself.
//!
//! The relay asks for the narrowest rights it needs — reading mail — not the ones the app
//! was given, and it talks only to Microsoft's own hosts, whatever a registration says.

use std::time::Duration;

use serde_json::Value;

/// What a registration says about a Microsoft sign-in.
#[derive(Debug, Clone, PartialEq)]
pub struct Tokens {
    /// `microsoft` (Outlook.com over IMAP) or `microsoftGraph` (Microsoft 365).
    pub provider: String,
    pub client_id: String,
    pub refresh: String,
}

pub fn parse(secret_json: &str) -> Option<Tokens> {
    let doc: Value = serde_json::from_str(secret_json).ok()?;
    let o = doc.get("oauth").filter(|o| o.is_object())?;
    let text = |k: &str| o[k].as_str().unwrap_or("").to_string();
    let t = Tokens { provider: text("provider"), client_id: text("client_id"), refresh: text("refresh_token") };
    valid(&t).then_some(t)
}

/// Only the two Microsoft sign-ins, a client id that looks like one (a GUID) and a token of sane size.
pub fn valid(t: &Tokens) -> bool {
    let guid = t.client_id.len() == 36
        && t.client_id.chars().enumerate().all(|(i, c)| if [8, 13, 18, 23].contains(&i) { c == '-' } else { c.is_ascii_hexdigit() });
    matches!(t.provider.as_str(), "microsoft" | "microsoftGraph") && guid && !t.refresh.is_empty() && t.refresh.len() < 16 * 1024
}

/// The same registration with a newer refresh token written into it.
pub fn with_refresh(secret_json: &str, refresh: &str) -> Option<String> {
    let mut doc: Value = serde_json::from_str(secret_json).ok()?;
    doc.get_mut("oauth")?["refresh_token"] = Value::String(refresh.to_string());
    Some(doc.to_string())
}

/// The reading rights, and no others, for this sign-in — what is asked first.
fn scope(provider: &str) -> &'static str {
    if provider == "microsoftGraph" {
        "https://graph.microsoft.com/Mail.Read offline_access"
    } else {
        "https://outlook.office.com/IMAP.AccessAsUser.All offline_access"
    }
}

/// The rights the app itself asked for. Microsoft answers a request for other rights than the
/// ones consented to with a refusal, so this is the second try.
fn app_scope(provider: &str) -> &'static str {
    if provider == "microsoftGraph" {
        "https://graph.microsoft.com/Mail.ReadWrite https://graph.microsoft.com/Mail.Send offline_access"
    } else {
        "https://outlook.office.com/IMAP.AccessAsUser.All https://outlook.office.com/SMTP.Send offline_access"
    }
}

fn token_url() -> String {
    // Only a test sets this; the relay's own environment is its operator's.
    std::env::var("GM_OAUTH_TOKEN_URL")
        .unwrap_or_else(|_| "https://login.microsoftonline.com/common/oauth2/v2.0/token".to_string())
}

fn encode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

pub fn request_body(t: &Tokens) -> String {
    body_with(t, scope(&t.provider))
}

fn body_with(t: &Tokens, scope: &str) -> String {
    format!(
        "client_id={}&grant_type=refresh_token&refresh_token={}&scope={}",
        encode(&t.client_id),
        encode(&t.refresh),
        encode(scope)
    )
}

pub struct Fresh {
    pub access: String,
    /// Microsoft sends a new refresh token with most answers.
    pub refresh: Option<String>,
    pub expires_in: u64,
}

pub enum Failure {
    /// Microsoft says the token is no good any more (revoked, expired, password changed): stop.
    Refused(String),
    /// Anything else: try again later.
    Temporary(String),
}

pub async fn refresh(http: &reqwest::Client, t: &Tokens) -> Result<Fresh, Failure> {
    match refresh_with(http, t, request_body(t)).await {
        // Reading rights alone were refused: ask for the rights the app was given.
        Err(Failure::Refused(first)) => refresh_with(http, t, body_with(t, app_scope(&t.provider)))
            .await
            .map_err(|e| match e {
                Failure::Refused(second) => Failure::Refused(format!("{first}; then {second}")),
                other => other,
            }),
        other => other,
    }
}

async fn refresh_with(http: &reqwest::Client, t: &Tokens, body: String) -> Result<Fresh, Failure> {
    let resp = http
        .post(token_url())
        .header("content-type", "application/x-www-form-urlencoded")
        .timeout(Duration::from_secs(30))
        .body(body)
        .send()
        .await
        .map_err(|e| Failure::Temporary(e.to_string()))?;
    let status = resp.status();
    let doc: Value = resp.json().await.unwrap_or_default();
    if status.is_success() {
        let access = doc["access_token"].as_str().unwrap_or("").to_string();
        if access.is_empty() {
            return Err(Failure::Temporary("no access token in the answer".into()));
        }
        return Ok(Fresh {
            access,
            refresh: doc["refresh_token"].as_str().filter(|r| !r.is_empty()).map(str::to_string),
            expires_in: doc["expires_in"].as_u64().unwrap_or(3000),
        });
    }
    let error = doc["error"].as_str().unwrap_or("").to_string();
    let detail = doc["error_description"].as_str().unwrap_or("").lines().next().unwrap_or("").to_string();
    let text = if detail.is_empty() { format!("{status} {error}") } else { format!("{status} {error}: {detail}") };
    // `invalid_grant`: the refresh token is dead. `invalid_client` and friends: this client id cannot be used.
    if status.is_client_error() && matches!(error.as_str(), "invalid_grant" | "invalid_client" | "unauthorized_client") {
        Err(Failure::Refused(text))
    } else {
        Err(Failure::Temporary(text))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const GUID: &str = "12345678-1234-1234-1234-123456789abc";

    fn doc(provider: &str, client: &str, refresh: &str) -> String {
        serde_json::json!({ "oauth": { "provider": provider, "client_id": client, "refresh_token": refresh } }).to_string()
    }

    #[test]
    fn a_registration_names_its_sign_in() {
        let t = parse(&doc("microsoftGraph", GUID, "r-token")).unwrap();
        assert_eq!(t.provider, "microsoftGraph");
        assert_eq!(t.refresh, "r-token");
        assert!(parse("{\"password\":\"x\"}").is_none());
    }

    #[test]
    fn only_microsoft_and_a_guid_client_id_pass() {
        assert!(parse(&doc("google", GUID, "r")).is_none());
        assert!(parse(&doc("microsoft", "not-a-guid", "r")).is_none());
        assert!(parse(&doc("microsoft", GUID, "")).is_none());
        assert!(parse(&doc("microsoft", GUID, "r")).is_some());
    }

    #[test]
    fn the_request_is_encoded_and_asks_only_for_reading() {
        let t = Tokens { provider: "microsoftGraph".into(), client_id: GUID.into(), refresh: "a+b/c=".into() };
        let body = request_body(&t);
        assert!(body.contains("refresh_token=a%2Bb%2Fc%3D"), "{body}");
        assert!(body.contains("Mail.Read%20offline_access"), "{body}");
        assert!(!body.contains("Mail.Send") && !body.contains("ReadWrite"));
        let imap = request_body(&Tokens { provider: "microsoft".into(), ..t });
        assert!(imap.contains("IMAP.AccessAsUser.All") && !imap.contains("SMTP.Send"));
    }

    #[test]
    fn a_newer_refresh_token_replaces_the_old_one_and_nothing_else() {
        let d = doc("microsoft", GUID, "old");
        let n = with_refresh(&d, "new").unwrap();
        let t = parse(&n).unwrap();
        assert_eq!(t.refresh, "new");
        assert_eq!(t.client_id, GUID);
    }
}
