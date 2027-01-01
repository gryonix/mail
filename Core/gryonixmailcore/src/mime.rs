use mail_parser::{Message as mpMessage, MessageParser, MimeHeaders, PartType};

use crate::model::{AttachmentInfo, MessageBody};

/// Turn a raw RFC 5322 message into what the reader shows. The HTML is only
/// half-trusted after this: the WebView still renders it under a
/// `default-src 'none'` CSP, which is what actually stops remote loads and
/// script. This pass removes what should never reach a renderer at all.
pub fn parse_body(uid: u32, raw: &[u8]) -> MessageBody {
    let Some(msg) = MessageParser::default().parse(raw) else {
        return MessageBody { uid, html: None, text: Some(String::new()), attachments: vec![] };
    };

    let html = msg.body_html(0).map(|h| sanitize_html(&h));
    let text = msg.body_text(0).map(|t| t.to_string());

    let mut attachments: Vec<AttachmentInfo> = msg
        .attachments()
        .enumerate()
        .map(|(index, a)| AttachmentInfo {
            index: index as u32,
            filename: a
                .attachment_name()
                .unwrap_or("attachment")
                .to_string(),
            mime_type: a
                .content_type()
                .map(|c| match c.subtype() {
                    Some(sub) => format!("{}/{}", c.ctype(), sub),
                    None => c.ctype().to_string(),
                })
                .unwrap_or_else(|| "application/octet-stream".to_string()),
            size: a.contents().len() as u32,
            content_id: a.content_id().map(clean_cid).unwrap_or_default(),
            shown_inline: false,
        })
        .collect();

    // The letter as it was sent: its parts in their order, attachments where
    // the sender put them. Only a letter that has attachments is rebuilt; any
    // other keeps its one page untouched.
    let html = compose_in_order(&msg, &mut attachments).or(html);

    // A message with neither part is not an error — it is an empty message.
    let (html, text) = match (html, text) {
        (None, None) => (None, Some(String::new())),
        pair => pair,
    };

    MessageBody { uid, html, text, attachments }
}

fn clean_cid(raw: &str) -> String {
    raw.trim().trim_start_matches('<').trim_end_matches('>').trim().to_string()
}

/// One piece of the letter, in the order it comes in the message.
enum Seg {
    Html(String),
    Text(String),
    Attach(usize),
}

/// `part` of the message, depth first. An `alternative` shows one of its
/// versions (the HTML one if there is one); everything else shows all of its
/// children in order.
fn walk(msg: &mpMessage, id: u32, attached: &std::collections::HashMap<u32, usize>, out: &mut Vec<Seg>) {
    let Some(part) = msg.parts.get(id as usize) else { return };
    if let Some(&index) = attached.get(&id) {
        // A file, a picture, an attached letter — and a text part that is
        // marked as an attachment.
        out.push(Seg::Attach(index));
        return;
    }
    match &part.body {
        PartType::Multipart(children) => {
            let alternative = part
                .content_type()
                .and_then(|c| c.subtype())
                .is_some_and(|s| s.eq_ignore_ascii_case("alternative"));
            if alternative {
                let pick = children
                    .iter()
                    .rev()
                    .find(|c| has_kind(msg, **c, attached, true))
                    .or_else(|| children.iter().rev().find(|c| has_kind(msg, **c, attached, false)));
                if let Some(&c) = pick {
                    walk(msg, c, attached, out);
                    return;
                }
            }
            for &c in children {
                walk(msg, c, attached, out);
            }
        }
        PartType::Html(h) => out.push(Seg::Html(h.to_string())),
        PartType::Text(t) => out.push(Seg::Text(t.to_string())),
        PartType::Binary(_) | PartType::InlineBinary(_) | PartType::Message(_) => {}
    }
}

/// Whether this part (or something in it) is a page (`html`) or text that is not an attachment.
fn has_kind(msg: &mpMessage, id: u32, attached: &std::collections::HashMap<u32, usize>, html: bool) -> bool {
    if attached.contains_key(&id) {
        return false;
    }
    match msg.parts.get(id as usize).map(|p| &p.body) {
        Some(PartType::Html(_)) => html,
        Some(PartType::Text(_)) => !html,
        Some(PartType::Multipart(children)) => children.iter().any(|c| has_kind(msg, *c, attached, html)),
        _ => false,
    }
}

/// Attachments that are not for the reader's eyes: an invitation (the app draws
/// its own card for it), signatures, and what is encrypted.
pub(crate) fn is_noise(mime: &str) -> bool {
    matches!(
        mime.to_ascii_lowercase().as_str(),
        "text/calendar" | "application/ics" | "application/pkcs7-signature" | "application/x-pkcs7-signature"
            | "application/pkcs7-mime" | "application/x-pkcs7-mime"
            | "application/pgp-signature" | "application/pgp-keys"
    )
}

fn is_picture(mime: &str) -> bool {
    matches!(
        mime.to_ascii_lowercase().as_str(),
        "image/png" | "image/jpeg" | "image/jpg" | "image/pjpeg" | "image/gif" | "image/webp" | "image/heic"
            | "image/heif" | "image/avif" | "image/bmp" | "image/tiff"
    )
}

