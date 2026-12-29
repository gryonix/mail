//! Turning what the composer holds into bytes, and turning a message the user
//! is looking at into what the composer should hold.
//!
//! Both directions live here so that "Reply" means the same thing on every
//! platform: the Swift side sends a `ReplyMode` and gets a filled-in
//! `OutgoingMessage` back, and never assembles a header itself.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use mail_builder::MessageBuilder;

use crate::error::MailError;
use crate::model::{
    AccountConfig, MessageBody, MessageHeader, OutgoingMessage, ReplyMode, SenderAlias,
};

/// The mailbox as it sends one message: with the alias' address and name when
/// the person picked one. Only an address the mailbox lists is accepted — what
/// arrives here from the screen is not taken on trust.
pub fn sender_for(account: &AccountConfig, from: &str) -> Result<AccountConfig, MailError> {
    let from = from.trim();
    if from.is_empty() || from.eq_ignore_ascii_case(account.email.trim()) {
        return Ok(account.clone());
    }
    let alias = account
        .aliases
        .iter()
        .find(|a| a.enabled && a.email.trim().eq_ignore_ascii_case(from))
        .ok_or_else(|| MailError::Protocol { message: format!("{from} is not a sender address of this mailbox") })?;
    let mut sender = account.clone();
    // The sign-in stays the mailbox's own, whichever address the mail goes out as.
    if sender.login.is_empty() {
        sender.login = account.email.clone();
    }
    sender.email = alias.email.trim().to_string();
    if !alias.name.trim().is_empty() {
        sender.display_name = alias.name.trim().to_string();
    }
    Ok(sender)
}

/// Who a letter goes out as: a listed address, or one the person typed for this letter alone. Whether the
/// mailbox may use that one is for its server to say.
pub fn sender_of(account: &AccountConfig, msg: &OutgoingMessage) -> Result<AccountConfig, MailError> {
    let from = msg.from.trim();
    let listed = sender_for(account, from);
    if !msg.from_once || listed.is_ok() {
        return listed;
    }
    let valid = from.split_once('@').is_some_and(|(name, domain)| {
        !name.is_empty() && !domain.is_empty() && !domain.contains('@')
    }) && !from.contains(|c: char| c.is_whitespace() || c.is_control() || "<>,;\"".contains(c));
    if !valid {
        return Err(MailError::Protocol { message: format!("{from} is not an address") });
    }
    let alias = SenderAlias {
        email: from.to_string(),
        name: msg.from_name.replace(|c: char| c.is_control(), " "),
        enabled: true,
    };
    sender_for(&AccountConfig { aliases: vec![alias], ..account.clone() }, from)
}

/// Whether `addr` is one of the mailbox's own addresses: it or an alias.
fn is_mine(account: &AccountConfig, addr: &str) -> bool {
    same_address(addr, &account.email) || account.aliases.iter().any(|a| same_address(addr, &a.email))
}

/// The RFC 5322 bytes of a message, ready for SMTP or for an IMAP `APPEND`.
/// Built once and used for both, so what lands in Sent is byte-identical to
/// what went out — including its Message-ID, which is what lets a reply to our
/// own mail thread correctly.
pub fn build(account: &AccountConfig, msg: &OutgoingMessage) -> Result<Vec<u8>, MailError> {
    let raw = build_open(account, msg)?;
    match &msg.sealed {
        Some(part) => crate::smime::with_part(&raw, part).ok_or_else(|| MailError::Protocol { message: "the letter could not be sealed".into() }),
        None if msg.encrypt => Err(MailError::Protocol { message: "this letter is to be encrypted and is not".into() }),
        None if msg.sign => Err(MailError::Protocol { message: "this letter is to be signed and is not".into() }),
        None => Ok(raw),
    }
}

