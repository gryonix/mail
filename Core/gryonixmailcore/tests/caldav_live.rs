//! The calendar management and sharing calls against a real CalDAV server (Nextcloud in docker).
//! Ignored unless `GM_CALDAV_URL`, `GM_CALDAV_USER`, `GM_CALDAV_PASS` and `GM_CALDAV_SHARE_WITH` are set:
//!
//!   GM_CALDAV_URL=http://localhost:8080/remote.php/dav GM_CALDAV_USER=admin GM_CALDAV_PASS=... \
//!   GM_CALDAV_SHARE_WITH=bob cargo test --test caldav_live -- --ignored --nocapture

use gryonixmailcore::{AccountConfig, MailEngine};

fn env(k: &str) -> Option<String> {
    std::env::var(k).ok().filter(|v| !v.is_empty())
}

#[tokio::test]
#[ignore]
async fn a_calendar_is_made_shared_published_renamed_and_deleted_on_a_real_server() {
    let (Some(url), Some(user), Some(pass), Some(with)) =
        (env("GM_CALDAV_URL"), env("GM_CALDAV_USER"), env("GM_CALDAV_PASS"), env("GM_CALDAV_SHARE_WITH"))
    else {
        return;
    };
    let e = MailEngine::new(":memory:".into()).unwrap();
    e.store_account_for_test(AccountConfig {
        id: "live".into(),
        email: format!("{user}@example.org"),
        display_name: user.clone(),
        login: user.clone(),
        jmap_url: url,
        use_calendar: true,
        ..Default::default()
    })
    .unwrap();
    e.unlock("live".into(), pass);

    let before = e.calendar_sync_calendars("live".into()).await.unwrap();
    let made = e.calendar_create("live".into(), "Gm live test".into(), "#FF9500".into()).await.unwrap();
    assert!(made.events);
    assert!(e.calendar_cached_calendars("live".into()).unwrap().len() == before.len() + 1);

    // Nobody yet, not public.
    let s = e.calendar_sharing("live".into(), made.id.clone()).await.unwrap();
    println!("sharing at start: {s:?}");
    assert!(s.supported && !s.shared_with_me && s.people.is_empty() && s.public_url.is_empty());

    // Invite, with the right to change; then only to read; then take away.
    e.calendar_share("live".into(), made.id.clone(), with.clone(), false).await.unwrap();
    let s = e.calendar_sharing("live".into(), made.id.clone()).await.unwrap();
    println!("after invite: {s:?}");
    assert_eq!(s.people.len(), 1, "{s:?}");
    assert!(!s.people[0].read_only);
    let who = s.people[0].address.clone();
    e.calendar_share("live".into(), made.id.clone(), who.clone(), true).await.unwrap();
    let s = e.calendar_sharing("live".into(), made.id.clone()).await.unwrap();
    assert!(s.people[0].read_only, "{s:?}");
    e.calendar_unshare("live".into(), made.id.clone(), who).await.unwrap();
    assert!(e.calendar_sharing("live".into(), made.id.clone()).await.unwrap().people.is_empty());

    // Public link on and off.
    let link = e.calendar_publish("live".into(), made.id.clone(), true).await.unwrap();
    println!("public link: {link}");
    assert!(link.starts_with("http"), "{link}");
    assert!(e.calendar_sharing("live".into(), made.id.clone()).await.unwrap().public_url == link);
    let gone = e.calendar_publish("live".into(), made.id.clone(), false).await.unwrap();
    assert!(gone.is_empty(), "{gone}");

    // Rename on the server, then delete.
    e.calendar_update("live".into(), made.id.clone(), "Gm live renamed".into(), "#34C759".into()).await.unwrap();
    let fresh = e.calendar_sync_calendars("live".into()).await.unwrap();
    let again = fresh.iter().find(|c| c.id == made.id).expect("still there");
    assert_eq!(again.name, "Gm live renamed");
    e.calendar_delete("live".into(), made.id.clone()).await.unwrap();
    let fresh = e.calendar_sync_calendars("live".into()).await.unwrap();
    assert!(fresh.iter().all(|c| c.id != made.id));
}
