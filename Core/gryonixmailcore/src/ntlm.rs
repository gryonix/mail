//! NTLMv2 sign-in for HTTP, for Exchange servers that accept nothing else
//! (a university's or company's own server, where Basic is switched off).
//!
//! Three messages ride on one connection: ours (who we are), the server's
//! (a challenge), ours again (the proof that we know the password without
//! sending it). Only what authentication needs: no signing, no sealing.

use base64::Engine as _;
use hmac::{Hmac, Mac};
use md4::{Digest as _, Md4};
use md5::Md5;

const SIGNATURE: &[u8; 8] = b"NTLMSSP\0";

const UNICODE: u32 = 0x0000_0001;
const REQUEST_TARGET: u32 = 0x0000_0004;
const NTLM: u32 = 0x0000_0200;
const ALWAYS_SIGN: u32 = 0x0000_8000;
const EXTENDED_SESSION_SECURITY: u32 = 0x0008_0000;
const TARGET_INFO: u32 = 0x0080_0000;
const BITS_128: u32 = 0x2000_0000;
const BITS_56: u32 = 0x8000_0000;

/// Who is signing in. `DOMAIN\user` and a bare `user` both occur; a user
/// principal name (`user@domain`) is passed whole with no domain.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Creds {
    pub domain: String,
    pub user: String,
    pub password: String,
}

impl Creds {
    pub fn parse(login: &str, password: &str) -> Self {
        let (domain, user) = match login.split_once('\\') {
            Some((d, u)) => (d.to_string(), u.to_string()),
            None => (String::new(), login.to_string()),
        };
        Self { domain, user, password: password.to_string() }
    }
}

fn utf16le(s: &str) -> Vec<u8> {
    s.encode_utf16().flat_map(u16::to_le_bytes).collect()
}

fn hmac_md5(key: &[u8], parts: &[&[u8]]) -> [u8; 16] {
    let mut mac = <Hmac<Md5> as Mac>::new_from_slice(key).expect("HMAC takes any key length");
    for p in parts {
        mac.update(p);
    }
    mac.finalize().into_bytes().into()
}

/// The key everything else is derived from: the password's MD4, then an HMAC
/// over the upper-cased user name and the domain.
pub fn response_key(creds: &Creds) -> [u8; 16] {
    let nt_hash: [u8; 16] = Md4::digest(utf16le(&creds.password)).into();
    let identity = utf16le(&format!("{}{}", creds.user.to_uppercase(), creds.domain));
    hmac_md5(&nt_hash, &[&identity])
}

/// First message: "I would like to sign in with NTLM".
pub fn negotiate() -> Vec<u8> {
    let flags = UNICODE | REQUEST_TARGET | NTLM | ALWAYS_SIGN | EXTENDED_SESSION_SECURITY | TARGET_INFO | BITS_128 | BITS_56;
    let mut m = Vec::with_capacity(32);
    m.extend_from_slice(SIGNATURE);
    m.extend_from_slice(&1u32.to_le_bytes());
    m.extend_from_slice(&flags.to_le_bytes());
    // Empty domain and workstation fields (length, capacity, offset).
    for _ in 0..2 {
        m.extend_from_slice(&[0, 0, 0, 0]);
        m.extend_from_slice(&32u32.to_le_bytes());
    }
    m
}

struct Challenge<'a> {
    server_challenge: [u8; 8],
    target_info: &'a [u8],
}

fn read_challenge(msg: &[u8]) -> Result<Challenge<'_>, String> {
    let bad = || "the server's NTLM challenge is malformed".to_string();
    if msg.len() < 48 || &msg[..8] != SIGNATURE || u32::from_le_bytes(msg[8..12].try_into().unwrap()) != 2 {
        return Err(bad());
    }
    let server_challenge: [u8; 8] = msg[24..32].try_into().unwrap();
    let len = u16::from_le_bytes(msg[40..42].try_into().unwrap()) as usize;
    let off = u32::from_le_bytes(msg[44..48].try_into().unwrap()) as usize;
    let target_info = msg.get(off..off + len).ok_or_else(bad)?;
    Ok(Challenge { server_challenge, target_info })
}