/// The letter as it is before anything is signed or encrypted.
pub fn build_open(account: &AccountConfig, msg: &OutgoingMessage) -> Result<Vec<u8>, MailError> {
    let from_name = if account.display_name.is_empty() {
        account.email.as_str()
    } else {
        account.display_name.as_str()
    };

    let mut builder = MessageBuilder::new()
        .message_id(if msg.message_id.is_empty() { message_id(&account.email) } else { msg.message_id.clone() })
        .from((from_name, account.email.as_str()))
        .to(refs(&msg.to))
        .subject(msg.subject.as_str())
        .text_body(msg.body_text.as_str());

    if !msg.cc.is_empty() {
        builder = builder.cc(refs(&msg.cc));
    }
    if !msg.bcc.is_empty() {
        builder = builder.bcc(refs(&msg.bcc));
    }
    // Both or neither: a reply carrying In-Reply-To without References threads
    // in some clients and starts a new conversation in others.
    if !msg.in_reply_to.is_empty() {
        builder = builder
            .in_reply_to(msg.in_reply_to.clone())
            .references(split_ids(&msg.references));
    }
    for a in &msg.attachments {
        builder = builder.attachment(
            a.mime_type.as_str(),
            a.filename.as_str(),
            a.data.clone(),
        );
    }

    // Sent on unedited, the quote travels as HTML too; edited, it does not.
    if let Some(html) = html_alternative(msg) {
        builder = builder.html_body(html);
    }

    builder.write_to_vec().map_err(MailError::protocol)
}

/// The HTML twin of the text body, or `None` when there is not one to make.
fn html_alternative(msg: &OutgoingMessage) -> Option<String> {
    let cards = msg.link_cards_html.trim();
    // Sent on unedited, the quote travels as HTML too; edited, it does not.
    let unedited_quote = if msg.quoted_html.is_empty() || msg.quote_plain.trim().is_empty() {
        None
    } else {
        msg.body_text.trim_end().strip_suffix(msg.quote_plain.trim_end())
    };
    let paragraphs = |t: &str| escape_html(t.trim_end()).replace('\n', "<br>");
    match (unedited_quote, cards.is_empty()) {
        (None, true) => None,
        (Some(typed), _) => Some(format!("<div>{}</div>{cards}<br>{}", paragraphs(typed), msg.quoted_html)),
        (None, false) => Some(format!("<div>{}</div>{cards}", paragraphs(&msg.body_text))),
    }
}

/// What the composer should open with when the user answers `header`.
///
/// The body is quoted from what we already have cached, so this never touches
/// the network — pressing Reply must not be able to hang.
pub fn reply_draft(
    account: &AccountConfig,
    header: &MessageHeader,
    body: Option<&MessageBody>,
    mode: ReplyMode,
    attribution: &str,
) -> OutgoingMessage {
    let quoted = quote(header, body, attribution);
    let quoted_html = html_quote(header, body, attribution);

    let (to, cc) = match mode {
        ReplyMode::Forward => (vec![], vec![]),
        ReplyMode::Reply => (answer_to(header), vec![]),
        ReplyMode::ReplyAll => {
            let to = answer_to(header);
            // Everyone else who was on it, minus us and minus whoever is
            // already in To — replying all should not mail one person twice.
            let mut cc: Vec<String> = Vec::new();
            let everyone = split_addresses(&header.to_addrs)
                .into_iter()
                .chain(split_addresses(&header.cc_addrs));
            for addr in everyone {
                let already = to.iter().chain(cc.iter()).any(|x| same_address(x, &addr));
                if !already && !is_mine(account, &addr) {
                    cc.push(addr);
                }
            }
            (to, cc)
        }
    };

    let subject = match mode {
        ReplyMode::Forward => prefixed(&header.subject, "Fwd: ", &["fwd:", "fw:"]),
        _ => prefixed(&header.subject, "Re: ", &["re:"]),
    };

    // A forward is a new conversation; a reply continues one.
    let (in_reply_to, references) = match mode {
        ReplyMode::Forward => (String::new(), String::new()),
        _ => (header.message_id.clone(), thread_references(header)),
    };

    // Answered from the address the letter came to, when that was an alias.
    let from = split_addresses(&header.to_addrs)
        .into_iter()
        .chain(split_addresses(&header.cc_addrs))
        .find_map(|addr| {
            account.aliases.iter().find(|a| a.enabled && same_address(&addr, &a.email)).map(|a| a.email.clone())
        })
        .filter(|_| mode != ReplyMode::Forward)
        .unwrap_or_default();

    OutgoingMessage {
        from,
        from_once: false,
        from_name: String::new(),
        to,
        cc,
        bcc: vec![],
        subject,
        body_text: format!("\n\n{quoted}"),
        attachments: vec![],
        in_reply_to,
        references,
        quote_plain: quoted,
        quoted_html,
        link_cards_html: String::new(),
        message_id: String::new(),
        sign: false,
        encrypt: false,
        sealed: None,
    }
}