fn escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

fn human_size(bytes: u32) -> String {
    let b = bytes as f64;
    if b < 1024.0 {
        format!("{bytes} B")
    } else if b < 1024.0 * 1024.0 {
        format!("{:.0} KB", b / 1024.0)
    } else {
        format!("{:.1} MB", b / 1024.0 / 1024.0)
    }
}

/// What stands in the page for one attachment: the picture itself, or a card
/// with its kind, name and size. Text on the card is drawn from attributes
/// (see the page's stylesheet), so it is never taken for the letter's words.
fn attachment_markup(a: &AttachmentInfo) -> String {
    let i = a.index;
    if is_picture(&a.mime_type) {
        return format!(
            "<a href=\"gmatt-open:{i}\" style=\"display:block;margin:8px 0\"><img src=\"gmatt://a/{i}\" alt=\"{}\" \
             style=\"max-width:100%;height:auto;display:block;border-radius:4px\"></a>",
            escape(&a.filename)
        );
    }
    let ext = std::path::Path::new(&a.filename)
        .extension()
        .and_then(|e| e.to_str())
        .filter(|e| !e.is_empty() && e.chars().count() <= 4)
        .map(|e| e.to_uppercase())
        .unwrap_or_else(|| "FILE".to_string());
    format!(
        "<a class=\"gm-att\" href=\"gmatt-open:{i}\" data-ext=\"{}\"><span class=\"gm-b\"><span class=\"gm-n\" data-t=\"{}\"></span>\
         <span class=\"gm-s\" data-t=\"{}\"></span></span></a>",
        escape(&ext),
        escape(&a.filename),
        human_size(a.size)
    )
}

/// `haystack` with every case-insensitive `needle` replaced. ASCII lowercasing
/// keeps byte positions, so the matches are cut out of the original.
fn replace_ci(haystack: &str, needle: &str, with: &str) -> String {
    if needle.is_empty() {
        return haystack.to_string();
    }
    let lower = haystack.to_ascii_lowercase();
    let needle_lower = needle.to_ascii_lowercase();
    let mut out = String::with_capacity(haystack.len());
    let mut at = 0;
    while let Some(found) = lower[at..].find(&needle_lower) {
        out.push_str(&haystack[at..at + found]);
        out.push_str(with);
        at += found + needle.len();
    }
    out.push_str(&haystack[at..]);
    out
}

/// A page cut down to what goes inside another page: no document, head or body tags.
fn without_document_tags(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let mut rest = html;
    while let Some(lt) = rest.find('<') {
        out.push_str(&rest[..lt]);
        rest = &rest[lt..];
        let end = rest.find('>').map(|g| g + 1).unwrap_or(rest.len());
        let tag = &rest[..end];
        let lower = tag.to_ascii_lowercase();
        let name: String = lower
            .trim_start_matches('<')
            .trim_start_matches('/')
            .chars()
            .take_while(|c| c.is_ascii_alphanumeric() || *c == '!')
            .collect();
        if !matches!(name.as_str(), "!doctype" | "html" | "head" | "body") {
            out.push_str(tag);
        }
        rest = &rest[end..];
    }
    out.push_str(rest);
    out
}

fn put_in_body(page: &str, before: &str, after: &str) -> String {
    let lower = page.to_ascii_lowercase();
    let mut out = page.to_string();
    // The end first, so the start's position stays right.
    if !after.is_empty() {
        match lower.rfind("</body") {
            Some(at) => out.insert_str(at, after),
            None => out.push_str(after),
        }
    }
    if !before.is_empty() {
        let open = lower.find("<body").and_then(|b| lower[b..].find('>').map(|g| b + g + 1));
        out.insert_str(open.unwrap_or(0), before);
    }
    out
}

