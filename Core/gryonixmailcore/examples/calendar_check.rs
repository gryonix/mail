//! Try an account's calendar the way the app's "Use as calendar" switch does, from a terminal.
//! The password comes from the `GM_PASSWORD` environment variable and is never printed.
//!
//!     read -rs GM_PASSWORD && export GM_PASSWORD && GRYONIXMAIL_DEBUG_EWS=1 \
//!       cargo run --example calendar_check -- me@student.example.de mail.example.de shortname

use gryonixmailcore::{AccountConfig, MailEngine};

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 4 {
        eprintln!("usage: calendar_check <email> <imap host> <login> [calendar server]");
        std::process::exit(2);
    }
    let password = std::env::var("GM_PASSWORD").expect("set GM_PASSWORD");
    let config = AccountConfig {
        id: "check".into(),
        email: args[1].clone(),
        imap_host: args[2].clone(),
        imap_port: 993,
        smtp_host: args[2].clone(),
        smtp_port: 587,
        login: args[3].clone(),
        calendar_login: args[3].clone(),
        calendar_server: args.get(4).cloned().unwrap_or_default(),
        use_calendar: true,
        ..Default::default()
    };
    let engine = MailEngine::new(":memory:".into()).unwrap();
    match engine.calendar_verify(config, password).await {
        Ok(list) => {
            println!("OK: {} calendar(s)", list.len());
            for c in list {
                println!("  - {}", c.name);
            }
        }
        Err(e) => println!("FAILED: {e}"),
    }
}
