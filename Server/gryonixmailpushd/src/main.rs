use std::path::PathBuf;
use std::sync::Arc;

use gryonixmailpushd::apns::{Apns, ApnsConfig};
use gryonixmailpushd::db::Db;
use gryonixmailpushd::keys;
use gryonixmailpushd::server::{router, AppState, Settings};
use gryonixmailpushd::watch::Watchers;

#[tokio::main]
async fn main() {
    if let Err(e) = run().await {
        eprintln!("gryonixmailpushd: {e}");
        std::process::exit(1);
    }
}

async fn run() -> Result<(), String> {
    let dir = PathBuf::from(std::env::var("GMP_DATA_DIR").unwrap_or_else(|_| "/var/lib/gryonixmailpushd".into()));
    let listen = std::env::var("GMP_LISTEN").unwrap_or_else(|_| "127.0.0.1:8480".into());
    let allow_private = std::env::var("GMP_ALLOW_PRIVATE").is_ok_and(|v| v == "1");
    if !allow_private {
        gryonixmailcore::netpolicy::only_public();
    }
    let keys = keys::load_or_create(&dir).map_err(|e| format!("keys: {e}"))?;
    println!("public key: {}", keys.public.encode());

    let db = Arc::new(Db::open(dir.join("relay.sqlite").to_str().unwrap(), keys.master).map_err(|e| e.to_string())?);
    let apns = Arc::new(Apns::new(ApnsConfig::from_env()?));
    if !apns.is_configured() {
        eprintln!("warning: GMP_APNS_KEY is not set — registrations are accepted but no push can be sent");
    }
    let watchers = Watchers::new(db.clone(), apns.clone());
    gryonixmailpushd::live::spawn(db.clone(), apns);
    for reg in db.all() {
        watchers.start(reg);
    }

    let number = |k: &str, d: usize| std::env::var(k).ok().and_then(|v| v.parse().ok()).unwrap_or(d);
    let state = Arc::new(AppState {
        db,
        keys,
        watchers,
        settings: Settings {
            max_registrations: number("GMP_MAX_REGISTRATIONS", 1000),
            max_per_device: number("GMP_MAX_PER_DEVICE", 8),
            skip_verify: false,
            allow_private,
        },
    });

    let listener = tokio::net::TcpListener::bind(&listen).await.map_err(|e| format!("{listen}: {e}"))?;
    println!("listening on {listen} (put TLS in front of it)");
    axum::serve(listener, router(state))
        .with_graceful_shutdown(async { let _ = tokio::signal::ctrl_c().await; })
        .await
        .map_err(|e| e.to_string())
}