/// The quote as HTML: an attribution line and the original's own (already
/// sanitised) HTML inside a `blockquote`, which is how every client draws it.
fn html_quote(header: &MessageHeader, body: Option<&MessageBody>, attribution: &str) -> String {
    let Some(html) = body.and_then(|b| b.html.as_deref()).filter(|h| !h.trim().is_empty()) else {
        return String::new();
    };
    let who = if header.from_name.is_empty() {
        header.from_addr.clone()
    } else {
        format!("{} &lt;{}&gt;", escape_html(&header.from_name), escape_html(&header.from_addr))
    };
    format!(
        "<div>{}</div><blockquote type=\"cite\" style=\"margin:0 0 0 .8ex;border-left:2px solid #ccc;padding-left:1ex\">{}</blockquote>",
        attribute(attribution, &escape_html(&format_date(header.date_unix)), &who),
        html
    )
}

pub fn escape_html(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

/// `Reply-To` is the sender saying where answers belong; honour it, and fall
/// back to `From` when it is absent.
fn answer_to(header: &MessageHeader) -> Vec<String> {
    let explicit = split_addresses(&header.reply_to);
    if !explicit.is_empty() {
        return explicit;
    }
    if header.from_addr.is_empty() {
        vec![]
    } else {
        vec![header.from_addr.clone()]
    }
}

/// The chain this message belongs to, with itself appended — what our reply's
/// `References` has to say. Capped because some mailing lists never trim it
/// and a header does not have to be a kilobyte.
fn thread_references(header: &MessageHeader) -> String {
    const MAX: usize = 20;
    let mut chain: Vec<String> = split_ids(&header.references)
        .into_iter()
        .chain(split_ids(&header.in_reply_to))
        .collect();
    if !header.message_id.is_empty() {
        chain.push(header.message_id.clone());
    }
    chain.dedup();
    if chain.len() > MAX {
        // Keep the root and the tail: those are what other clients match on.
        let tail = chain.split_off(chain.len() - (MAX - 1));
        chain.truncate(1);
        chain.extend(tail);
    }
    chain.join(" ")
}

/// The `> ` block, with the attribution line above it that every mail client
/// writes and every reader expects.
pub fn quote(header: &MessageHeader, body: Option<&MessageBody>, attribution: &str) -> String {
    let who = if header.from_name.is_empty() {
        header.from_addr.clone()
    } else {
        format!("{} <{}>", header.from_name, header.from_addr)
    };
    let text = body
        .and_then(|b| b.text.clone().filter(|t| !t.trim().is_empty()))
        .or_else(|| body.and_then(|b| b.html.as_deref().map(crate::mime::html_to_text)))
        .unwrap_or_default();

    let quoted: String = text
        .lines()
        .map(|line| if line.is_empty() { ">".to_string() } else { format!("> {line}") })
        .collect::<Vec<_>>()
        .join("\n");

    format!("{}\n{}", attribute(attribution, &format_date(header.date_unix), &who), quoted)
}

/// The attribution line from the person's own-language template, which has
/// `{date}` and `{who}` in it. An empty or broken template falls back to a
/// plain English one rather than sending a message with a hole in it.
pub fn attribute(template: &str, date: &str, who: &str) -> String {
    let t = if template.contains("{date}") && template.contains("{who}") {
        template
    } else {
        "On {date}, {who} wrote:"
    };
    t.replace("{date}", date).replace("{who}", who)
}

/// `Re: ` once, however many times the thread has been round. Matching is
/// case-insensitive because half the world writes `RE:`.
fn prefixed(subject: &str, prefix: &str, existing: &[&str]) -> String {
    let trimmed = subject.trim();
    let lower = trimmed.to_lowercase();
    if existing.iter().any(|p| lower.starts_with(p)) {
        return trimmed.to_string();
    }
    format!("{prefix}{trimmed}")
}

/// Unique enough without a UUID dependency: the clock at nanosecond
/// resolution, a counter for the messages a fast fingers user sends inside one
/// nanosecond, and the sender's own domain, which is what receiving servers
/// check it against.
pub(crate) fn message_id(email: &str) -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let domain = email.rsplit('@').next().unwrap_or("localhost");
    format!("{nanos:x}.{n:x}.gryonix@{domain}")
}

