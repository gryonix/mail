//! What a reply adds, without the letters it carries along underneath.
//!
//! In a conversation every letter stands on the page once, so the copy of all of them at the end of
//! each reply only hides what was said. The copy is cut off only when it is certain that nothing of
//! the person's own comes after it: an answer written between the quoted lines stays whole.

/// The page of a letter up to the quoted letter at its end; none when there is nothing to leave out.
#[uniffi::export]
pub fn html_without_quote(subject: String, html: String) -> Option<String> {
    if is_forward(&subject) {
        return None;
    }
    // ASCII lowercase only: it cannot move a byte.
    let low = html.to_ascii_lowercase();
    let Some((mut cut, kind)) = first_quote(&low) else { return page_of_lines(&html, &low) };
    let rest = visible(&low[cut..]);
    // "---------- Forwarded message" and its like, in any language.
    if rest.starts_with("-----") {
        return None;
    }
    if kind != Kind::Tail && !ends_with_quote(&low[cut..]) {
        return None;
    }
    if kind == Kind::Block {
        cut = before_attribution(&low, cut);
    }
    let kept = &low[..cut];
    if visible(kept).is_empty() && !kept.contains("<img") {
        return None;
    }
    Some(html[..cut].to_string())
}

/// The same for a letter that is plain text.
#[uniffi::export]
pub fn text_without_quote(subject: String, text: String) -> Option<String> {
    if is_forward(&subject) {
        return None;
    }
    let lines: Vec<&str> = text.lines().collect();
    let kept = lines[..quote_line(&lines)?].join("\n").trim_end().to_string();
    (!kept.trim().is_empty()).then_some(kept)
}

/// A letter sent as plain text reaches the app as a page of lines with `<br>` between them.
fn page_of_lines(html: &str, low: &str) -> Option<String> {
    let starts: Vec<usize> = std::iter::once(0).chain(low.match_indices("<br").map(|(i, _)| i)).collect();
    let lines: Vec<String> = starts
        .iter()
        .enumerate()
        .map(|(i, s)| visible(&low[*s..starts.get(i + 1).copied().unwrap_or(low.len())]).replace("&gt;", ">").replace("&lt;", "<"))
        .collect();
    let lines: Vec<&str> = lines.iter().map(String::as_str).collect();
    let line = quote_line(&lines)?;
    if lines[..line].iter().all(|l| l.is_empty()) {
        return None;
    }
    // The blank lines above the quote go with it.
    let blank = lines[..line].iter().rev().take_while(|l| l.is_empty()).count();
    Some(html[..starts[line - blank]].to_string())
}

/// The line the quoted letter starts at.
fn quote_line(lines: &[&str]) -> Option<usize> {
    let quoted = |l: &str| l.trim_start().starts_with('>');
    separator(lines).or_else(|| {
        // The quoted lines at the end, blank ones among them.
        let last = lines.iter().rposition(|l| !l.trim().is_empty())?;
        if !quoted(lines[last]) {
            return None;
        }
        let mut at = last;
        for i in (0..=last).rev() {
            if quoted(lines[i]) {
                at = i;
            } else if !lines[i].trim().is_empty() {
                break;
            }
        }
        // "On …, … wrote:" above them, on one line or broken into two.
        let above: Vec<usize> = (0..at).rev().filter(|i| !lines[*i].trim().is_empty()).take(2).collect();
        if let Some(&one) = above.first() {
            // An address alone on its line is the second half.
            if attribution(lines[one]) && !lines[one].trim_start().starts_with('<') {
                at = one;
            } else if let Some(&two) = above.get(1).filter(|two| **two + 1 == one) {
                if lines[one].trim_end().ends_with(':') && attribution(&format!("{} {}", lines[two], lines[one])) {
                    at = two;
                }
            }
        }
        Some(at)
    })
}

/// A letter passed on is there for what it carries: that is never left out.
fn is_forward(subject: &str) -> bool {
    let s = subject.trim_start().to_lowercase();
    ["fwd:", "fw:", "wg:", "tr:", "rv:", "enc:", "i:", "vb:", "vs:", "пересл:", "fwd ", "转发:", "转发："].iter().any(|p| s.starts_with(p))
}

/// "On 5 May 2026 at 10:00, Ann <ann@x> wrote:" in whatever language: it has a number or an address, and ends with a colon.
fn attribution(line: &str) -> bool {
    let l = line.trim();
    (l.ends_with(':') || l.ends_with('：')) && l.chars().count() <= 300 && l.chars().any(|c| c.is_ascii_digit() || c == '@')
}

/// "-----Original Message-----", or Outlook's long line with a header under it.
fn separator(lines: &[&str]) -> Option<usize> {
    lines.iter().enumerate().position(|(i, l)| {
        let l = l.trim();
        let words = l.trim_matches('-').trim();
        let dashes = l.starts_with("-----") && l.ends_with("-----") && !words.is_empty() && words.chars().count() < 60;
        let line = l.len() >= 20 && l.chars().all(|c| c == '_')
            && lines[i + 1..].iter().find(|n| !n.trim().is_empty()).is_some_and(|n| n.contains(':') && n.contains('@'));
        dashes || line
    })
}

