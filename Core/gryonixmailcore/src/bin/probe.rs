//! A live check against a real server, because a mocked IMAP server mostly
//! tests the mock. Nothing here is used by the app.
//!
//!   cargo run --bin probe -- me@example.org 'app-password' [imap-host]
//!
//! Prints the folder list and the newest few messages of the inbox, then times
//! a second read to show the connection pool doing its job, then parks on IDLE
//! for half a minute so that live updates can be checked against a real
//! server: send yourself something while it waits.

use std::env;

use gryonixmailcore::{suggest_settings, AccountConfig, MailEngine};

#[tokio::main]
async fn main() {
    let mut args = env::args().skip(1);
    let (Some(email), Some(password)) = (args.next(), args.next()) else {
        eprintln!("usage: probe <email> <password> [imap-host]");
        std::process::exit(2);
    };
    let host_override = args.next();

    let s = suggest_settings(email.clone());
    let config = AccountConfig {
        id: "probe".to_string(),
        email: email.clone(),
        display_name: "probe".to_string(),
        imap_host: host_override.unwrap_or(s.imap_host),
        imap_port: s.imap_port,
        smtp_host: s.smtp_host,
        smtp_port: s.smtp_port,
        login: email,
        protocol: gryonixmailcore::MailProtocol::Imap,
        jmap_url: String::new(),
        ..Default::default()
    };
    println!("imap {}:{}", config.imap_host, config.imap_port);

    let engine = MailEngine::new(":memory:".to_string()).expect("open store");
    if let Err(e) = engine.add_account(config.clone(), password).await {
        eprintln!("не подключились: {e}");
        std::process::exit(1);
    }

    let boxes = engine.sync_mailboxes(config.id.clone()).await.expect("list");
    println!("\nпапки ({}):", boxes.len());
    for b in &boxes {
        println!("  {:<10} {}", format!("{:?}", b.role), b.name);
    }

    let inbox = boxes
        .iter()
        .find(|b| b.role == gryonixmailcore::MailboxRole::Inbox)
        .map(|b| b.name.clone())
        .unwrap_or_else(|| "INBOX".to_string());

    let synced = engine
        .sync_messages(config.id.clone(), inbox.clone(), 20)
        .await
        .expect("sync");
    println!("\nсинхронизировано писем: {synced}");

    let headers = engine
        .cached_messages(config.id.clone(), inbox.clone(), 10, 0, gryonixmailcore::MessageSort::DateNewest)
        .expect("cache");
    for h in &headers {
        println!(
            "  [{}] {:<28} {}",
            if h.seen { " " } else { "•" },
            truncate(&if h.from_name.is_empty() { h.from_addr.clone() } else { h.from_name.clone() }, 28),
            truncate(&h.subject, 60)
        );
    }

    if let Some(first) = headers.first() {
        let body = engine
            .message_body(config.id.clone(), inbox.clone(), first.uid)
            .await
            .expect("body");
        println!(
            "\nтело первого письма: html={} text={} вложений={}",
            body.html.as_ref().map(|h| h.len()).unwrap_or(0),
            body.text.as_ref().map(|t| t.len()).unwrap_or(0),
            body.attachments.len()
        );
        for a in &body.attachments {
            let bytes = engine
                .attachment_data(config.id.clone(), inbox.clone(), first.uid, a.index)
                .await
                .map(|b| b.len())
                .unwrap_or(0);
            println!("  вложение {}: {} ({} байт)", a.index, a.filename, bytes);
        }
    }

    // The first sync paid for a TCP handshake, TLS and a LOGIN. This one
    // should not: it borrows the session the first one gave back.
    let started = std::time::Instant::now();
    engine
        .sync_messages(config.id.clone(), inbox.clone(), 20)
        .await
        .expect("second sync");
    println!("\nповторная синхронизация из пула: {:?}", started.elapsed());

    println!("\nждём событий на сервере 30 секунд (пришлите себе письмо)…");
    match engine.watch_mailbox(config.id, inbox, 30).await {
        Ok(true) => println!("сервер сообщил об изменении"),
        Ok(false) => println!("за 30 секунд ничего не произошло"),
        Err(e) => println!("IDLE не сработал: {e}"),
    }
}

fn truncate(s: &str, n: usize) -> String {
    if s.chars().count() <= n {
        return s.to_string();
    }
    s.chars().take(n.saturating_sub(1)).collect::<String>() + "…"
}