fn refs(list: &[String]) -> Vec<&str> {
    list.iter().map(|s| s.as_str()).collect()
}

/// Message ids travel space-separated inside one string, without their angle
/// brackets — see `imap::message_ids`.
fn split_ids(raw: &str) -> Vec<String> {
    raw.split_whitespace().map(|s| s.trim_matches(['<', '>']).to_string()).collect()
}

fn split_addresses(raw: &str) -> Vec<String> {
    raw.split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| s.contains('@'))
        .collect()
}

fn same_address(a: &str, b: &str) -> bool {
    a.trim().eq_ignore_ascii_case(b.trim())
}

/// `02.09.2026, 15:04` by this device's clock, as every mail client writes it (in UTC it named an hour the
/// letter list did not, 2026-12-23). Deliberately not localised: this text goes into a message body, where
/// the reader's locale is not ours to guess.
fn format_date(unix: i64) -> String {
    format_at(unix, local_offset(unix))
}

/// Seconds east of UTC at that moment, asked of the system itself: it knows the phone's zone and its
/// summer time, on iOS too.
fn local_offset(unix: i64) -> i64 {
    let at = unix as libc::time_t;
    // SAFETY: `localtime_r` writes only into `tm`, and answers null when it cannot.
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&at, &mut tm).is_null() { 0 } else { tm.tm_gmtoff as i64 }
    }
}

fn format_at(unix: i64, offset: i64) -> String {
    let unix = unix + offset;
    let days = unix.div_euclid(86_400);
    let secs = unix.rem_euclid(86_400);
    let (y, m, d) = civil_from_days(days);
    format!("{d:02}.{m:02}.{y}, {:02}:{:02}", secs / 3600, (secs % 3600) / 60)
}

