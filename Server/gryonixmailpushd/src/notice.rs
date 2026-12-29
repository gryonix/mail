//! What a notification says, and how it is kept from Apple.
//!
//! Above "wake" a push is a visible alert whose text the phone's notification
//! extension fills in. The text travels as `gm`: ChaCha20-Poly1305 under a key
//! only the phone and this relay hold (the phone made it and sent it inside the
//! sealed registration). Apple carries the ciphertext, the account's random id
//! and the time; it cannot read the rest. The alert itself says only "new mail"
//! so that if the extension fails, the person still hears something.
//!
//! An alert is at most 4 KiB. The envelope is ~40 bytes of overhead and base64
//! costs a third more, so the readable part is kept under `MAX_PLAIN`.

use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine as _;
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Nonce};
use gryonixmailcore::push_client::Detail;
use gryonixmailcore::MessageHeader;
use rand::RngCore;
use serde_json::json;

/// Bytes of readable JSON per notification.
pub const MAX_PLAIN: usize = 2300;
/// More new messages than this at once become one summary line.
pub const MAX_INDIVIDUAL: usize = 3;
const FIELD: usize = 200;

/// One message as the notification wants it. `text` is empty unless `Full`.
pub struct Item<'a> {
    pub header: &'a MessageHeader,
    pub text: String,
    /// From one of the person's important senders: it rings whatever the mailbox's sound is.
    pub vip: bool,
    /// A newsletter, for a person who wants those without a sound.
    pub quiet: bool,
}

const NEWS_SENDERS: [&str; 13] =
    ["news", "newsletter", "newsletters", "marketing", "offers", "offer", "deals", "promo", "promotions", "digest", "store", "shop", "mailing"];
const MACHINE_SENDERS: [&str; 12] =
    ["noreply", "no-reply", "donotreply", "do-not-reply", "info", "hello", "hallo", "team", "service", "mailer", "contact", "updates"];
/// An order, a bill or a code is no newsletter, whoever sends it.
const BUSINESS: [&str; 31] = [
    "order", "receipt", "invoice", "payment", "shipped", "shipping", "delivery", "delivered", "booking", "ticket", "refund", "code", "password",
    "security", "confirm", "bestell", "rechnung", "zahlung", "versand", "sendung", "paket", "buchung", "passwort", "bestätig", "заказ", "чек", "оплат",
    "доставк", "билет", "код", "парол",
];

/// Whether this is a newsletter. Careful on purpose: a letter wrongly silent is worse than a newsletter
/// that rings, so a person's address never counts, not even on a mailing list. `listed`: it carries the
/// header to unsubscribe with (known only where the relay reads whole letters).
pub fn is_newsletter(from_addr: &str, subject: &str, listed: bool) -> bool {
    let subject = subject.to_lowercase();
    if BUSINESS.iter().any(|w| subject.contains(w)) {
        return false;
    }
    let addr = from_addr.to_lowercase();
    let local = addr.split('@').next().unwrap_or("");
    let is = |list: &[&str]| list.iter().any(|w| local == *w || local.strip_prefix(w).is_some_and(|r| r.starts_with(['-', '.', '_', '+'])));
    is(&NEWS_SENDERS) || (listed && is(&MACHINE_SENDERS))
}

fn clip(text: &str, max_chars: usize) -> String {
    text.chars().take(max_chars).collect()
}

fn sender(h: &MessageHeader) -> String {
    clip(if h.from_name.trim().is_empty() { &h.from_addr } else { &h.from_name }, FIELD)
}