/// The letter rebuilt from its parts in order, when it has attachments to place:
/// a picture the sender put between two paragraphs is between them here too.
/// `None` for a letter without any, which is shown as the one page it is.
fn compose_in_order(msg: &mpMessage, atts: &mut [AttachmentInfo]) -> Option<String> {
    if atts.is_empty() {
        return None;
    }
    let attached: std::collections::HashMap<u32, usize> =
        msg.attachments.iter().enumerate().map(|(i, id)| (*id, i)).collect();
    let mut segs = Vec::new();
    walk(msg, 0, &attached, &mut segs);

    // Pages first: pictures the page calls by `cid:` are placed by the page.
    let pages: Vec<String> = segs
        .iter()
        .filter_map(|s| if let Seg::Html(h) = s { Some(sanitize_html(h)) } else { None })
        .collect();
    let all_pages_lower = pages.join("\n").to_ascii_lowercase();
    let referenced = |a: &AttachmentInfo| {
        !a.content_id.is_empty() && {
            let cid = a.content_id.to_ascii_lowercase();
            all_pages_lower.contains(&format!("cid:{cid}")) || all_pages_lower.contains(&format!("cid:{}", cid.replace('@', "%40")))
        }
    };

    let mut changed = false;
    let mut pages = pages.into_iter();
    // (before the page, after it) for a letter that is one page.
    let mut parts: Vec<String> = Vec::new();
    let mut page_slot: Option<usize> = None;
    let single_page = segs.iter().filter(|s| matches!(s, Seg::Html(_))).count() == 1
        && !segs.iter().any(|s| matches!(s, Seg::Text(_)));
    for seg in &segs {
        match seg {
            Seg::Html(_) => {
                let mut page = pages.next().unwrap_or_default();
                for a in atts.iter() {
                    if referenced(a) {
                        for needle in [a.content_id.clone(), a.content_id.replace('@', "%40")] {
                            page = replace_ci(&page, &format!("cid:{needle}"), &format!("gmatt://a/{}", a.index));
                        }
                    }
                }
                page_slot = Some(parts.len());
                parts.push(if single_page { page } else { format!("<div>{}</div>", without_document_tags(&page)) });
            }
            Seg::Text(t) => parts.push(format!(
                "<div style=\"white-space:pre-wrap;overflow-wrap:anywhere\">{}</div>",
                escape(t)
            )),
            Seg::Attach(i) => {
                let Some(a) = atts.get(*i) else { continue };
                if is_noise(&a.mime_type) {
                    continue;
                }
                if referenced(a) {
                    // The page shows it where it says so.
                    changed = true;
                } else {
                    parts.push(attachment_markup(a));
                    changed = true;
                }
            }
        }
    }
    if !changed {
        return None;
    }
    // Everything the letter now shows itself leaves the list above it.
    let shown: Vec<usize> = segs
        .iter()
        .filter_map(|s| if let Seg::Attach(i) = s { Some(*i) } else { None })
        .filter(|i| atts.get(*i).is_some_and(|a| !is_noise(&a.mime_type)))
        .collect();
    for i in shown {
        atts[i].shown_inline = true;
    }

    if single_page {
        let slot = page_slot?;
        let before = parts[..slot].concat();
        let after = parts[slot + 1..].concat();
        return Some(put_in_body(&parts[slot], &before, &after));
    }
    Some(parts.concat())
}

/// What a mailing list's headers say about leaving it (RFC 2369 and RFC 8058).
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct UnsubscribeInfo {
    /// An `https://` address from `List-Unsubscribe`, empty if there is none.
    pub https_url: String,
    /// A `mailto:` address from the same header, empty if there is none.
    pub mailto: String,
    /// `List-Unsubscribe-Post: List-Unsubscribe=One-Click`: one POST to `https_url`
    /// unsubscribes, with no page to click through.
    pub one_click: bool,
}

/// Read the unsubscribe headers of a raw message. `None` when it has no
/// `List-Unsubscribe` header — which is also how "not from a mailing list" shows.
pub fn unsubscribe_info(raw: &[u8]) -> Option<UnsubscribeInfo> {
    let msg = MessageParser::default().parse(raw)?;
    let value = msg.header_raw("List-Unsubscribe")?;
    let mut info = UnsubscribeInfo::default();
    // `<https://…>, <mailto:…>` — angle-bracketed items, comma separated.
    for part in value.split('<').skip(1) {
        let Some(end) = part.find('>') else { continue };
        let item = part[..end].trim();
        let lower = item.to_ascii_lowercase();
        if lower.starts_with("https://") && info.https_url.is_empty() {
            info.https_url = item.to_string();
        } else if lower.starts_with("mailto:") && info.mailto.is_empty() {
            info.mailto = item.to_string();
        }
    }
    if info.https_url.is_empty() && info.mailto.is_empty() {
        return None;
    }
    info.one_click = msg
        .header_raw("List-Unsubscribe-Post")
        .is_some_and(|v| v.to_ascii_lowercase().replace(' ', "").contains("list-unsubscribe=one-click"));
    Some(info)
}

/// Somebody who sends newsletters, as the letters kept on this device show.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Newsletter {
    pub account_id: String,
    pub from_addr: String,
    pub from_name: String,
    /// The newest letter that says how to leave.
    pub mailbox: String,
    pub uid: u32,
    pub last_unix: i64,
    /// Letters since the time that was asked about.
    pub count: u32,
    pub leave: UnsubscribeInfo,
}

/// Everybody who sends newsletters to a mailbox, those who write most first. The store is let go of between two
/// letters: the app goes on reading from it meanwhile.
pub fn newsletters(store: &std::sync::Mutex<crate::store::Store>, account_id: &str, since: i64) -> Result<Vec<Newsletter>, crate::error::MailError> {
    let senders = store.lock().unwrap().senders_since(account_id, since)?;
    let mut out = Vec::new();
    for s in senders {
        for (mailbox, uid, from_name) in s.kept {
            let raw = store.lock().unwrap().cached_start(account_id, &mailbox, uid)?;
            if let Some(leave) = unsubscribe_info(head(&raw)) {
                out.push(Newsletter { account_id: account_id.into(), from_addr: s.addr, from_name, mailbox, uid, last_unix: s.last_unix, count: s.count, leave });
                break;
            }
        }
    }
    out.sort_by(|a, b| b.count.cmp(&a.count).then(b.last_unix.cmp(&a.last_unix)));
    Ok(out)
}