#[derive(PartialEq, Clone, Copy)]
enum Kind {
    /// A `blockquote` of its own: the line that says whose words these are stands before it.
    Block,
    /// A box around that line and the quote.
    Box,
    /// Outlook's: everything from here to the end.
    Tail,
}

/// Where the quoted part starts.
fn first_quote(low: &str) -> Option<(usize, Kind)> {
    let mut at = 0;
    while let Some(found) = low[at..].find('<') {
        let start = at + found;
        let end = low[start..].find('>').map(|e| start + e + 1)?;
        let tag = &low[start..end];
        if tag.starts_with("<!--") {
            at = low[start..].find("-->").map(|e| start + e + 3).unwrap_or(low.len());
            continue;
        }
        if let Some(skip) = ["style", "script", "title"].iter().find(|n| named(tag, n)) {
            at = low[end..].find(&format!("</{skip}")).map(|e| end + e).unwrap_or(low.len());
            continue;
        }
        if named(tag, "blockquote") {
            return Some((start, Kind::Block));
        }
        if named(tag, "div") || named(tag, "span") || named(tag, "table") {
            if ["divrplyfwdmsg", "appendonsend", "mail-editor-reference-message-container"].iter().any(|m| tag.contains(m)) {
                // The line drawn above Outlook's header goes with it.
                let line = low[..start].rfind("<hr").filter(|hr| visible(&low[*hr..start]).is_empty());
                return Some((line.unwrap_or(start), Kind::Tail));
            }
            let style: String = tag.chars().filter(|c| !c.is_whitespace()).collect();
            if style.contains("border-top:solid") && style.contains("padding:3.0pt0") {
                return Some((start, Kind::Tail));
            }
            if ["gmail_quote", "moz-cite-prefix", "yahoo_quoted", "protonmail_quote"].iter().any(|m| tag.contains(m)) {
                return Some((start, Kind::Box));
            }
        }
        at = end;
    }
    None
}

fn named(tag: &str, name: &str) -> bool {
    tag.strip_prefix('<')
        .and_then(|t| t.strip_prefix(name))
        .is_some_and(|r| r.starts_with(|c: char| c == '>' || c == '/' || c.is_whitespace()))
}

/// Nothing of the person's own stands after or between the quotes of `part`.
fn ends_with_quote(part: &str) -> bool {
    let (mut depth, mut at, mut closed) = (0usize, 0usize, None);
    while let Some(found) = part[at..].find('<') {
        let start = at + found;
        let Some(end) = part[start..].find('>').map(|e| start + e + 1) else { break };
        let tag = &part[start..end];
        if named(tag, "blockquote") {
            if depth == 0 && closed.is_some_and(|c: usize| !visible(&part[c..start]).is_empty()) {
                return false;
            }
            depth += 1;
        } else if tag.starts_with("</blockquote") {
            depth = depth.saturating_sub(1);
            if depth == 0 {
                closed = Some(end);
            }
        }
        at = end;
    }
    depth > 0 || closed.is_none_or(|c| visible(&part[c..]).is_empty())
}

/// The line that says whose words follow goes with them.
fn before_attribution(low: &str, cut: usize) -> usize {
    let mut at = cut;
    while let Some(open) = ["<div", "<p", "<br", "<span"].iter().filter_map(|t| low[..at].rfind(t)).max() {
        let line = visible(&low[open..cut]);
        if attribution(&line) {
            return open;
        }
        // Another line already, or something longer than such a line is.
        if line.ends_with(|c: char| c != ':' && !c.is_whitespace()) || line.chars().count() > 300 {
            return cut;
        }
        at = open;
    }
    cut
}