/// The readable parts of the pushes to send for `news` — one JSON document
/// per push. `Wake` has none: it carries nothing.
pub fn compose(detail: Detail, account_label: &str, news: &[Item]) -> Vec<String> {
    if news.is_empty() || detail == Detail::Wake {
        return vec![];
    }
    let label = clip(account_label, FIELD);
    if detail == Detail::Fact || news.len() > MAX_INDIVIDUAL {
        let kind = if detail == Detail::Fact { "fact" } else { "summary" };
        let mut doc = json!({ "k": kind, "acct": label, "n": news.len() });
        mark(&mut doc, news.iter().any(|i| i.vip), news.iter().all(|i| i.quiet));
        return vec![doc.to_string()];
    }
    news.iter()
        .map(|item| {
            let h = item.header;
            let mut body = item.text.clone();
            loop {
                let mut doc = json!({
                    "k": if detail == Detail::Full { "full" } else { "sender" },
                    "acct": label,
                    "n": 1,
                    "from": sender(h),
                    "subj": clip(&h.subject, FIELD),
                    "body": if detail == Detail::Full { body.as_str() } else { "" },
                    "mailbox": h.mailbox,
                    "uid": h.uid,
                    // The same on every server and protocol: the app finds the letter by it
                    // even where its own numbers differ from the server's UIDs (JMAP, Exchange).
                    "mid": clip(&h.message_id, FIELD),
                });
                mark(&mut doc, item.vip, item.quiet);
                let doc = doc.to_string();
                if doc.len() <= MAX_PLAIN || body.is_empty() {
                    break doc;
                }
                // Shorten by whole characters until it fits (bytes, not chars:
                // Cyrillic is two a letter, and an alert has a hard byte limit).
                let target = body.len().saturating_sub((doc.len() - MAX_PLAIN).max(8));
                let mut used = 0;
                body = body
                    .chars()
                    .take_while(|c| {
                        used += c.len_utf8();
                        used <= target
                    })
                    .collect();
            }
        })
        .collect()
}

fn mark(doc: &mut serde_json::Value, vip: bool, quiet: bool) {
    if vip {
        doc["vip"] = json!(true);
    } else if quiet {
        doc["quiet"] = json!(true);
    }
}

pub fn parse_key(hex_key: &str) -> Option<[u8; 32]> {
    let bytes = hex::decode(hex_key).ok()?;
    bytes.try_into().ok()
}

/// `base64(nonce ‖ ciphertext ‖ tag)`; the account id is bound in as AAD so a
/// notice for one mailbox cannot be shown as another's.
pub fn seal(key: &[u8; 32], account_id: &str, plain: &str) -> String {
    let mut nonce = [0u8; 12];
    rand::thread_rng().fill_bytes(&mut nonce);
    let body = ChaCha20Poly1305::new(key.into())
        .encrypt(Nonce::from_slice(&nonce), Payload { msg: plain.as_bytes(), aad: account_id.as_bytes() })
        .expect("encryption of a short message cannot fail");
    let mut out = nonce.to_vec();
    out.extend_from_slice(&body);
    B64.encode(out)
}