/// The head of a raw message: all that `unsubscribe_info` needs, without unpacking the letter.
pub fn head(raw: &[u8]) -> &[u8] {
    let at = |mark: &[u8]| raw.windows(mark.len()).position(|w| w == mark).map(|i| i + mark.len());
    let end = match (at(b"\r\n\r\n"), at(b"\n\n")) {
        (Some(a), Some(b)) => a.min(b),
        (a, b) => a.or(b).unwrap_or(raw.len()),
    };
    &raw[..end]
}

/// The one-line grey text under the subject in the list.
pub fn preview_of(body: &MessageBody) -> String {
    let source = match (&body.text, &body.html) {
        (Some(t), _) if !t.trim().is_empty() => t.clone(),
        (_, Some(h)) => strip_tags(h),
        (Some(t), None) => t.clone(),
        (None, None) => String::new(),
    };
    let visible: String = source.chars().filter(|c| !is_invisible(*c)).collect();
    let flat = visible.split_whitespace().collect::<Vec<_>>().join(" ");
    flat.chars().take(200).collect()
}

/// Newsletters pad their hidden "preheader" with zero-width characters so that
/// mail clients cannot pull any real text in behind it. They have no business in
/// a preview: left in, the list shows two lines of nothing.
pub fn is_invisible(c: char) -> bool {
    matches!(c,
        '\u{00AD}' | '\u{034F}' | '\u{061C}' | '\u{180E}'
        | '\u{200B}'..='\u{200F}' | '\u{2028}'..='\u{202E}' | '\u{2060}'..='\u{2064}'
        | '\u{FEFF}' | '\u{FE00}'..='\u{FE0F}')
}

/// The readable text of a message with its whitespace flattened, at most
/// `max_chars` long — for places that show the start of a letter (a push).
pub fn plain_text(body: &MessageBody, max_chars: usize) -> String {
    let source = match (&body.text, &body.html) {
        (Some(t), _) if !t.trim().is_empty() => t.clone(),
        (_, Some(h)) => strip_tags(h),
        (Some(t), None) => t.clone(),
        (None, None) => String::new(),
    };
    source.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(max_chars).collect()
}

/// The readable text with its line breaks kept — what a translator should see.
pub fn plain_text_keep_lines(body: &MessageBody, max_chars: usize) -> String {
    let source = match (&body.text, &body.html) {
        (Some(t), _) if !t.trim().is_empty() => t.clone(),
        (_, Some(h)) => strip_tags(h),
        (Some(t), None) => t.clone(),
        (None, None) => String::new(),
    };
    let tidy = source.replace("\r\n", "\n").lines().map(str::trim_end).collect::<Vec<_>>().join("\n");
    tidy.chars().take(max_chars).collect()
}

/// Drop the elements that have no business in a mail body, and any `on*`
/// attribute. Everything else — including `<style>`, which is most of what
/// makes a message look like the sender meant it to — is left to the CSP.
pub fn sanitize_html(html: &str) -> String {
    const DROP: [&str; 6] = ["script", "iframe", "object", "embed", "frame", "frameset"];
    // Tags alone, what stands after them stays. `<meta http-equiv=refresh>` opens a page of the sender's by
    // itself, no rule of the page's forbids it; `<link>` names servers to connect to; a form sends what is typed.
    const TAGS: [&str; 4] = ["meta", "base", "link", "form"];
    let mut out = String::with_capacity(html.len());
    let mut rest = html;

    'outer: while let Some(lt) = rest.find('<') {
        out.push_str(&rest[..lt]);
        rest = &rest[lt..];

        for tag in DROP {
            if opens_tag(rest, tag) {
                rest = skip_element(rest, tag);
                continue 'outer;
            }
        }

        let Some(gt) = rest.find('>') else {
            // Unterminated tag: whatever is put after the letter would close it. A lone "<" is only a character.
            if rest[1..].starts_with(|c: char| c.is_ascii_alphabetic() || matches!(c, '/' | '!' | '?')) {
                rest = "";
            }
            break;
        };
        let (tag_src, tail) = rest.split_at(gt + 1);
        if TAGS.iter().any(|t| opens_tag(tag_src, t)) {
            rest = tail;
            continue;
        }
        out.push_str(&strip_event_attributes(tag_src));
        rest = tail;
    }
    out.push_str(rest);
    out
}

/// `<script`, `</script`, `<script ` — but not `<scriptish`.
fn opens_tag(rest: &str, tag: &str) -> bool {
    let after_bracket = rest[1..].strip_prefix('/').unwrap_or(&rest[1..]);
    let Some(tail) = after_bracket
        .get(..tag.len())
        .filter(|head| head.eq_ignore_ascii_case(tag))
        .map(|_| &after_bracket[tag.len()..])
    else {
        return false;
    };
    tail.is_empty() || tail.starts_with(|c: char| c.is_whitespace() || c == '>' || c == '/')
}

