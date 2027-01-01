//! What the push server is held to: nobody can send it into its own network. A program of its own, because the
//! switch holds for the whole program.
use gryonixmailcore::{netpolicy, AccountConfig, ConnectionSecurity, MailEngine, MailProtocol};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

#[tokio::test]
async fn a_stranger_cannot_send_the_server_into_its_own_network() {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    let calls = Arc::new(AtomicUsize::new(0));
    let c = calls.clone();
    tokio::spawn(async move { while l.accept().await.is_ok() { c.fetch_add(1, Ordering::SeqCst); } });

    let engine = MailEngine::new(":memory:".into()).unwrap();
    // A name, not a number: it is a name that may point anywhere after it was looked at.
    let imap = AccountConfig { id: "a".into(), email: "me@example.org".into(), login: "me".into(), imap_host: "localhost".into(), imap_port: port, imap_security: ConnectionSecurity::Tls, ..AccountConfig::default() };
    let jmap = AccountConfig { protocol: MailProtocol::Jmap, jmap_url: format!("https://localhost:{port}/x"), ..imap.clone() };

    // Without the switch both arrive: the test would notice a connection.
    for a in [&imap, &jmap] { assert!(engine.verify_account(a.clone(), "pw".into()).await.is_err()); }
    let before = calls.load(Ordering::SeqCst);
    assert!(before >= 2, "{before}");

    netpolicy::only_public();
    for a in [&imap, &jmap] {
        let e = engine.verify_account(a.clone(), "pw".into()).await.unwrap_err();
        println!("{e}");
    }
    // What a mail server names itself, and where a redirect leads.
    let bell = netpolicy::guard(reqwest::Client::builder()).build().unwrap();
    assert!(bell.post(format!("https://localhost:{port}/bell")).send().await.is_err());
    for bad in ["https://127.0.0.1/x", "https://[::1]/x", "http://nas.local/x", "https://0x7f.1/x", "http://10.0.0.1/x"] {
        assert!(!netpolicy::address_is_safe(bad.into()), "{bad}");
    }
    assert!(netpolicy::address_is_safe("https://mail.example.org/x".into()));
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    assert_eq!(calls.load(Ordering::SeqCst), before);
}