/// Howard Hinnant's days-to-civil algorithm. Twenty lines here beats a date
/// crate for the one place the core formats a date at all.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn account() -> AccountConfig {
        AccountConfig {
            id: "a".into(),
            email: "me@example.org".into(),
            display_name: "Я".into(),
            imap_host: "imap.example.org".into(),
            imap_port: 993,
            smtp_host: "smtp.example.org".into(),
            smtp_port: 465,
            login: "me@example.org".into(),
            protocol: crate::model::MailProtocol::Imap,
            jmap_url: String::new(),
            ..Default::default()
        }
    }

    #[test]
    fn an_unedited_quote_goes_out_as_html_too_and_an_edited_one_does_not() {
        let acct = account();
        let mut h = header();
        h.from_name = "Анна".into();
        let body = MessageBody {
            uid: 1,
            html: Some("<p>Привет <b>мир</b></p>".into()),
            text: Some("Привет мир".into()),
            attachments: vec![],
        };
        let mut draft = reply_draft(&acct, &h, Some(&body), ReplyMode::Reply, "");
        assert!(draft.quoted_html.contains("<blockquote"));
        draft.body_text = format!("Спасибо!{}", draft.body_text);
        draft.to = vec!["a@example.org".into()];
        let raw = String::from_utf8_lossy(&build(&acct, &draft).unwrap()).to_string();
        assert!(raw.contains("multipart/alternative"));
        assert!(raw.contains("text/html"));

        // Edit the quote: the HTML twin would now disagree with the text.
        draft.body_text = draft.body_text.replace("Привет мир", "Другое");
        let raw = String::from_utf8_lossy(&build(&acct, &draft).unwrap()).to_string();
        assert!(!raw.contains("text/html"));
    }

    fn header() -> MessageHeader {
        MessageHeader {
            account_id: "a".into(),
            mailbox: "INBOX".into(),
            uid: 5,
            subject: "Обед".into(),
            from_name: "Иван".into(),
            from_addr: "ivan@example.org".into(),
            to_addrs: "me@example.org, kate@example.org".into(),
            cc_addrs: "boss@example.org".into(),
            reply_to: String::new(),
            message_id: "m2@example.org".into(),
            in_reply_to: "m1@example.org".into(),
            references: "m0@example.org m1@example.org".into(),
            date_unix: 1_756_800_000,
            seen: true,
            flagged: false,
            has_attachments: false,
            preview: String::new(),
            size: 10,
        }
    }

    fn body() -> MessageBody {
        MessageBody {
            uid: 5,
            html: None,
            text: Some("во сколько?\n\nиван".into()),
            attachments: vec![],
        }
    }

    #[test]
    fn reply_goes_to_the_sender_alone() {
        let draft = reply_draft(&account(), &header(), Some(&body()), ReplyMode::Reply, "");
        assert_eq!(draft.to, vec!["ivan@example.org"]);
        assert!(draft.cc.is_empty());
        assert_eq!(draft.subject, "Re: Обед");
        assert_eq!(draft.in_reply_to, "m2@example.org");
        assert!(draft.body_text.contains("> во сколько?"));
    }

    #[test]
    fn reply_all_keeps_everyone_but_us() {
        let draft = reply_draft(&account(), &header(), Some(&body()), ReplyMode::ReplyAll, "");
        assert_eq!(draft.to, vec!["ivan@example.org"]);
        assert_eq!(draft.cc, vec!["kate@example.org", "boss@example.org"]);
    }

    #[test]
    fn references_grow_by_exactly_one() {
        let draft = reply_draft(&account(), &header(), Some(&body()), ReplyMode::Reply, "");
        assert_eq!(draft.references, "m0@example.org m1@example.org m2@example.org");
    }

    #[test]
    fn a_forward_starts_a_new_thread() {
        let draft = reply_draft(&account(), &header(), Some(&body()), ReplyMode::Forward, "");
        assert!(draft.to.is_empty());
        assert_eq!(draft.subject, "Fwd: Обед");
        assert!(draft.in_reply_to.is_empty() && draft.references.is_empty());
    }

    #[test]
    fn re_is_not_stacked() {
        let mut h = header();
        h.subject = "RE: Обед".into();
        let draft = reply_draft(&account(), &h, None, ReplyMode::Reply, "");
        assert_eq!(draft.subject, "RE: Обед");
    }

    #[test]
    fn reply_to_wins_over_from() {
        let mut h = header();
        h.reply_to = "list@example.org".into();
        let draft = reply_draft(&account(), &h, None, ReplyMode::Reply, "");
        assert_eq!(draft.to, vec!["list@example.org"]);
    }

    #[test]
    fn built_bytes_carry_the_thread_and_the_file() {
        let mut draft = reply_draft(&account(), &header(), Some(&body()), ReplyMode::Reply, "");
        draft.attachments.push(crate::model::OutgoingAttachment {
            filename: "note.txt".into(),
            mime_type: "text/plain".into(),
            data: b"hi".to_vec(),
        });
        let raw = build(&account(), &draft).unwrap();
        let text = String::from_utf8_lossy(&raw);
        assert!(text.contains("In-Reply-To: <m2@example.org>"), "{text}");
        assert!(text.contains("References: <m0@example.org>"), "{text}");
        assert!(text.contains("@example.org>"), "message id uses our domain: {text}");
        assert!(text.contains("note.txt"), "{text}");
    }

    #[test]
    fn dates_are_civil() {
        // 2025-09-02 08:00:00 UTC
        assert_eq!(format_at(1_756_800_000, 0), "02.09.2025, 08:00");
        assert_eq!(format_at(1_756_800_000, 7200), "02.09.2025, 10:00");
        assert_eq!(format_at(0, 0), "01.01.1970, 00:00");
    }

    #[test]
    fn link_cards_make_a_text_only_message_go_out_as_html_too() {
        let account = AccountConfig {
            id: "a".into(), email: "me@example.org".into(), display_name: String::new(),
            imap_host: String::new(), imap_port: 993, smtp_host: String::new(), smtp_port: 465,
            login: String::new(), protocol: crate::model::MailProtocol::Imap, jmap_url: String::new(),
            ..Default::default()
        };
        let mut msg = OutgoingMessage {
            to: vec!["you@example.org".into()], cc: vec![], bcc: vec![], subject: "s".into(),
            body_text: "look <here> https://example.org/x".into(), attachments: vec![],
            in_reply_to: String::new(), references: String::new(), quote_plain: String::new(),
            quoted_html: String::new(), link_cards_html: String::new(), from: String::new(), from_once: false, from_name: String::new(), message_id: String::new(),
            sign: false,
            encrypt: false,
            sealed: None,
        };
        let plain = String::from_utf8(build(&account, &msg).unwrap()).unwrap();
        assert!(!plain.contains("text/html"), "no cards, no HTML part");
        msg.link_cards_html = "<table><tr><td>Example Domain</td></tr></table>".into();
        let rich = String::from_utf8(build(&account, &msg).unwrap()).unwrap();
        assert!(rich.contains("text/html"));
        let parsed = mail_parser::MessageParser::default().parse(rich.as_bytes()).unwrap();
        let html = parsed.body_html(0).unwrap();
        assert!(html.contains("Example Domain"), "{html}");
        assert!(html.contains("&lt;here&gt;"), "the typed text is escaped in the HTML twin: {html}");
    }
}