/// The NetBIOS domain name (AV id 2) in an NTLM challenge: the `DOMAIN` of `DOMAIN\\user`.
pub fn netbios_domain(challenge_msg: &[u8]) -> Option<String> {
    let c = read_challenge(challenge_msg).ok()?;
    let t = c.target_info;
    let mut i = 0;
    while i + 4 <= t.len() {
        let id = u16::from_le_bytes([t[i], t[i + 1]]);
        let len = u16::from_le_bytes([t[i + 2], t[i + 3]]) as usize;
        if id == 0 {
            break;
        }
        if id == 2 {
            let raw = t.get(i + 4..i + 4 + len)?;
            let units: Vec<u16> = raw.chunks_exact(2).map(|b| u16::from_le_bytes([b[0], b[1]])).collect();
            return String::from_utf16(&units).ok().filter(|d| !d.is_empty());
        }
        i += 4 + len;
    }
    None
}

/// The server's own clock from its target info (AV id 7), if it gave one:
/// the proof must carry the time the server expects.
fn server_timestamp(target_info: &[u8]) -> Option<[u8; 8]> {
    let mut i = 0;
    while i + 4 <= target_info.len() {
        let id = u16::from_le_bytes([target_info[i], target_info[i + 1]]);
        let len = u16::from_le_bytes([target_info[i + 2], target_info[i + 3]]) as usize;
        if id == 0 {
            return None;
        }
        if id == 7 && len == 8 {
            return target_info.get(i + 4..i + 12).map(|t| t.try_into().unwrap());
        }
        i += 4 + len;
    }
    None
}

/// 100-ns ticks since 1601, little-endian.
fn filetime_now() -> [u8; 8] {
    let unix = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() / 100)
        .unwrap_or(0) as u64;
    (unix + 116_444_736_000_000_000).to_le_bytes()
}

/// The proof, for given inputs. Split out so the specification's own test
/// values can check it.
pub fn proof(creds: &Creds, server_challenge: &[u8; 8], client_challenge: &[u8; 8], time: &[u8; 8], target_info: &[u8]) -> (Vec<u8>, Vec<u8>) {
    let key = response_key(creds);
    let mut temp = vec![1, 1, 0, 0, 0, 0, 0, 0];
    temp.extend_from_slice(time);
    temp.extend_from_slice(client_challenge);
    temp.extend_from_slice(&[0; 4]);
    temp.extend_from_slice(target_info);
    temp.extend_from_slice(&[0; 4]);
    let nt_proof = hmac_md5(&key, &[server_challenge, &temp]);
    let mut nt_response = nt_proof.to_vec();
    nt_response.extend_from_slice(&temp);
    let mut lm_response = hmac_md5(&key, &[server_challenge, client_challenge]).to_vec();
    lm_response.extend_from_slice(client_challenge);
    (nt_response, lm_response)
}