/// Skip the whole element, closing tag included. An unclosed one swallows the
/// remainder — that is the safe direction to be wrong in.
fn skip_element<'a>(rest: &'a str, tag: &str) -> &'a str {
    // Compared byte by byte: a copy in small letters may have other lengths, and made for every tag it takes minutes.
    let closing = rest.match_indices("</").map(|(at, _)| at)
        .find(|at| rest.as_bytes().get(at + 2..at + 2 + tag.len()).is_some_and(|n| n.eq_ignore_ascii_case(tag.as_bytes())));
    match closing {
        Some(at) => match rest[at..].find('>') {
            Some(gt) => &rest[at + gt + 1..],
            None => "",
        },
        // Unclosed: the remainder is script or object payload, not prose.
        None => "",
    }
}

/// Remove `onclick=...` and friends from a single tag's source text.
fn strip_event_attributes(tag_src: &str) -> String {
    // ASCII only: the places found in it are used on the original.
    let lower = tag_src.to_ascii_lowercase();
    let bytes = tag_src.as_bytes();
    let mut out = String::with_capacity(tag_src.len());
    let mut i = 0;
    while i < bytes.len() {
        let at_event = bytes[i].is_ascii_whitespace()
            && lower[i + 1..].starts_with("on")
            && lower[i + 1..].find(|c: char| c == '=' || c.is_whitespace()).is_some_and(|at| lower.as_bytes()[i + 1 + at] == b'=');
        if !at_event {
            out.push(tag_src[i..].chars().next().unwrap());
            i += tag_src[i..].chars().next().unwrap().len_utf8();
            continue;
        }
        // Swallow ` onfoo = "bar"` (quoted or bare).
        let Some(eq) = tag_src[i..].find('=').map(|e| i + e) else { break };
        let mut j = eq + 1;
        while j < bytes.len() && bytes[j].is_ascii_whitespace() {
            j += 1;
        }
        if j < bytes.len() && (bytes[j] == b'"' || bytes[j] == b'\'') {
            let quote = bytes[j];
            j += 1;
            while j < bytes.len() && bytes[j] != quote {
                j += 1;
            }
            j = (j + 1).min(bytes.len());
        } else {
            while j < bytes.len() && !bytes[j].is_ascii_whitespace() && bytes[j] != b'>' {
                j += 1;
            }
        }
        i = j;
        // What stood on both sides of it must not grow together: `<li onx=""nk rel=preconnect>`.
        if j < bytes.len() && !bytes[j].is_ascii_whitespace() && !matches!(bytes[j], b'>' | b'/') {
            out.push(' ');
        }
    }
    out
}

/// Flatten an HTML body into something worth quoting in a reply. Crude on
/// purpose: the alternative is a layout engine, and a quote block does not
/// need one — block tags become newlines, everything else disappears.
pub fn html_to_text(html: &str) -> String {
    const BREAKS: [&str; 8] = ["</p", "<br", "</div", "</tr", "</li", "</h1", "</h2", "</h3"];
    // ASCII lowercase only, because it is the one form that cannot change a
    // byte length and so cannot move a char boundary out from under us.
    let lower = html.to_ascii_lowercase();
    let mut marked = String::with_capacity(html.len() + 64);
    for (at, ch) in html.char_indices() {
        if ch == '<' && BREAKS.iter().any(|tag| lower[at..].starts_with(tag)) {
            marked.push('\n');
        }
        marked.push(ch);
    }
    let flat = strip_tags(&marked);
    let flat = flat
        .replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'");
    // Collapse the runs of blank lines that dropping tags leaves behind.
    let mut out: Vec<&str> = Vec::new();
    for line in flat.lines() {
        let line = line.trim_end();
        if line.trim().is_empty() && out.last().is_some_and(|l: &&str| l.trim().is_empty()) {
            continue;
        }
        out.push(line);
    }
    out.join("\n").trim().to_string()
}

/// Crude tag removal, used only to build a preview line from an HTML-only mail.
fn strip_tags(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let mut depth = 0usize;
    for ch in html.chars() {
        match ch {
            '<' => depth += 1,
            '>' => depth = depth.saturating_sub(1),
            c if depth == 0 => out.push(c),
            _ => {}
        }
    }
    out
}

/// The decoded bytes of one attachment, addressed the way `parse_body`
/// numbered them. Decoding happens here and not on the Swift side because
/// base64 and quoted-printable are the message format's problem, not the
/// renderer's.
pub fn attachment_bytes(raw: &[u8], index: u32) -> Option<Vec<u8>> {
    let msg = MessageParser::default().parse(raw)?;
    let part = msg.attachments().nth(index as usize)?;
    Some(part.contents().to_vec())
}

/// Attachments are metadata only in the cache, so they ride in one TEXT column
/// rather than earning a table: `name\x1ftype\x1fsize\x1e...`. The index is
/// not stored — it is the position in the list, and packing preserves order.
pub fn pack_attachments(list: &[AttachmentInfo]) -> String {
    list.iter()
        .map(|a| {
            format!(
                "{}\u{1f}{}\u{1f}{}\u{1f}{}\u{1f}{}",
                a.filename,
                a.mime_type,
                a.size,
                a.content_id,
                if a.shown_inline { 1 } else { 0 }
            )
        })
        .collect::<Vec<_>>()
        .join("\u{1e}")
}

