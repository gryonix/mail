//! Apple Push Notification service, HTTP/2 with a provider token (ES256).
//!
//! Two kinds of push: an empty background push (`content-available`) that
//! wakes the app so it can fetch, and a visible alert whose text is encrypted
//! for the phone (`notice`). Neither carries mail in the clear.

use std::sync::Mutex;
use std::time::{Duration, Instant};

use base64::engine::general_purpose::URL_SAFE_NO_PAD as B64;
use base64::Engine as _;
use p256::ecdsa::signature::Signer;
use p256::ecdsa::{Signature, SigningKey};
use p256::pkcs8::DecodePrivateKey;

/// The name of the Live Activity's attributes type in the app (`CalendarEventAttributes`).
pub const LIVE_ATTRIBUTES: &str = "CalendarEventAttributes";
/// The attributes type of the island for new mail (`MailIslandAttributes`).
pub const MAIL_ATTRIBUTES: &str = "MailIslandAttributes";

pub fn now_secs() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// Where a push goes: a phone's token for Apple, or the address of a bell.
fn is_bell(address: &str) -> bool {
    address.contains("://")
}

pub struct ApnsConfig {
    pub key: SigningKey,
    pub key_id: String,
    pub team_id: String,
    pub topic: String,
    /// Replaces both Apple hosts; tests point it at a local server.
    pub url_override: Option<String>,
}

pub struct Apns {
    cfg: Option<ApnsConfig>,
    http: reqwest::Client,
    /// For bells, whose address a stranger gives: never into the relay's own network, and no redirects.
    bells: reqwest::Client,
    jwt: Mutex<Option<(String, Instant)>>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Sent,
    /// Apple says this token is dead; the registration should go.
    DeviceGone,
    Failed(String),
}

impl ApnsConfig {
    /// `GMP_APNS_KEY` (path to the .p8), `GMP_APNS_KEY_ID`, `GMP_APNS_TEAM_ID`,
    /// `GMP_APNS_TOPIC` (the app's bundle id). All four or none.
    pub fn from_env() -> Result<Option<Self>, String> {
        let Ok(path) = std::env::var("GMP_APNS_KEY") else { return Ok(None) };
        let var = |k: &str| std::env::var(k).map_err(|_| format!("{k} is required with GMP_APNS_KEY"));
        let pem = std::fs::read_to_string(&path).map_err(|e| format!("{path}: {e}"))?;
        let key = SigningKey::from_pkcs8_pem(&pem).map_err(|e| format!("APNs key: {e}"))?;
        Ok(Some(Self {
            key,
            key_id: var("GMP_APNS_KEY_ID")?,
            team_id: var("GMP_APNS_TEAM_ID")?,
            topic: var("GMP_APNS_TOPIC")?,
            url_override: std::env::var("GMP_APNS_URL").ok(),
        }))
    }
}