/// The words a reader sees, on one line.
fn visible(html: &str) -> String {
    let mut out = String::new();
    let mut rest = html;
    while let Some(open) = rest.find('<') {
        out.push_str(&rest[..open]);
        rest = &rest[open..];
        let skip = if rest.starts_with("<!--") {
            rest.find("-->").map(|e| e + 3)
        } else if let Some(name) = ["style", "script", "title"].iter().find(|n| named(&rest[..rest.find('>').map_or(rest.len(), |e| e + 1)], n)) {
            rest.find(&format!("</{name}"))
        } else {
            rest.find('>').map(|e| e + 1)
        };
        out.push(' ');
        rest = &rest[skip.unwrap_or(rest.len())..];
    }
    out.push_str(rest);
    let plain = ["&nbsp;", "&#160;", "&#xa0;", "&zwnj;", "&#8203;", "&#x200b;"].iter().fold(out, |s, e| s.replace(e, " "));
    plain
        .split(|c: char| c.is_whitespace() || matches!(c, '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{FEFF}'))
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn html(s: &str) -> Option<String> {
        html_without_quote("Re: Plan".into(), s.into())
    }
    fn text(s: &str) -> Option<String> {
        text_without_quote("Re: Plan".into(), s.into())
    }

    #[test]
    fn a_reply_of_this_app_and_of_apple_mail_loses_its_quote() {
        let own = "<div>Да, приду.</div><div>5 мая 2026, Ann &lt;ann@x.test&gt; пишет:</div><blockquote type=\"cite\"><p>Придёшь?</p></blockquote>";
        assert_eq!(html(own).unwrap(), "<div>Да, приду.</div>");
        let apple = "<html><body>Yes.<br><div><br><blockquote type=\"cite\"><div>On 5 May 2026, Ann wrote:</div><div>Coming?</div></blockquote></div><br></body></html>";
        assert_eq!(visible(&html(apple).unwrap()), "Yes.");
    }

    #[test]
    fn gmail_outlook_and_thunderbird_too() {
        let gmail = "<div dir=\"ltr\">Sure</div><br><div class=\"gmail_quote\"><div class=\"gmail_attr\">On Tue, May 5, 2026 Ann wrote:<br></div><blockquote class=\"gmail_quote\">Coming?</blockquote></div>";
        assert_eq!(visible(&html(gmail).unwrap()), "Sure");
        let outlook = "<div>Passt.</div><div id=\"appendonsend\"></div><hr style=\"width:98%\"><div id=\"divRplyFwdMsg\"><b>Von:</b> Ann</div><div>Kommst du?</div>";
        assert_eq!(visible(&html(outlook).unwrap()), "Passt.");
        let desktop = "<p class=MsoNormal>Passt.</p><div style='border:none;border-top:solid #E1E1E1 1.0pt;padding:3.0pt 0cm 0cm 0cm'><p><b>Von:</b> Ann</p></div><p>Kommst du?</p>";
        assert_eq!(visible(&html(desktop).unwrap()), "Passt.");
        let bird = "<p>Ok</p><div class=\"moz-cite-prefix\">Am 05.05.26 schrieb Ann:</div><blockquote type=\"cite\">Kommst du?</blockquote>";
        assert_eq!(visible(&html(bird).unwrap()), "Ok");
    }

    /// Hidden words of the person's own would be far worse than a quote too many.
    #[test]
    fn answers_between_or_under_the_quote_stay() {
        assert!(html("<div>See below</div><blockquote>Coming?</blockquote><div>Yes</div>").is_none());
        assert!(html("Hi<blockquote>Coming?</blockquote>Yes<blockquote>With whom?</blockquote>").is_none());
        assert!(html("<div class=\"gmail_quote\"><blockquote>Coming?</blockquote></div><div>Yes</div>").is_none());
    }

    #[test]
    fn a_forwarded_letter_and_a_letter_that_is_only_a_quote_stay() {
        assert!(html_without_quote("Fwd: Plan".into(), "See<blockquote>Plan</blockquote>".into()).is_none());
        assert!(html("Look<div class=\"gmail_quote\">---------- Forwarded message ---------<br>Plan</div>").is_none());
        assert!(html("<div><br></div><blockquote>Plan</blockquote>").is_none());
        assert!(html("<p>No quote here</p>").is_none());
        // The word in a style sheet is not a quote.
        assert!(html("<style>blockquote{margin:0} .gmail_quote{}</style><p>Hi</p>").is_none());
    }

    #[test]
    fn plain_text() {
        assert_eq!(text("Yes\n\nOn 5 May 2026, Ann <ann@x> wrote:\n> Coming?\n>\n> Ann\n").unwrap(), "Yes");
        assert_eq!(text("Yes\n\nOn 5 May 2026, Ann Longname\n<ann@x> wrote:\n> Coming?").unwrap(), "Yes");
        assert_eq!(text("Passt\n\n-----Ursprüngliche Nachricht-----\nVon: Ann\nKommst du?").unwrap(), "Passt");
        assert_eq!(text("Ok\n________________________________\nVon: Ann <ann@x>\nKommst du?").unwrap(), "Ok");
        // The bullet list ends with a colon line but quotes nothing.
        assert!(text("Bring by 5:\n- milk").is_none());
        assert!(text("> Coming?\nYes").is_none());
        assert!(text("> Coming?").is_none());
    }

    /// What `mime::parse_body` makes of a letter that has no page of its own.
    #[test]
    fn plain_text_shown_as_a_page() {
        let page = |t: &str| {
            let raw = format!("From: a@x.test\r\nSubject: Re: Plan\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n{t}");
            html(&crate::mime::parse_body(1, raw.as_bytes()).html.expect("a page"))
        };
        assert_eq!(visible(&page("Yes, great!\r\n\r\nOn Monday Ann <ann@x.test> wrote:\r\n> Coming?\r\n>\r\n> Ann\r\n").unwrap()), "Yes, great!");
        assert!(page("> Coming?\r\nYes\r\n").is_none());
        assert!(page("> Coming?\r\n").is_none());
        assert!(page("Bring by 5:\r\n- milk\r\n").is_none());
    }

    #[test]
    fn broken_pages_do_no_harm() {
        for s in ["<", "<blockquote", "a<blockquote>", "<!-- <blockquote>", "ü<div class=gmail_quote", "x</blockquote>", "<style>"] {
            let _ = html(s);
        }
        assert_eq!(html("Да<blockquote>цитата без конца").unwrap(), "Да");
    }
}