#[cfg(test)]
mod alias_tests {
    use super::*;

    fn account() -> AccountConfig {
        AccountConfig {
            email: "me@main.org".into(),
            display_name: "Me".into(),
            aliases: vec![SenderAlias { email: "Sales@Shop.org".into(), name: "Shop".into(), enabled: true }],
            ..Default::default()
        }
    }

    #[test]
    fn sending_as_an_alias_changes_the_address_and_name_but_not_the_sign_in() {
        let a = account();
        assert_eq!(sender_for(&a, "").unwrap().email, "me@main.org");
        assert_eq!(sender_for(&a, "ME@main.org").unwrap().email, "me@main.org");
        let s = sender_for(&a, "sales@shop.org").unwrap();
        assert_eq!(s.email, "Sales@Shop.org");
        assert_eq!(s.display_name, "Shop");
        assert_eq!(s.login, "me@main.org", "the login stays the mailbox's");
    }

    #[test]
    fn a_switched_off_alias_is_refused_but_still_counts_as_mine() {
        let mut a = account();
        a.aliases[0].enabled = false;
        assert!(sender_for(&a, "sales@shop.org").is_err());
        assert!(is_mine(&a, "sales@shop.org"));
    }

    #[test]
    fn an_address_that_is_not_listed_is_refused() {
        assert!(sender_for(&account(), "boss@elsewhere.org").is_err());
    }

    fn letter(from: &str, once: bool) -> OutgoingMessage {
        OutgoingMessage {
            to: vec!["you@example.org".into()], cc: vec![], bcc: vec![], subject: "s".into(),
            body_text: "hi".into(), attachments: vec![], in_reply_to: String::new(), references: String::new(),
            quote_plain: String::new(), quoted_html: String::new(), link_cards_html: String::new(),
            from: from.into(), from_once: once, from_name: "Once".into(), message_id: String::new(),
            sign: false,
            encrypt: false,
            sealed: None,
        }
    }

    #[test]
    fn an_address_for_one_letter_needs_no_place_in_the_list() {
        let a = account();
        let s = sender_of(&a, &letter("new@main.org", true)).unwrap();
        assert_eq!((s.email.as_str(), s.display_name.as_str(), s.login.as_str()), ("new@main.org", "Once", "me@main.org"));
        let raw = String::from_utf8(build(&s, &letter("new@main.org", true)).unwrap()).unwrap();
        assert!(raw.contains("new@main.org") && !raw.contains("me@main.org"), "{raw}");
        // Without the mark, and when it is no address, it is refused as before.
        assert!(sender_of(&a, &letter("new@main.org", false)).is_err());
        for bad in ["new", "@main.org", "a b@main.org", "a@main.org\r\nBcc: x@y.z", "a@b@c"] {
            assert!(sender_of(&a, &letter(bad, true)).is_err(), "{bad}");
        }
        // A listed one keeps the name it has there.
        assert_eq!(sender_of(&a, &letter("sales@shop.org", true)).unwrap().display_name, "Shop");
    }

    #[test]
    fn the_message_goes_out_from_the_alias() {
        let a = sender_for(&account(), "sales@shop.org").unwrap();
        let msg = letter("", false);
        let raw = String::from_utf8(build(&a, &msg).unwrap()).unwrap();
        assert!(raw.contains("Sales@Shop.org"), "{raw}");
        assert!(!raw.contains("me@main.org"), "{raw}");
    }
}