/// Rows written before attachments could be placed in the letter have three
/// fields; such a message is read again from its kept raw text.
pub fn packed_is_legacy(packed: &str) -> bool {
    !packed.is_empty() && packed.split('\u{1e}').next().is_some_and(|row| row.split('\u{1f}').count() < 5)
}

pub fn unpack_attachments(packed: &str) -> Vec<AttachmentInfo> {
    if packed.is_empty() {
        return vec![];
    }
    packed
        .split('\u{1e}')
        .enumerate()
        .filter_map(|(index, row)| {
            let mut parts = row.split('\u{1f}');
            Some(AttachmentInfo {
                index: index as u32,
                filename: parts.next()?.to_string(),
                mime_type: parts.next()?.to_string(),
                size: parts.next()?.parse().ok()?,
                content_id: parts.next().unwrap_or_default().to_string(),
                shown_inline: parts.next() == Some("1"),
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn script_and_handlers_do_not_survive() {
        let dirty = r#"<p onclick="steal()">hi</p><script>alert(1)</script><b>bye</b>"#;
        let clean = sanitize_html(dirty);
        assert!(!clean.contains("script"), "{clean}");
        assert!(!clean.to_lowercase().contains("onclick"), "{clean}");
        assert!(clean.contains("hi") && clean.contains("bye"), "{clean}");
    }

    #[test]
    fn styling_survives_because_that_is_the_whole_point() {
        let pretty = r#"<style>.a{color:red}</style><div class="a" style="margin:8px">x</div>"#;
        let clean = sanitize_html(pretty);
        assert!(clean.contains("<style>"), "{clean}");
        assert!(clean.contains("style=\"margin:8px\""), "{clean}");
    }

    #[test]
    fn a_letter_cannot_go_anywhere_by_itself() {
        for bad in ["<meta http-equiv=refresh content='0;url=https://x.test'>", "<META\nHTTP-EQUIV=refresh>", "<base href=https://x.test>", "<link rel=preconnect href=https://x.test>", "<form action=https://x.test>"] {
            assert_eq!(sanitize_html(&format!("a{bad}b")), "ab", "{bad}");
        }
        assert_eq!(sanitize_html("a<meta http-equiv=refresh content='0;url=https://x.test'"), "a");
        assert_eq!(sanitize_html("1 < 2"), "1 < 2");
        for (joins, tag) in [("<li onx=\"\"nk rel=preconnect href=https://x.test>", "<link"), ("<me onx=''ta http-equiv=refresh>", "<meta"), ("<scr onx=\"\"ipt>", "<script")] {
            assert!(!sanitize_html(joins).contains(tag), "{joins}");
        }
        assert_eq!(sanitize_html("<form><input></form>x"), "<input>x");
    }

    #[test]
    fn letters_that_change_their_length_in_small_print_do_no_harm() {
        assert_eq!(sanitize_html("<iframe>\u{130}\u{130}\u{130}</iframe>\u{44f}"), "\u{44f}");
        assert_eq!(sanitize_html("<p title='\u{130}\u{130}' onclick='x()'>\u{44f}</p>"), "<p title='\u{130}\u{130}'>\u{44f}</p>");
    }

    #[test]
    fn an_unclosed_script_swallows_the_rest() {
        let clean = sanitize_html("<b>keep</b><script>forever");
        assert!(clean.contains("keep"));
        assert!(!clean.contains("forever"));
    }

    #[test]
    fn tag_prefixes_are_not_confused_with_tags() {
        let clean = sanitize_html("<section>text</section>");
        assert!(clean.contains("<section>") && clean.contains("text"), "{clean}");
    }

    #[test]
    fn parses_a_real_message() {
        let raw = b"From: =?utf-8?B?0JTQsNC90LjQuNC7?= <d@example.org>\r\n\
To: you@example.org\r\n\
Subject: =?utf-8?B?0J/RgNC40LLQtdGC?=\r\n\
Content-Type: text/plain; charset=utf-8\r\n\r\n\
hello world\r\n";
        let body = parse_body(7, raw);
        assert_eq!(body.uid, 7);
        assert_eq!(body.text.as_deref().map(str::trim), Some("hello world"));
        assert_eq!(preview_of(&body), "hello world");
    }

    #[test]
    fn html_flattens_into_something_quotable() {
        let text = html_to_text("<div>раз</div><p>два<br>три</p>&amp;");
        assert_eq!(text, "раз\nдва\nтри\n&");
    }

    #[test]
    fn attachments_come_back_decoded() {
        let raw = b"From: a@example.org\r\n\
Subject: with a file\r\n\
Content-Type: multipart/mixed; boundary=\"b\"\r\n\r\n\
--b\r\n\
Content-Type: text/plain\r\n\r\n\
see attached\r\n\
--b\r\n\
Content-Type: text/plain; name=\"note.txt\"\r\n\
Content-Disposition: attachment; filename=\"note.txt\"\r\n\
Content-Transfer-Encoding: base64\r\n\r\n\
0L/RgNC40LLQtdGC\r\n\
--b--\r\n";
        let body = parse_body(1, raw);
        assert_eq!(body.attachments.len(), 1);
        assert_eq!(body.attachments[0].index, 0);
        assert_eq!(body.attachments[0].filename, "note.txt");
        // Decoded, not the base64 we were handed.
        assert_eq!(attachment_bytes(raw, 0).as_deref(), Some("привет".as_bytes()));
        assert!(attachment_bytes(raw, 1).is_none());
    }

    #[test]
    fn attachment_packing_round_trips() {
        let list = vec![
            AttachmentInfo { index: 0, filename: "a.pdf".into(), mime_type: "application/pdf".into(), size: 12, content_id: String::new(), shown_inline: false },
            AttachmentInfo { index: 1, filename: "b c.png".into(), mime_type: "image/png".into(), size: 34, content_id: "x@y".into(), shown_inline: true },
        ];
        let back = unpack_attachments(&pack_attachments(&list));
        assert_eq!(back.len(), 2);
        assert_eq!(back[1].index, 1);
        assert_eq!(back[1].filename, "b c.png");
        assert_eq!(back[1].size, 34);
        assert!(unpack_attachments("").is_empty());
    }

    #[test]
    fn a_preview_drops_zero_width_padding() {
        let body = MessageBody {
            uid: 1,
            html: None,
            text: Some("\u{34f}\u{200c} \u{34f}\u{200c}  Your order has shipped \u{200b}\u{200b}".into()),
            attachments: vec![],
        };
        assert_eq!(preview_of(&body), "Your order has shipped");
        let only_padding = MessageBody { uid: 1, html: None, text: Some("\u{34f}\u{200c} \u{34f}".into()), attachments: vec![] };
        assert_eq!(preview_of(&only_padding), "");
    }

    #[test]
    fn unsubscribe_headers_are_read() {
        let raw = b"From: a@b.c\r\nList-Unsubscribe: <mailto:unsub@x.org?subject=off>, <https://x.org/u/1>\r\nList-Unsubscribe-Post: List-Unsubscribe=One-Click\r\n\r\nbody";
        let info = unsubscribe_info(raw).unwrap();
        assert_eq!(info.https_url, "https://x.org/u/1");
        assert_eq!(info.mailto, "mailto:unsub@x.org?subject=off");
        assert!(info.one_click);
        assert!(unsubscribe_info(b"From: a@b.c\r\n\r\nbody").is_none());
        // An http (not https) link is not used: it would send the click in the clear.
        let plain = b"List-Unsubscribe: <http://x.org/u>\r\n\r\nbody";
        assert!(unsubscribe_info(plain).is_none());
    }

    #[test]
    fn an_invitation_inside_alternative_is_an_attachment() {
        let raw = b"From: a@b.c\r\nTo: d@e.f\r\nSubject: Invitation\r\nMIME-Version: 1.0\r\nContent-Type: multipart/alternative; boundary=\"X\"\r\n\r\n--X\r\nContent-Type: text/plain\r\n\r\nHello\r\n--X\r\nContent-Type: text/calendar; method=REQUEST; charset=utf-8\r\n\r\nBEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nSUMMARY:Sync\r\nDTSTART:20261216T100000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n--X--\r\n";
        let body = parse_body(1, raw);
        assert_eq!(body.attachments.len(), 1, "{:?}", body.attachments);
        assert_eq!(body.attachments[0].mime_type, "text/calendar");
        let bytes = attachment_bytes(raw, 0).unwrap();
        assert!(String::from_utf8_lossy(&bytes).contains("SUMMARY:Sync"));
    }

    const PNG_B64: &str = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";

    fn apple_style() -> Vec<u8> {
        format!(
            "From: a@example.org\r\nSubject: pictures\r\nMIME-Version: 1.0\r\n\
Content-Type: multipart/mixed; boundary=\"b\"\r\n\r\n\
--b\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<html><body><p>first</p></body></html>\r\n\
--b\r\nContent-Type: image/png; name=\"one.png\"\r\nContent-Disposition: inline; filename=\"one.png\"\r\n\
Content-Transfer-Encoding: base64\r\n\r\n{PNG_B64}\r\n\
--b\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<html><body><p>second</p></body></html>\r\n\
--b\r\nContent-Type: application/pdf; name=\"doc.pdf\"\r\nContent-Disposition: attachment; filename=\"doc.pdf\"\r\n\
Content-Transfer-Encoding: base64\r\n\r\nJVBERi0xLjQK\r\n--b--\r\n"
        )
        .into_bytes()
    }

    #[test]
    fn attachments_stand_between_the_paragraphs_they_were_sent_between() {
        let body = parse_body(1, &apple_style());
        let html = body.html.expect("a page");
        let first = html.find("first").unwrap();
        let picture = html.find("gmatt://a/0").unwrap();
        let second = html.find("second").unwrap();
        let file = html.find("gmatt-open:1").unwrap();
        assert!(first < picture && picture < second && second < file, "{html}");
        assert!(body.attachments.iter().all(|a| a.shown_inline));
        // The bytes are still addressed by the same index.
        assert!(attachment_bytes(&apple_style(), 1).is_some());
    }

    #[test]
    fn a_cid_picture_is_placed_by_the_page_and_not_twice() {
        let raw = format!(
            "From: a@example.org\r\nSubject: logo\r\nMIME-Version: 1.0\r\n\
Content-Type: multipart/related; boundary=\"r\"\r\n\r\n\
--r\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<html><body style=\"background:#eee\"><p>hi</p><img src=\"cid:logo@x\"><p>bye</p></body></html>\r\n\
--r\r\nContent-Type: image/png; name=\"logo.png\"\r\nContent-ID: <logo@x>\r\nContent-Transfer-Encoding: base64\r\n\r\n{PNG_B64}\r\n--r--\r\n"
        )
        .into_bytes();
        let body = parse_body(1, &raw);
        let html = body.html.unwrap();
        assert!(html.contains("src=\"gmatt://a/0\""), "{html}");
        assert!(!html.to_lowercase().contains("cid:"), "{html}");
        assert_eq!(html.matches("gmatt://a/0").count(), 1, "{html}");
        assert!(html.contains("background:#eee"), "the page's own body is kept: {html}");
        assert_eq!(body.attachments[0].content_id, "logo@x");
        assert!(body.attachments[0].shown_inline);
    }

    #[test]
    fn a_file_after_a_plain_text_letter_stands_after_its_text() {
        let raw = b"From: a@example.org\r\nSubject: s\r\nContent-Type: multipart/mixed; boundary=\"b\"\r\n\r\n\
--b\r\nContent-Type: text/plain\r\n\r\nsee <attached>\r\n\
--b\r\nContent-Type: application/pdf; name=\"a.pdf\"\r\nContent-Disposition: attachment; filename=\"a.pdf\"\r\n\
Content-Transfer-Encoding: base64\r\n\r\nJVBERi0xLjQK\r\n--b--\r\n";
        let body = parse_body(1, raw);
        let html = body.html.unwrap();
        assert!(html.find("see &lt;attached&gt;").unwrap() < html.find("gmatt-open:0").unwrap(), "{html}");
        assert!(html.contains("data-t=\"a.pdf\""));
        assert_eq!(body.text.as_deref().map(str::trim), Some("see <attached>"));
    }

    #[test]
    fn an_invitation_is_not_drawn_in_the_letter() {
        let raw = b"From: a@example.org\r\nSubject: s\r\nContent-Type: multipart/mixed; boundary=\"b\"\r\n\r\n\
--b\r\nContent-Type: text/html\r\n\r\n<p>come</p>\r\n\
--b\r\nContent-Type: text/calendar; method=REQUEST; name=\"i.ics\"\r\nContent-Disposition: attachment; filename=\"i.ics\"\r\n\r\nBEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n--b--\r\n";
        let body = parse_body(1, raw);
        assert!(!body.html.unwrap().contains("gmatt"));
        assert!(!body.attachments[0].shown_inline);
    }

    #[test]
    fn a_letter_without_attachments_is_left_alone() {
        let raw = b"From: a@example.org\r\nSubject: s\r\nContent-Type: text/html\r\n\r\n<html><body bgcolor=\"#fff\">x</body></html>\r\n";
        let body = parse_body(1, raw);
        assert!(body.html.unwrap().contains("bgcolor"));
    }

    #[test]
    fn old_packed_attachments_are_noticed() {
        assert!(packed_is_legacy("a.pdf\u{1f}application/pdf\u{1f}12"));
        assert!(!packed_is_legacy("a.pdf\u{1f}application/pdf\u{1f}12\u{1f}\u{1f}0"));
        assert!(!packed_is_legacy(""));
    }

    #[test]
    fn an_invitation_letter_keeps_its_words_beside_the_calendar_part() {
        let raw = "From: a@example.org\r\nTo: b@example.org\r\nSubject: Party\r\nMIME-Version: 1.0\r\n\
Content-Type: multipart/alternative; boundary=\"B\"\r\n\r\n--B\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n\
Save the date.\r\n--B\r\nContent-Type: text/calendar; method=PUBLISH; charset=utf-8\r\n\r\nBEGIN:VCALENDAR\r\n\
BEGIN:VEVENT\r\nUID:x\r\nSUMMARY:Party\r\nDTSTART:20261230T170000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n--B--\r\n";
        let body = parse_body(1, raw.as_bytes());
        let shown = format!("{:?} {:?}", body.html, body.text);
        eprintln!("{shown} {:?}", body.attachments.iter().map(|a| (&a.mime_type, a.shown_inline)).collect::<Vec<_>>());
        assert!(shown.contains("Save the date."), "{shown}");
        assert!(!shown.contains("BEGIN:VCALENDAR"), "{shown}");
    }
}