/// The phone's side, here so the tests prove both halves agree.
pub fn open(key: &[u8; 32], account_id: &str, sealed: &str) -> Option<String> {
    let raw = B64.decode(sealed).ok()?;
    if raw.len() < 12 + 16 {
        return None;
    }
    let plain = ChaCha20Poly1305::new(key.into())
        .decrypt(Nonce::from_slice(&raw[..12]), Payload { msg: &raw[12..], aad: account_id.as_bytes() })
        .ok()?;
    String::from_utf8(plain).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn header(uid: u32, from: &str, subject: &str) -> MessageHeader {
        MessageHeader {
            account_id: "a".into(),
            mailbox: "INBOX".into(),
            uid,
            subject: subject.into(),
            from_name: from.into(),
            from_addr: "x@example.org".into(),
            to_addrs: String::new(),
            cc_addrs: String::new(),
            reply_to: String::new(),
            message_id: String::new(),
            in_reply_to: String::new(),
            references: String::new(),
            date_unix: 0,
            seen: false,
            flagged: false,
            has_attachments: false,
            preview: String::new(),
            size: 0,
        }
    }

    fn items<'a>(hs: &'a [MessageHeader], text: &str) -> Vec<Item<'a>> {
        hs.iter().map(|h| Item { header: h, text: text.into(), vip: false, quiet: false }).collect()
    }

    #[test]
    fn wake_says_nothing_and_fact_says_only_that_mail_came() {
        let hs = [header(1, "Anna", "Secret plans")];
        assert!(compose(Detail::Wake, "me@example.org", &items(&hs, "body")).is_empty());
        let fact = compose(Detail::Fact, "me@example.org", &items(&hs, "body"));
        assert_eq!(fact.len(), 1);
        assert!(!fact[0].contains("Anna") && !fact[0].contains("Secret") && !fact[0].contains("body"));
        assert!(fact[0].contains("me@example.org"));
    }

    #[test]
    fn sender_has_no_text_and_full_has_it() {
        let hs = [header(7, "Anna", "Hello")];
        let s = compose(Detail::Sender, "me@example.org", &items(&hs, "the text"));
        assert!(s[0].contains("Anna") && s[0].contains("Hello") && !s[0].contains("the text"));
        let f = compose(Detail::Full, "me@example.org", &items(&hs, "the text"));
        assert!(f[0].contains("the text"));
    }

    #[test]
    fn a_burst_becomes_one_summary() {
        let hs: Vec<_> = (1..=5).map(|i| header(i, "Anna", "x")).collect();
        let out = compose(Detail::Full, "me", &items(&hs, "t"));
        assert_eq!(out.len(), 1);
        assert!(out[0].contains("summary") && out[0].contains("\"n\":5"));
    }

    #[test]
    fn a_long_letter_is_cut_to_fit_a_push() {
        let hs = [header(1, "Anna", "Long")];
        let long = "Привет, это очень длинное письмо. ".repeat(500);
        let out = compose(Detail::Full, "me@example.org", &items(&hs, &long));
        assert!(out[0].len() <= MAX_PLAIN, "{}", out[0].len());
        assert!(out[0].contains("Привет"));
        // Whole alert: JSON of the sealed text plus the aps part stays under 4 KiB.
        let sealed = seal(&[7u8; 32], "acct", &out[0]);
        assert!(sealed.len() + 400 < 4096, "{}", sealed.len());
    }

    #[test]
    fn only_the_right_key_and_account_open_it() {
        let key = [9u8; 32];
        let sealed = seal(&key, "acct-1", "{\"k\":\"fact\"}");
        assert_eq!(open(&key, "acct-1", &sealed).as_deref(), Some("{\"k\":\"fact\"}"));
        assert!(open(&key, "acct-2", &sealed).is_none());
        assert!(open(&[1u8; 32], "acct-1", &sealed).is_none());
        assert!(!sealed.contains("fact"));
    }

    #[test]
    fn newsletters_are_told_from_letters_people_wait_for() {
        for (from, subject, listed, news) in [
            ("newsletter@shop.example", "Neues im Dezember", false, true),
            ("news-de@paper.example", "The week", false, true),
            ("hello@app.example", "What is new", true, true),
            ("hello@app.example", "What is new", false, false),
            ("shop@store.example", "Ihre Bestellung ist unterwegs", true, false),
            ("noreply@bank.example", "Your code is 123", true, false),
            ("anna.keller@uni.example", "Seminar on Friday", true, false),
            ("newsroom@paper.example", "A question for you", false, false),
        ] {
            assert_eq!(is_newsletter(from, subject, listed), news, "{from} {subject}");
        }
    }

    #[test]
    fn the_notice_says_who_matters_and_what_is_to_be_silent() {
        let hs = [header(1, "Anna", "Hi"), header(2, "Shop", "Sale")];
        let items = [Item { header: &hs[0], text: String::new(), vip: true, quiet: false }, Item { header: &hs[1], text: String::new(), vip: false, quiet: true }];
        let out = compose(Detail::Sender, "me", &items);
        assert!(out[0].contains("\"vip\":true") && !out[0].contains("quiet"));
        assert!(out[1].contains("\"quiet\":true") && !out[1].contains("vip"));
    }
}
