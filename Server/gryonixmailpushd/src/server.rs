//! The HTTP side: publish the key, accept sealed registrations, remove them.

use std::net::IpAddr;
use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use gryonixmailcore::sealed;
use rand::RngCore;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::db::{Db, Registration};
use crate::keys::Keys;
use crate::watch::{parse_account, Watchers};

pub struct Settings {
    pub max_registrations: usize,
    pub max_per_device: usize,
    /// Test-only: do not log in to the mailbox when registering.
    pub skip_verify: bool,
    /// Self-hosted-on-a-LAN setups may need mail servers on private addresses.
    pub allow_private: bool,
}

pub struct AppState {
    pub db: Arc<Db>,
    pub keys: Keys,
    pub watchers: Arc<Watchers>,
    pub settings: Settings,
}

pub fn router(state: Arc<AppState>) -> Router {
    Router::new()
        .route("/v1/key", get(key))
        .route("/v1/register", post(register))
        .route("/v1/unregister", post(unregister))
        .route("/v1/status", get(status))
        .route("/v1/live/sync", post(crate::live::sync))
        .route("/v1/live/token", post(crate::live::token))
        .route("/v1/live/clear", post(crate::live::clear))
        .with_state(state)
}

type Reply = (StatusCode, Json<Value>);

fn fail(code: StatusCode, message: &str) -> Reply {
    (code, Json(json!({ "error": message })))
}

async fn key(State(s): State<Arc<AppState>>) -> Json<Value> {
    Json(json!({ "key": s.keys.public.encode(), "push": true }))
}

async fn status(State(s): State<Arc<AppState>>) -> Json<Value> {
    Json(json!({ "ok": true, "registrations": s.db.count(), "watching": s.watchers.running() }))
}

#[derive(Deserialize)]
struct RegisterBody {
    sealed: String,
}

fn blocked(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => v.is_loopback() || v.is_private() || v.is_link_local() || v.is_unspecified() || v.is_broadcast(),
        IpAddr::V6(v) => {
            v.is_loopback() || v.is_unspecified() || (v.segments()[0] & 0xfe00) == 0xfc00 || (v.segments()[0] & 0xffc0) == 0xfe80
        }
    }
}

/// The relay logs in to whatever host a client names, so a client must not be
/// able to point it at the relay's own network.
async fn host_allowed(host: &str, port: u16, allow_private: bool) -> bool {
    if allow_private {
        return true;
    }
    match tokio::net::lookup_host((host, port)).await {
        Ok(addrs) => {
            let addrs: Vec<_> = addrs.collect();
            !addrs.is_empty() && addrs.iter().all(|a| !blocked(a.ip()))
        }
        Err(_) => false,
    }
}

fn host_of(url: &str) -> String {
    let rest = url.split("://").nth(1).unwrap_or(url);
    let host = rest.split(['/', '?']).next().unwrap_or("");
    host.rsplit('@').next().unwrap_or("").split(':').next().unwrap_or("").to_string()
}

