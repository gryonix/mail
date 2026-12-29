//! The mail side of S/MIME (RFC 8551): finding the signed bytes and the CMS block in a letter, and putting a
//! signature or an encrypted block back into one. The cryptography itself is the app's: the keys are in the
//! device's keychain and are used there, they never come here.

use mail_parser::{MessageParser, MimeHeaders};

/// What a letter carries that is signed or encrypted.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SealedPart {
    /// The CMS block: a signature, a signed letter, or an encrypted one.
    pub cms: Vec<u8>,
    /// What a detached signature is over, byte for byte as it was signed. `None`: it is inside the block.
    pub content: Option<Vec<u8>>,
}

/// The signature or the encrypted block of a letter (or of a part taken out of one). `None` for any other. Only a
/// letter that is sealed as a whole counts: a sealed piece among others would leave open who wrote the rest, and
/// lets a stranger wrap somebody's encrypted words into a page of their own (EFAIL).
#[uniffi::export]
pub fn sealed_part(raw: Vec<u8>) -> Option<SealedPart> {
    let msg = MessageParser::default().parse(&raw)?;
    let root = msg.parts.first()?;
    let kind = root.content_type()?;
    let name = format!("{}/{}", kind.ctype(), kind.subtype().unwrap_or_default()).to_ascii_lowercase();
    if name == "multipart/signed" {
        let protocol = kind.attribute("protocol").unwrap_or_default().to_ascii_lowercase();
        if protocol.contains("pgp") {
            return None;
        }
        let (content, signature) = signed_pieces(&raw, kind.attribute("boundary")?)?;
        let signature = MessageParser::default().parse(&signature)?.parts.first()?.contents().to_vec();
        return (!signature.is_empty()).then_some(SealedPart { cms: signature, content: Some(content) });
    }
    let file = root.attachment_name().unwrap_or_default().to_ascii_lowercase();
    let block = matches!(name.as_str(), "application/pkcs7-mime" | "application/x-pkcs7-mime")
        || (name == "application/octet-stream" && file.ends_with(".p7m"));
    let cms = root.contents().to_vec();
    (block && !cms.is_empty()).then_some(SealedPart { cms, content: None })
}

/// The two pieces of a `multipart/signed`: the first as it stands between the boundaries, with the line ends it
/// was signed with, and the signature's part with its own headers.
fn signed_pieces(raw: &[u8], boundary: &str) -> Option<(Vec<u8>, Vec<u8>)> {
    let mark = format!("--{boundary}");
    let mut starts: Vec<(usize, usize)> = Vec::new();
    let mut at = body_start(raw)?;
    while at < raw.len() && starts.len() < 3 {
        let end = raw[at..].iter().position(|b| *b == b'\n').map(|n| at + n + 1).unwrap_or(raw.len());
        let line = &raw[at..end];
        if line.starts_with(mark.as_bytes())
            && line[mark.len()..].iter().all(|b| b.is_ascii_whitespace() || *b == b'-')
        {
            starts.push((at, end));
        }
        at = end;
    }
    let piece = |i: usize| -> Option<&[u8]> {
        let (from, to) = (starts.get(i)?.1, starts.get(i + 1)?.0);
        let mut piece = raw.get(from..to)?;
        // The line end before a boundary belongs to the boundary.
        piece = piece.strip_suffix(b"\n").unwrap_or(piece);
        Some(piece.strip_suffix(b"\r").unwrap_or(piece))
    };
    Some((crlf(piece(0)?), piece(1)?.to_vec()))
}

/// Where the headers end and the letter begins.
fn body_start(raw: &[u8]) -> Option<usize> {
    let mut at = 0;
    while at < raw.len() {
        let end = raw[at..].iter().position(|b| *b == b'\n').map(|n| at + n + 1)?;
        if raw[at..end].iter().all(|b| *b == b'\r' || *b == b'\n') {
            return Some(end);
        }
        at = end;
    }
    None
}

/// Every line ended the way mail is signed: with CR and LF.
fn crlf(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len() + bytes.len() / 40);
    let mut last = 0u8;
    for &b in bytes {
        if b == b'\n' && last != b'\r' {
            out.push(b'\r');
        }
        out.push(b);
        last = b;
    }
    out
}

/// The headers of a built letter, and the part under them: `Content-…` headers belong to the part.
fn split(raw: &[u8]) -> Option<(Vec<u8>, Vec<u8>)> {
    let start = body_start(raw)?;
    let (mut own, mut part) = (Vec::new(), Vec::new());
    let mut of_part = false;
    for line in raw[..start].split_inclusive(|b| *b == b'\n') {
        if line.iter().all(|b| *b == b'\r' || *b == b'\n') {
            break;
        }
        if !matches!(line.first(), Some(b' ' | b'\t')) {
            let lower = line.to_ascii_lowercase();
            of_part = lower.starts_with(b"content-");
            if lower.starts_with(b"mime-version:") {
                continue;
            }
        }
        if of_part { part.extend_from_slice(line) } else { own.extend_from_slice(line) }
    }
    part.extend_from_slice(b"\r\n");
    part.extend_from_slice(&raw[start..]);
    Some((own, crlf(&part)))
}

/// What of a built letter gets signed or encrypted: all but its address lines and subject.
pub fn part_of(raw: &[u8]) -> Option<Vec<u8>> {
    split(raw).map(|(_, part)| part)
}

/// The built letter with `part` in place of its own.
pub fn with_part(raw: &[u8], part: &[u8]) -> Option<Vec<u8>> {
    let (mut out, _) = split(raw)?;
    out.extend_from_slice(b"MIME-Version: 1.0\r\n");
    out.extend_from_slice(part);
    Some(out)
}