/// Third message, answering the server's challenge.
pub fn authenticate(challenge_msg: &[u8], creds: &Creds) -> Result<Vec<u8>, String> {
    let c = read_challenge(challenge_msg)?;
    let time = server_timestamp(c.target_info).unwrap_or_else(filetime_now);
    let client_challenge: [u8; 8] = rand::random();
    let (nt, lm) = proof(creds, &c.server_challenge, &client_challenge, &time, c.target_info);
    let flags = UNICODE | NTLM | ALWAYS_SIGN | EXTENDED_SESSION_SECURITY | TARGET_INFO | BITS_128 | BITS_56;

    let domain = utf16le(&creds.domain);
    let user = utf16le(&creds.user);
    let workstation = utf16le("GRYONIX");
    let fields = [&lm, &nt, &domain, &user, &workstation];

    let header = 64usize;
    let mut offsets = Vec::new();
    let mut at = header;
    for f in fields {
        offsets.push(at);
        at += f.len();
    }
    let mut m = Vec::with_capacity(at);
    m.extend_from_slice(SIGNATURE);
    m.extend_from_slice(&3u32.to_le_bytes());
    let mut field = |len: usize, off: usize| {
        m.extend_from_slice(&(len as u16).to_le_bytes());
        m.extend_from_slice(&(len as u16).to_le_bytes());
        m.extend_from_slice(&(off as u32).to_le_bytes());
    };
    for (f, off) in fields.iter().zip(&offsets) {
        field(f.len(), *off);
    }
    // Session key: none.
    field(0, at);
    m.extend_from_slice(&flags.to_le_bytes());
    for f in fields {
        m.extend_from_slice(f);
    }
    Ok(m)
}

/// NTLM as a SASL mechanism (IMAP, SMTP): the same messages, passed as lines
/// of base64 in the dialogue instead of in HTTP headers.
pub struct Sasl {
    creds: Creds,
    opened: bool,
}

impl Sasl {
    pub fn new(creds: Creds) -> Self {
        Self { creds, opened: false }
    }

    /// The next message to send, given what the server just said (nothing, for
    /// the first). A challenge that cannot be read is answered with nothing,
    /// which the server ends with a refusal.
    pub fn step(&mut self, challenge: &[u8]) -> Vec<u8> {
        if !self.opened {
            self.opened = true;
            return negotiate();
        }
        authenticate(challenge, &self.creds).unwrap_or_default()
    }
}

/// A minimal server challenge (type 2), for tests of the dialogues.
#[cfg(test)]
pub(crate) fn test_challenge() -> Vec<u8> {
    let mut ch = Vec::new();
    ch.extend_from_slice(SIGNATURE);
    ch.extend_from_slice(&2u32.to_le_bytes());
    ch.extend_from_slice(&[0, 0, 0, 0, 48, 0, 0, 0]);
    ch.extend_from_slice(&0xa288_8205u32.to_le_bytes());
    ch.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
    ch.extend_from_slice(&[0; 8]);
    ch.extend_from_slice(&[0, 0, 0, 0, 48, 0, 0, 0]);
    ch
}

/// The `NTLM <base64>` challenge among the server's `WWW-Authenticate` values.
pub fn challenge_from(headers: &[String]) -> Option<Vec<u8>> {
    headers.iter().find_map(|h| {
        let rest = h.trim().strip_prefix("NTLM ").or_else(|| h.trim().strip_prefix("ntlm "))?;
        base64::engine::general_purpose::STANDARD.decode(rest.trim()).ok()
    })
}

pub fn header(msg: &[u8]) -> String {
    format!("NTLM {}", base64::engine::general_purpose::STANDARD.encode(msg))
}

/// Does a 401 offer NTLM among its ways in (whatever else it offers).
pub fn offers_ntlm(headers: &[String]) -> bool {
    headers.iter().any(|h| h.trim_start().to_ascii_lowercase().starts_with("ntlm"))
}