async fn register(State(s): State<Arc<AppState>>, Json(body): Json<RegisterBody>) -> Result<Reply, Reply> {
    let sealed_bytes = hex::decode(&body.sealed).map_err(|_| fail(StatusCode::BAD_REQUEST, "malformed"))?;
    let plain = sealed::open(&s.keys.secret, &sealed_bytes, gryonixmailcore::push_client::REGISTER_AAD)
        .map_err(|_| fail(StatusCode::BAD_REQUEST, "could not open the registration"))?;
    let secret_json = String::from_utf8(plain).map_err(|_| fail(StatusCode::BAD_REQUEST, "malformed"))?;
    let doc: Value = serde_json::from_str(&secret_json).map_err(|_| fail(StatusCode::BAD_REQUEST, "malformed"))?;

    let device_token = doc["device_token"].as_str().unwrap_or("").to_string();
    let account_id = doc["account"]["id"].as_str().unwrap_or("").to_string();
    if device_token.len() < 32 || !device_token.chars().all(|c| c.is_ascii_hexdigit()) || account_id.is_empty() {
        return Err(fail(StatusCode::BAD_REQUEST, "bad device token or account"));
    }
    // Anything above the silent wake needs the key the notices are sealed with.
    let detail = doc["detail"].as_str().unwrap_or("wake");
    match detail {
        "wake" => {}
        "fact" | "sender" | "full" => {
            if crate::notice::parse_key(doc["push_key"].as_str().unwrap_or("")).is_none() {
                return Err(fail(StatusCode::BAD_REQUEST, "this detail level needs a 32-byte notification key"));
            }
        }
        _ => return Err(fail(StatusCode::BAD_REQUEST, "unknown detail level")),
    }
    if s.db.count() >= s.settings.max_registrations || s.db.count_for_device(&device_token) >= s.settings.max_per_device {
        return Err(fail(StatusCode::TOO_MANY_REQUESTS, "registration limit reached"));
    }

    // The bell is somebody else's host, so it must not be one of this relay's own network.
    if doc.get("bell").is_some() {
        let bell = crate::watch::bell_of(&doc).ok_or_else(|| fail(StatusCode::BAD_REQUEST, "that bell address is not valid"))?;
        if !host_allowed(&host_of(bell), 443, s.settings.allow_private).await {
            return Err(fail(StatusCode::BAD_REQUEST, "that bell address is not allowed"));
        }
    }

    let mut reg = Registration {
        id: String::new(),
        account_id: account_id.clone(),
        device_token: device_token.clone(),
        sandbox: doc["sandbox"].as_bool().unwrap_or(false),
        secret_json,
    };
    let oauth = crate::oauth::parse(&reg.secret_json);
    if doc.get("oauth").is_some_and(|o| !o.is_null()) && oauth.is_none() {
        return Err(fail(StatusCode::BAD_REQUEST, "the Microsoft sign-in data is not valid"));
    }

    if let Some(tokens) = &oauth {
        // A Microsoft sign-in: the relay talks to Microsoft's own servers only (see `watch`), so there
        // is no mail server address to check. Trading the token proves it, and the client id, work.
        if !s.settings.skip_verify {
            let http = reqwest::Client::builder()
                .connect_timeout(std::time::Duration::from_secs(15))
                .build()
                .map_err(|_| fail(StatusCode::INTERNAL_SERVER_ERROR, "internal"))?;
            if let Err(e) = crate::oauth::refresh(&http, tokens).await {
                let why = match e {
                    crate::oauth::Failure::Refused(w) | crate::oauth::Failure::Temporary(w) => w,
                };
                return Err(fail(StatusCode::BAD_REQUEST, &format!("Microsoft did not accept the sign-in: {why}")));
            }
        }
    } else {
        let (config, password) = parse_account(&reg).ok_or_else(|| fail(StatusCode::BAD_REQUEST, "malformed"))?;

        let target = match config.protocol {
            gryonixmailcore::MailProtocol::Jmap => (host_of(&config.jmap_url), 443),
            gryonixmailcore::MailProtocol::Imap => (config.imap_host.clone(), config.imap_port),
            // Exchange has no push through the relay; the app fetches those.
            gryonixmailcore::MailProtocol::Graph | gryonixmailcore::MailProtocol::Ews => {
                return Err(fail(StatusCode::BAD_REQUEST, "an Exchange mailbox cannot use push"));
            }
        };
        if target.0.is_empty() || !host_allowed(&target.0, target.1, s.settings.allow_private).await {
            return Err(fail(StatusCode::BAD_REQUEST, "that mail server address is not allowed"));
        }

        if !s.settings.skip_verify {
            let engine = gryonixmailcore::MailEngine::new(":memory:".into())
                .map_err(|_| fail(StatusCode::INTERNAL_SERVER_ERROR, "internal"))?;
            engine
                .verify_account(config, password)
                .await
                .map_err(|e| fail(StatusCode::BAD_REQUEST, &format!("the mailbox refused the login: {e}")))?;
        }
    }

    let mut token = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut token);
    let manage_token = hex::encode(token);
    let id = s.db.put(&reg, &manage_token);
    reg.id = id;
    if !s.settings.skip_verify {
        s.watchers.start(reg);
    }
    Ok((StatusCode::OK, Json(json!({ "manage_token": manage_token }))))
}

#[derive(Deserialize)]
struct UnregisterBody {
    account_id: String,
    device_token: String,
    manage_token: String,
}

async fn unregister(State(s): State<Arc<AppState>>, Json(b): Json<UnregisterBody>) -> Reply {
    match s.db.remove_with_token(&b.device_token, &b.account_id, &b.manage_token) {
        Some(id) => {
            s.watchers.stop(&id);
            (StatusCode::NO_CONTENT, Json(json!({})))
        }
        None => fail(StatusCode::NOT_FOUND, "no such registration"),
    }
}