/// `part` with its signature beside it, readable to every mail program.
#[uniffi::export]
pub fn signed_part(part: Vec<u8>, signature: Vec<u8>) -> Vec<u8> {
    let boundary = format!("gm-signed-{}", hex::encode(rand::random::<[u8; 12]>()));
    let mut out = format!(
        "Content-Type: multipart/signed; protocol=\"application/pkcs7-signature\";\r\n micalg=sha-256; boundary=\"{boundary}\"\r\n\r\n\
         This is a signed message in MIME format.\r\n\r\n--{boundary}\r\n"
    )
    .into_bytes();
    out.extend_from_slice(&part);
    out.extend_from_slice(
        format!(
            "\r\n--{boundary}\r\nContent-Type: application/pkcs7-signature; name=\"smime.p7s\"\r\n\
             Content-Transfer-Encoding: base64\r\nContent-Disposition: attachment; filename=\"smime.p7s\"\r\n\r\n"
        )
        .as_bytes(),
    );
    out.extend_from_slice(&base64_lines(&signature));
    out.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    out
}

/// An encrypted block as a letter's only part.
#[uniffi::export]
pub fn encrypted_part(cms: Vec<u8>) -> Vec<u8> {
    let mut out = b"Content-Type: application/pkcs7-mime; smime-type=enveloped-data;\r\n name=\"smime.p7m\"\r\n\
        Content-Transfer-Encoding: base64\r\nContent-Disposition: attachment; filename=\"smime.p7m\"\r\n\r\n"
        .to_vec();
    out.extend_from_slice(&base64_lines(&cms));
    out.extend_from_slice(b"\r\n");
    out
}

fn base64_lines(bytes: &[u8]) -> Vec<u8> {
    use base64::Engine;
    let text = base64::engine::general_purpose::STANDARD.encode(bytes);
    text.as_bytes().chunks(76).collect::<Vec<_>>().join(&b"\r\n"[..])
}

#[cfg(test)]
mod tests {
    use super::*;

    const LETTER: &[u8] = b"From: a@x.test\r\nTo: b@x.test\r\nSubject: Hi\r\n there\r\nMIME-Version: 1.0\r\nContent-Type: text/plain;\r\n charset=\"utf-8\"\r\nContent-Transfer-Encoding: 7bit\r\n\r\nOne\r\nTwo\r\n";

    #[test]
    fn a_signed_letter_gives_back_the_very_bytes() {
        let part = part_of(LETTER).unwrap();
        assert!(part.starts_with(b"Content-Type: text/plain;\r\n charset"));
        assert!(part.ends_with(b"\r\n\r\nOne\r\nTwo\r\n"));
        let raw = with_part(LETTER, &signed_part(part.clone(), vec![7; 300])).unwrap();
        let text = String::from_utf8_lossy(&raw).to_string();
        assert!(text.starts_with("From: a@x.test\r\nTo: b@x.test\r\nSubject: Hi\r\n there\r\nMIME-Version: 1.0\r\nContent-Type: multipart/signed"), "{text}");
        assert_eq!(text.matches("MIME-Version").count(), 1);
        let found = sealed_part(raw.clone()).unwrap();
        assert_eq!(found.content.unwrap(), part);
        assert_eq!(found.cms, vec![7; 300]);
        // The letter still reads as it did, and its signature is not shown as a file.
        let body = crate::mime::parse_body(1, &raw);
        assert_eq!(body.text.unwrap().trim(), "One\r\nTwo");
        assert!(body.attachments.iter().all(|a| crate::mime::is_noise(&a.mime_type)));
    }

    #[test]
    fn bare_line_ends_are_signed_as_mail_ends_them() {
        let raw = b"Subject: x\nContent-Type: multipart/signed; boundary=b1\n\n--b1\nContent-Type: text/plain\n\nHi\n\n--b1\nContent-Type: application/pkcs7-signature\nContent-Transfer-Encoding: base64\n\nAQID\n--b1--\n";
        let found = sealed_part(raw.to_vec()).unwrap();
        assert_eq!(found.content.unwrap(), b"Content-Type: text/plain\r\n\r\nHi\r\n");
        assert_eq!(found.cms, vec![1, 2, 3]);
    }

    #[test]
    fn an_encrypted_letter_is_found_only_when_it_is_the_whole_letter() {
        let raw = with_part(LETTER, &encrypted_part(vec![9; 100])).unwrap();
        assert_eq!(sealed_part(raw).unwrap(), SealedPart { cms: vec![9; 100], content: None });
        let mixed = b"Subject: x\r\nContent-Type: multipart/mixed; boundary=m\r\n\r\n--m\r\nContent-Type: text/html\r\n\r\n<img src=\"http://x.test/\r\n--m\r\nContent-Type: application/pkcs7-mime; name=smime.p7m\r\nContent-Transfer-Encoding: base64\r\n\r\nAQID\r\n--m--\r\n";
        assert!(sealed_part(mixed.to_vec()).is_none());
        assert!(sealed_part(LETTER.to_vec()).is_none());
        let pgp = b"Subject: x\r\nContent-Type: multipart/signed; protocol=\"application/pgp-signature\"; boundary=m\r\n\r\n--m\r\n\r\nHi\r\n--m\r\nContent-Type: application/pgp-signature\r\n\r\nx\r\n--m--\r\n";
        assert!(sealed_part(pgp.to_vec()).is_none());
    }
}