/// Does a 401 offer NTLM or Negotiate and no Basic: the case this module is for.
pub fn only_ntlm(headers: &[String]) -> bool {
    let all = headers.join(", ").to_lowercase();
    !all.is_empty() && !all.contains("basic") && !all.contains("bearer") && (all.contains("ntlm") || all.contains("negotiate"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(b: &[u8]) -> String {
        b.iter().map(|x| format!("{x:02x}")).collect()
    }

    /// The test values of MS-NLMP §4.2.4 (user "User", domain "Domain", password "Password").
    #[test]
    fn matches_the_specifications_own_values() {
        let creds = Creds { domain: "Domain".into(), user: "User".into(), password: "Password".into() };
        assert_eq!(hex(&response_key(&creds)), "0c868a403bfd7a93a3001ef22ef02e3f");

        let server_challenge = [0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef];
        let client_challenge = [0xaa; 8];
        let target_info: Vec<u8> = [
            &[2u8, 0, 0x0c, 0][..],
            &utf16le("Domain"),
            &[1, 0, 0x0c, 0],
            &utf16le("Server"),
            &[0, 0, 0, 0],
        ]
        .concat();
        let (nt, _) = proof(&creds, &server_challenge, &client_challenge, &[0; 8], &target_info);
        assert_eq!(hex(&nt[..16]), "68cd0ab851e51c96aabc927bebef6a1c");
    }

    #[test]
    fn a_login_splits_into_domain_and_user() {
        assert_eq!(Creds::parse("hds\\anna", "x").domain, "hds");
        assert_eq!(Creds::parse("hds\\anna", "x").user, "anna");
        assert_eq!(Creds::parse("anna@corp.example", "x").domain, "");
        assert_eq!(Creds::parse("anna@corp.example", "x").user, "anna@corp.example");
    }

    #[test]
    fn the_third_message_has_the_fields_where_it_says() {
        // A minimal challenge: signature, type 2, empty target name, flags, challenge, empty target info.
        let mut ch = Vec::new();
        ch.extend_from_slice(SIGNATURE);
        ch.extend_from_slice(&2u32.to_le_bytes());
        ch.extend_from_slice(&[0, 0, 0, 0, 48, 0, 0, 0]);
        ch.extend_from_slice(&0xa288_8205u32.to_le_bytes());
        ch.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
        ch.extend_from_slice(&[0; 8]);
        ch.extend_from_slice(&[0, 0, 0, 0, 48, 0, 0, 0]);
        let creds = Creds { domain: "hds".into(), user: "anna".into(), password: "pw".into() };
        let m = authenticate(&ch, &creds).unwrap();
        assert_eq!(&m[..8], SIGNATURE);
        let user_len = u16::from_le_bytes(m[36..38].try_into().unwrap()) as usize;
        let user_off = u32::from_le_bytes(m[40..44].try_into().unwrap()) as usize;
        assert_eq!(&m[user_off..user_off + user_len], utf16le("anna").as_slice());
        assert!(authenticate(b"junk", &creds).is_err());
    }

    #[test]
    fn the_domain_is_read_from_the_challenge() {
        let utf16 = |t: &str| t.encode_utf16().flat_map(|u| u.to_le_bytes()).collect::<Vec<u8>>();
        let mut info = Vec::new();
        for (id, text) in [(2u16, "HDS"), (3u16, "exch.hds.local")] {
            let v = utf16(text);
            info.extend_from_slice(&id.to_le_bytes());
            info.extend_from_slice(&(v.len() as u16).to_le_bytes());
            info.extend_from_slice(&v);
        }
        info.extend_from_slice(&[0, 0, 0, 0]);
        let mut msg = vec![0u8; 48];
        msg[..8].copy_from_slice(b"NTLMSSP\0");
        msg[8..12].copy_from_slice(&2u32.to_le_bytes());
        msg[40..42].copy_from_slice(&(info.len() as u16).to_le_bytes());
        msg[44..48].copy_from_slice(&48u32.to_le_bytes());
        msg.extend_from_slice(&info);
        assert_eq!(netbios_domain(&msg).as_deref(), Some("HDS"));
        assert_eq!(netbios_domain(b"garbage"), None);
    }

    #[test]
    fn ntlm_among_other_ways_is_noticed() {
        let h = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(offers_ntlm(&h(&["Negotiate", "NTLM", "Basic realm=\"x\""])));
        assert!(!offers_ntlm(&h(&["Basic realm=\"x\""])));
        assert!(!only_ntlm(&h(&["Negotiate", "NTLM", "Basic realm=\"x\""])));
    }
}