impl Apns {
    pub fn new(cfg: Option<ApnsConfig>) -> Self {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(20))
            .build()
            .expect("http client");
        let bells = gryonixmailcore::netpolicy::guard(reqwest::Client::builder())
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(20))
            .build()
            .expect("http client");
        Self { cfg, http, bells, jwt: Mutex::new(None) }
    }

    pub fn is_configured(&self) -> bool {
        self.cfg.is_some()
    }

    /// Apple wants the token refreshed no more often than every 20 minutes and
    /// at least hourly; 40 sits between.
    fn token(&self, cfg: &ApnsConfig) -> String {
        let mut cached = self.jwt.lock().unwrap();
        if let Some((t, at)) = cached.as_ref() {
            if at.elapsed() < Duration::from_secs(40 * 60) {
                return t.clone();
            }
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let header = B64.encode(format!(r#"{{"alg":"ES256","kid":"{}"}}"#, cfg.key_id));
        let claims = B64.encode(format!(r#"{{"iss":"{}","iat":{}}}"#, cfg.team_id, now));
        let signing_input = format!("{header}.{claims}");
        let sig: Signature = cfg.key.sign(signing_input.as_bytes());
        let jwt = format!("{signing_input}.{}", B64.encode(sig.to_bytes()));
        *cached = Some((jwt.clone(), Instant::now()));
        jwt
    }

    /// An empty background push: wake the app so it can fetch. `account_id` is
    /// the app's own random id for the mailbox, so it knows which one to look at.
    pub async fn silent(&self, device_token: &str, sandbox: bool, account_id: &str) -> Outcome {
        let body = serde_json::json!({ "aps": { "content-available": 1 }, "acct": account_id }).to_string();
        if is_bell(device_token) {
            return self.ring(device_token, serde_json::json!({})).await;
        }
        self.send(device_token, sandbox, "background", "5", body).await
    }

    /// Rings the bell of the app's maker, for an app whose Apple key this relay does not hold. The bell
    /// gets what Apple would get, ciphertext or nothing, and adds the phone's address.
    async fn ring(&self, bell: &str, body: serde_json::Value) -> Outcome {
        match self.bells.post(bell).json(&body).send().await {
            Ok(r) if r.status().is_success() => Outcome::Sent,
            // 410: Apple no longer knows the phone. 404: the phone took the bell off, or let it run out.
            Ok(r) if matches!(r.status().as_u16(), 404 | 410) => Outcome::DeviceGone,
            Ok(r) => Outcome::Failed(format!("bell: {}", r.status())),
            Err(e) => Outcome::Failed(format!("bell: {}", e.without_url())),
        }
    }

    /// Letters this device was told of were read elsewhere: the app looks and takes their notices off.
    /// Says no more than that.
    pub async fn read_elsewhere(&self, device_token: &str, sandbox: bool, account_id: &str) -> Outcome {
        if is_bell(device_token) {
            return self.ring(device_token, serde_json::json!({ "read": 1 })).await;
        }
        let body = serde_json::json!({ "aps": { "content-available": 1 }, "acct": account_id, "read": 1 }).to_string();
        self.send(device_token, sandbox, "background", "5", body).await
    }

    /// A visible alert whose real text is `sealed` (see `notice`); the alert
    /// text itself is just "new mail", localized by the phone.
    pub async fn alert(&self, device_token: &str, sandbox: bool, account_id: &str, sealed: &str) -> Outcome {
        if is_bell(device_token) {
            return self.ring(device_token, serde_json::json!({ "gm": sealed })).await;
        }
        let aps = serde_json::json!({
            "alert": { "title-loc-key": "Новая почта" },
            "mutable-content": 1,
            "thread-id": account_id,
            "sound": "default",
        });
        let body = serde_json::json!({ "aps": aps, "acct": account_id, "gm": sealed }).to_string();
        self.send(device_token, sandbox, "alert", "10", body).await
    }

    /// Starts a Live Activity on the phone (push-to-start): the Dynamic Island and the Lock Screen
    /// show the event. `token` is the phone's push-to-start token, not its device token. The
    /// activity turns stale at `stale_at` (the event's start), which the view shows as "now".
    #[allow(clippy::too_many_arguments)]
    pub async fn live_start(
        &self,
        token: &str,
        sandbox: bool,
        attributes_type: &str,
        attributes: serde_json::Value,
        state: serde_json::Value,
        stale_at: i64,
        alert_title: &str,
        alert_body: &str,
        sound: Option<&str>,
    ) -> Outcome {
        // With a sound the island opens wide as it starts; without one it starts small and silent.
        let mut alert = serde_json::json!({ "title": alert_title, "body": alert_body });
        if let Some(s) = sound {
            alert["sound"] = serde_json::json!(s);
        }
        let body = serde_json::json!({
            "aps": {
                "timestamp": now_secs(),
                "event": "start",
                "content-state": state,
                "stale-date": stale_at,
                "attributes-type": attributes_type,
                "attributes": attributes,
                "alert": alert,
                // Since iOS 18 the phone makes the activity's own token only when asked: without it the
                // relay never learns that the island is up and cannot end it.
                "input-push-token": 1,
            }
        })
        .to_string();
        self.send_to(token, sandbox, "liveactivity", "10", body, true).await
    }

    /// Ends a running Live Activity (`token` is that activity's own push token), taking it off the
    /// screen at once.
    pub async fn live_end(&self, token: &str, sandbox: bool, state: serde_json::Value) -> Outcome {
        let now = now_secs();
        let body = serde_json::json!({
            "aps": { "timestamp": now, "event": "end", "content-state": state, "dismissal-date": now }
        })
        .to_string();
        self.send_to(token, sandbox, "liveactivity", "10", body, true).await
    }

    async fn send(&self, device_token: &str, sandbox: bool, push_type: &str, priority: &str, body: String) -> Outcome {
        self.send_to(device_token, sandbox, push_type, priority, body, false).await
    }

    /// `activity`: the push is for a Live Activity, whose topic is the app's with a fixed suffix.
    async fn send_to(&self, device_token: &str, sandbox: bool, push_type: &str, priority: &str, body: String, activity: bool) -> Outcome {
        let Some(cfg) = &self.cfg else { return Outcome::Failed("APNs is not configured".into()) };
        let topic = if activity { format!("{}.push-type.liveactivity", cfg.topic) } else { cfg.topic.clone() };
        let host = cfg.url_override.clone().unwrap_or_else(|| {
            if sandbox { "https://api.sandbox.push.apple.com".into() } else { "https://api.push.apple.com".into() }
        });
        let resp = self
            .http
            .post(format!("{host}/3/device/{device_token}"))
            .header("authorization", format!("bearer {}", self.token(cfg)))
            .header("apns-topic", &topic)
            .header("apns-push-type", push_type)
            .header("apns-priority", priority)
            .header("content-type", "application/json")
            .body(body)
            .send()
            .await;
        match resp {
            Ok(r) if r.status().is_success() => {
                eprintln!("apns: {push_type} sandbox={sandbox} -> {}", r.status());
                Outcome::Sent
            }
            Ok(r) if r.status().as_u16() == 410 => {
                eprintln!("apns: {push_type} sandbox={sandbox} -> 410 (token gone)");
                Outcome::DeviceGone
            }
            Ok(r) => {
                let status = r.status();
                let body = r.text().await.unwrap_or_default();
                eprintln!("apns: {push_type} sandbox={sandbox} -> {status} {body}");
                if body.contains("BadDeviceToken") || body.contains("Unregistered") || body.contains("DeviceTokenNotForTopic") {
                    Outcome::DeviceGone
                } else {
                    Outcome::Failed(format!("{status} {body}"))
                }
            }
            Err(e) => {
                eprintln!("apns: {push_type} sandbox={sandbox} request failed: {e}");
                Outcome::Failed(e.to_string())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Apple takes the token only if its signature fits the key: a made-up key goes the way the real one does,
    /// from its PEM text to a signed token.
    #[test]
    fn the_token_is_signed_with_the_key() {
        use p256::ecdsa::signature::Verifier;
        use p256::pkcs8::EncodePrivateKey;
        let made_up = SigningKey::from_slice(&rand::random::<[u8; 32]>()).unwrap();
        let pem = made_up.to_pkcs8_pem(Default::default()).unwrap();
        let cfg = ApnsConfig {
            key: SigningKey::from_pkcs8_pem(&pem).unwrap(),
            key_id: "KEY".into(),
            team_id: "TEAM".into(),
            topic: "com.example.mail".into(),
            url_override: None,
        };
        let token = Apns::new(None).token(&cfg);
        let (input, sig) = token.rsplit_once('.').unwrap();
        let sig = Signature::from_slice(&B64.decode(sig).unwrap()).unwrap();
        made_up.verifying_key().verify(input.as_bytes(), &sig).unwrap();
    }
}
