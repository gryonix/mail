//! CalDAV (RFC 4791) — the third wire protocol of the engine, for calendars.
//!
//! CalDAV is WebDAV: HTTP with extra verbs (`PROPFIND`, `REPORT`) and XML
//! bodies, and a calendar event is one `.ics` file at an address the server
//! chose. Like `jmap.rs` this file knows only its own protocol: what the app
//! shows, the cache and the repeat rules live elsewhere (`calendar.rs`,
//! `store.rs`, `ical.rs`).
//!
//! Signing in is Basic (the account's login, else its address) or, when the
//! secret is an access token, Bearer. Redirects are followed by hand, because
//! the DAV verbs and their bodies have to survive them (`reqwest` turns a
//! redirected `PROPFIND` into a `GET`) and because the password is sent only
//! where the person pointed it.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use reqwest::{Method, Url};
use roxmltree::{Document, Node};

use crate::error::MailError;
use crate::model::AccountConfig;

pub(crate) const DAV: &str = "DAV:";
const CALDAV: &str = "urn:ietf:params:xml:ns:caldav";
const APPLE: &str = "http://apple.com/ns/ical/";
const CALSERVER: &str = "http://calendarserver.org/ns/";
const OWNCLOUD: &str = "http://owncloud.org/ns";

/// Starts the message of the error a write gives when the event on the server
/// is no longer the one the caller saw (HTTP 412).
pub const CONFLICT: &str = "conflict: ";

const WAIT: Duration = Duration::from_secs(30);
const MAX_REDIRECTS: usize = 6;

/// Where on a server a CalDAV service is usually to be found, in the order
/// tried: the standard (RFC 6764), then what the common servers use.
const PROBES: [&str; 6] = ["/.well-known/caldav", "/dav/cal", "/remote.php/dav", "/dav.php", "/SOGo/dav", "/"];

/// What of a DAV server is looked for: the calendars, or the address books (`carddav.rs`), which are
/// found in the same way under other names.
pub(crate) struct Service {
    pub probes: &'static [&'static str],
    pub home_ns: &'static str,
    pub home_name: &'static str,
    pub home_body: &'static str,
    pub home_of_principal_body: &'static str,
    /// For the errors.
    pub what: &'static str,
}

const CALENDARS: Service = Service {
    probes: &PROBES,
    home_ns: CALDAV,
    home_name: "calendar-home-set",
    home_body: HOME_BODY,
    home_of_principal_body: HOME_OF_PRINCIPAL_BODY,
    what: "calendar",
};

pub struct Client {
    http: reqwest::Client,
    auth: String,
    /// The host the person's settings point at: the one the password may be sent to
    /// (and to hosts of the same site).
    site: String,
    /// Where the account's calendars are (`calendar-home-set`); also what the
    /// addresses the server gives (`/dav/cal/me/work/`) are relative to.
    home: Url,
    service: &'static Service,
    /// A guessed address that may be only the domain's website: the password is kept back until it asks for one.
    unasked: Arc<AtomicBool>,
}

/// A calendar of the account, as the server describes it.
#[derive(Debug, Clone, PartialEq)]
pub struct RemoteCalendar {
    /// Its address's path: what the app calls it.
    pub id: String,
    pub url: String,
    pub name: String,
    /// `#RRGGBB`, or empty when the server gives none.
    pub color: String,
    pub read_only: bool,
    /// Changes whenever anything in the calendar does (not every server has one).
    pub ctag: String,
    pub sync_token: String,
    pub order: i64,
    /// Holds events (`VEVENT`).
    pub events: bool,
    /// Holds reminders (`VTODO`): a list of the Reminders kind.
    pub todos: bool,
}

/// One person a calendar is shared with.
#[derive(Debug, Clone, PartialEq)]
pub struct Sharee {
    /// Their address, without `mailto:`.
    pub address: String,
    pub name: String,
    /// `accepted`, `invited`, `declined` or `invalid`.
    pub status: String,
    pub read_only: bool,
}

/// What a server says about a calendar's sharing.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SharingInfo {
    /// The server speaks CalendarServer sharing (Nextcloud, iCloud, Radicale-like Sabre servers, Apple's own).
    pub supported: bool,
    /// ... and can make the calendar public at a link.
    pub publish_supported: bool,
    /// The calendar is somebody else's, shared with this account.
    pub shared_with_me: bool,
    /// Who owns it (an address or a principal path), when the server says.
    pub owner: String,
    /// The public link, empty when the calendar is not public.
    pub public_url: String,
    pub people: Vec<Sharee>,
}

/// One event file on the server.
#[derive(Debug, Clone, PartialEq)]
pub struct Resource {
    /// The path of its address.
    pub href: String,
    pub etag: String,
    pub ics: String,
}

/// What a write has to match on the server first.
#[derive(Debug, Clone, Copy)]
pub enum Cond<'a> {
    /// Nothing may be at the address yet (`If-None-Match: *`).
    Create,
    /// The file must still be the version with this `ETag`.
    Match(&'a str),
}

pub(crate) struct Reply {
    pub status: u16,
    url: Url,
    pub etag: String,
    pub body: String,
    /// The `DAV` header: what the server says it can do.
    dav: String,
}

// MARK: - XML

/// One property of a response, flattened: DAV values are shaped differently
/// but all this client asks of them is text, names and `href`s.
#[derive(Debug, Clone, Default)]
pub struct Prop {
    pub ns: String,
    pub name: String,
    /// All the text inside.
    pub text: String,
    /// The local names of the elements inside, lower case (`privilege` → `write`, …).
    pub inner: Vec<String>,
    /// The `name` attributes of the elements inside (`<comp name="VEVENT"/>`).
    pub names: Vec<String>,
    /// The first `href` inside.
    pub href: String,
}

#[derive(Debug, Clone, Default)]
pub struct Resp {
    pub href: String,
    /// The status of the whole response (a missing resource), 0 if none.
    pub status: u16,
    /// The properties the server did give (status 2xx).
    pub props: Vec<Prop>,
}

impl Resp {
    pub fn prop(&self, ns: &str, name: &str) -> Option<&Prop> {
        self.props.iter().find(|p| p.ns == ns && p.name == name)
    }
}

fn is(n: Node, ns: &str, name: &str) -> bool {
    n.is_element() && n.tag_name().name() == name && n.tag_name().namespace() == Some(ns)
}

fn text_of(n: Node) -> String {
    n.descendants().filter(|d| d.is_text()).filter_map(|d| d.text()).collect::<String>()
}

fn status_code(line: &str) -> u16 {
    line.split_whitespace().nth(1).and_then(|c| c.parse().ok()).unwrap_or(0)
}

fn prop_of(n: Node) -> Prop {
    let mut inner = Vec::new();
    let mut names = Vec::new();
    let mut href = String::new();
    for d in n.descendants().skip(1).filter(|d| d.is_element()) {
        inner.push(d.tag_name().name().to_ascii_lowercase());
        if let Some(v) = d.attribute("name") {
            names.push(v.to_string());
        }
        if href.is_empty() && is(d, DAV, "href") {
            href = text_of(d).trim().to_string();
        }
    }
    Prop {
        ns: n.tag_name().namespace().unwrap_or("").to_string(),
        name: n.tag_name().name().to_string(),
        text: text_of(n).trim().to_string(),
        inner,
        names,
        href,
    }
}

/// The responses of a 207 Multi-Status body.
pub fn parse_multistatus(text: &str) -> Result<Vec<Resp>, MailError> {
    let doc = Document::parse(text).map_err(|e| MailError::Protocol { message: format!("the calendar server's answer is not XML ({e})") })?;
    let root = doc.root_element();
    if !is(root, DAV, "multistatus") {
        return Err(MailError::Protocol { message: "the calendar server did not answer with a multistatus".into() });
    }
    let mut out = Vec::new();
    for r in root.children().filter(|c| is(*c, DAV, "response")) {
        let mut resp = Resp::default();
        for c in r.children().filter(|c| c.is_element()) {
            if is(c, DAV, "href") && resp.href.is_empty() {
                resp.href = text_of(c).trim().to_string();
            } else if is(c, DAV, "status") {
                resp.status = status_code(&text_of(c));
            } else if is(c, DAV, "propstat") {
                let status = c.children().find(|s| is(*s, DAV, "status")).map(|s| status_code(&text_of(s))).unwrap_or(200);
                if !(200..300).contains(&status) {
                    continue;
                }
                for prop in c.children().filter(|p| is(*p, DAV, "prop")) {
                    resp.props.extend(prop.children().filter(|p| p.is_element()).map(prop_of));
                }
            }
        }
        out.push(resp);
    }
    Ok(out)
}

pub(crate) fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

fn stamp(unix: i64) -> String {
    crate::ical::wall_in(unix, crate::ical::Zone::Utc).format("%Y%m%dT%H%M%SZ").to_string()
}

fn query_body(from: i64, to: i64, expand: bool) -> String {
    let data = if expand {
        format!("<c:calendar-data><c:expand start=\"{}\" end=\"{}\"/></c:calendar-data>", stamp(from), stamp(to))
    } else {
        "<c:calendar-data/>".to_string()
    };
    format!(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<c:calendar-query xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\">\
<d:prop><d:getetag/>{data}</d:prop>\
<c:filter><c:comp-filter name=\"VCALENDAR\"><c:comp-filter name=\"VEVENT\">\
<c:time-range start=\"{}\" end=\"{}\"/>\
</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>",
        stamp(from),
        stamp(to)
    )
}

const TODO_QUERY_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<c:calendar-query xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\">\
<d:prop><d:getetag/><c:calendar-data/></d:prop>\
<c:filter><c:comp-filter name=\"VCALENDAR\"><c:comp-filter name=\"VTODO\"/></c:comp-filter></c:filter></c:calendar-query>";

fn multiget_body(hrefs: &[String]) -> String {
    let list: String = hrefs.iter().map(|h| format!("<d:href>{}</d:href>", xml_escape(h))).collect();
    format!(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<c:calendar-multiget xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\">\
<d:prop><d:getetag/><c:calendar-data/></d:prop>{list}</c:calendar-multiget>"
    )
}

const HOME_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\">\
<d:prop><d:current-user-principal/><c:calendar-home-set/></d:prop></d:propfind>";

const HOME_OF_PRINCIPAL_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\">\
<d:prop><c:calendar-home-set/></d:prop></d:propfind>";

const CALENDARS_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\" \
xmlns:a=\"http://apple.com/ns/ical/\" xmlns:cs=\"http://calendarserver.org/ns/\">\
<d:prop><d:resourcetype/><d:displayname/><a:calendar-color/><a:calendar-order/>\
<c:supported-calendar-component-set/><d:current-user-privilege-set/><cs:getctag/><d:sync-token/>\
</d:prop></d:propfind>";

const SHARING_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\" xmlns:cs=\"http://calendarserver.org/ns/\" xmlns:oc=\"http://owncloud.org/ns\"><d:prop><d:resourcetype/><d:owner/>\
<cs:invite/><oc:invite/><cs:publish-url/><cs:shared-url/><cs:allowed-sharing-modes/></d:prop></d:propfind>";

const INVITE_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\" xmlns:cs=\"http://calendarserver.org/ns/\"><d:prop><cs:invite/></d:prop></d:propfind>";

const ETAG_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\"><d:prop><d:getetag/></d:prop></d:propfind>";

// MARK: - Errors

/// A failed request, with the cause that `reqwest` keeps behind its own words
/// ("error sending request") put in front: the refused certificate is the one
/// a person can act on.
fn http_error(e: reqwest::Error) -> MailError {
    use std::error::Error as _;
    let mut text = e.to_string();
    let mut cause = e.source();
    while let Some(c) = cause {
        text.push_str(": ");
        text.push_str(&c.to_string());
        cause = c.source();
    }
    if text.contains("certificate") || text.contains("UnknownIssuer") || text.contains("NotValid") {
        return MailError::Network {
            message: format!("the server's certificate is not trusted ({text}); if the server is yours, trust its certificate in the mailbox settings"),
        };
    }
    MailError::Network { message: text }
}

pub(crate) fn status_error(status: u16, what: &str) -> MailError {
    match status {
        401 => MailError::Auth { message: format!("{what}: the server refused the login or password") },
        403 => MailError::Auth { message: format!("{what}: the server does not allow this") },
        404 | 410 => MailError::NotFound { what: what.to_string() },
        412 => MailError::Protocol { message: format!("{CONFLICT}{what}: the event was changed on the server meanwhile") },
        500..=599 => MailError::Network { message: format!("{what}: the server answered {status}") },
        _ => MailError::Protocol { message: format!("{what}: the server answered {status}") },
    }
}

/// Whether `e` is what a write gives when the event changed on the server meanwhile.
#[cfg(test)]
pub fn is_conflict(e: &MailError) -> bool {
    matches!(e, MailError::Protocol { message } if message.starts_with(CONFLICT))
}

/// A stored ETag as a header value: quoted, as the protocol wants (some
/// servers list them bare).
pub(crate) fn etag_header(etag: &str) -> String {
    let t = etag.trim();
    if t.starts_with('"') || t.starts_with("W/") { t.to_string() } else { format!("\"{t}\"") }
}

// MARK: - Addresses

/// Whether nobody named this address as a server: it is only the domain of the mail address or of the mail server.
fn is_website(config: &AccountConfig, start: &Url) -> bool {
    let host = start.host_str().unwrap_or_default();
    let domain = config.email.rsplit_once('@').map(|(_, d)| d.trim().to_ascii_lowercase()).unwrap_or_default();
    let imap = config.imap_host.trim().to_ascii_lowercase();
    let named = Url::parse(&with_scheme(&config.jmap_url)).ok().and_then(|u| u.host_str().map(str::to_string));
    host != imap && named.as_deref() != Some(host)
        && (host == domain || parent_domains(&domain).iter().chain(&parent_domains(&imap)).any(|p| p == host))
}

/// Whether two hosts are one site: the same, or sharing their last two names
/// (`caldav.icloud.com` and `p12-caldav.icloud.com`). An address of numbers or
/// a one-word name is only itself.
fn same_site(a: &str, b: &str) -> bool {
    let (a, b) = (a.to_ascii_lowercase(), b.to_ascii_lowercase());
    if a == b {
        return true;
    }
    let tail = |h: &str| -> Option<String> {
        let numeric = h.chars().all(|c| c.is_ascii_digit() || c == '.');
        if numeric { None } else { crate::netpolicy::registered(h) }
    };
    matches!((tail(&a), tail(&b)), (Some(x), Some(y)) if x == y)
}

pub(crate) fn with_scheme(s: &str) -> String {
    let t = s.trim();
    if t.contains("://") { t.to_string() } else { format!("https://{t}") }
}

/// The servers to look for a calendar on, in the order to try them: what the
/// person typed if anything, else the provider the address belongs to, else the
/// servers the account already names and its domain.
pub fn candidates(config: &AccountConfig, server: Option<&str>) -> Vec<Url> {
    let mut out: Vec<Url> = Vec::new();
    let mut add = |s: &str| {
        if let Ok(u) = Url::parse(&with_scheme(s)) {
            if u.host_str().is_some() && !out.contains(&u) {
                out.push(u);
            }
        }
    };
    if let Some(s) = server.map(str::trim).filter(|s| !s.is_empty()) {
        add(s);
        return out;
    }
    let domain = config.email.rsplit_once('@').map(|(_, d)| d.trim().to_ascii_lowercase()).unwrap_or_default();
    let is_domain = |names: &[&str]| names.iter().any(|n| domain == *n);
    if is_domain(&["icloud.com", "me.com", "mac.com"]) {
        add("https://caldav.icloud.com");
    } else if is_domain(&["fastmail.com", "fastmail.fm", "messagingengine.com"]) {
        add("https://caldav.fastmail.com");
    } else if domain.starts_with("yahoo.") || is_domain(&["ymail.com", "rocketmail.com"]) {
        add("https://caldav.calendar.yahoo.com");
    } else {
        // A JMAP or Exchange account names its server; so does an IMAP one.
        let named = config.jmap_url.trim();
        if !named.is_empty() {
            if let Ok(u) = Url::parse(&with_scheme(named)) {
                if let Some(host) = u.host_str() {
                    let port = u.port().map(|p| format!(":{p}")).unwrap_or_default();
                    add(&format!("{}://{host}{port}", u.scheme()));
                }
            }
        }
        if !config.imap_host.trim().is_empty() {
            add(&format!("https://{}", config.imap_host.trim()));
        }
        if !domain.is_empty() {
            add(&format!("https://{domain}"));
        }
        // A school or company often has mail on a sub-domain (`student.example.de`) while the
        // calendar lives on the main site: look at the parents of both names too.
        for name in [domain.as_str(), config.imap_host.trim()] {
            for parent in parent_domains(name) {
                add(&format!("https://{parent}"));
            }
        }
    }
    out
}

/// Whether the account's domain (or the mail server's) runs Exchange: its Autodiscover or EWS
/// address answers 401 and asks for Windows-style sign-in, which no other server does.
pub const EXCHANGE_NO_CALDAV: &str = "This server is Microsoft Exchange. Exchange has no CalDAV calendar; its calendar is read through EWS.";

/// The host that showed itself to be Exchange for this account, if any.
pub async fn exchange_host(config: &AccountConfig) -> Option<String> {
    let http = build_http(config).ok()?;
    exchange_host_with(&http, config).await
}

async fn exchange_host_with(http: &reqwest::Client, config: &AccountConfig) -> Option<String> {
    let domain = config.email.rsplit_once('@').map(|(_, d)| d.trim().to_ascii_lowercase()).unwrap_or_default();
    let mut names: Vec<String> = Vec::new();
    for name in [domain.as_str(), config.imap_host.trim()] {
        if name.is_empty() {
            continue;
        }
        let mut all = vec![name.to_string()];
        all.extend(parent_domains(name));
        for n in all {
            if !names.contains(&n) {
                names.push(n);
            }
        }
    }
    for n in names {
        for url in [
            format!("https://autodiscover.{n}/autodiscover/autodiscover.xml"),
            format!("https://{n}/autodiscover/autodiscover.xml"),
            format!("https://{n}/EWS/Exchange.asmx"),
        ] {
            let Ok(resp) = http.get(&url).timeout(Duration::from_secs(6)).send().await else { continue };
            let challenge = resp.headers().get_all("www-authenticate").iter().filter_map(|v| v.to_str().ok()).any(|v| {
                let v = v.to_ascii_lowercase();
                v.starts_with("negotiate") || v.starts_with("ntlm")
            });
            if resp.status().as_u16() == 401 && challenge {
                return Url::parse(&url).ok().and_then(|u| u.host_str().map(str::to_string));
            }
        }
    }
    None
}

/// Addresses where an Exchange's web side usually lives for this mailbox: the mail server named in
/// the settings is often only its IMAP door, and EWS answers on `webmail.` / `autodiscover.`.
pub fn exchange_ews_guesses(config: &AccountConfig) -> Vec<String> {
    let domain = config.email.rsplit_once('@').map(|(_, d)| d.trim().to_ascii_lowercase()).unwrap_or_default();
    let mut names: Vec<String> = Vec::new();
    for name in [domain.as_str(), config.imap_host.trim()] {
        if name.is_empty() {
            continue;
        }
        let mut all = vec![name.to_string()];
        all.extend(parent_domains(name));
        for n in all {
            if !names.contains(&n) {
                names.push(n);
            }
        }
    }
    let mut out: Vec<String> = Vec::new();
    for n in &names {
        for prefix in ["webmail.", "autodiscover.", "owa.", "exchange.", ""] {
            let url = format!("https://{prefix}{n}/ews/exchange.asmx");
            if !out.contains(&url) {
                out.push(url);
            }
        }
    }
    out
}

/// `a.b.example.de` → `b.example.de`, `example.de` — never a bare top-level name.
pub(crate) fn parent_domains(name: &str) -> Vec<String> {
    let labels: Vec<&str> = name.trim().trim_end_matches('.').split('.').filter(|l| !l.is_empty()).collect();
    (1..labels.len().saturating_sub(1)).map(|i| labels[i..].join("."))
        // "co.uk" is nobody's: `mail.co.uk` would be handed the password of everybody under it.
        .filter(|d| crate::netpolicy::registered(d).is_some())
        .collect()
}

/// The path of an address, which is what the app keeps and what the server's
/// own answers are relative to.
pub(crate) fn path_of(u: &Url) -> String {
    u.path().to_string()
}

pub(crate) fn same_path(a: &str, b: &str) -> bool {
    a.trim_end_matches('/') == b.trim_end_matches('/')
}

// MARK: - The connection

fn build_http(config: &AccountConfig) -> Result<reqwest::Client, MailError> {
    let mut builder = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .user_agent("gryonixMail")
        .redirect(reqwest::redirect::Policy::none());
    // A server whose certificate the person chose to trust.
    if !config.trusted_cert.is_empty() {
        builder = builder.use_preconfigured_tls(crate::tls::client_config(&config.trusted_cert));
    }
    builder.build().map_err(http_error)
}

fn auth_header(config: &AccountConfig, secret: &str) -> String {
    match crate::auth::oauth_token(secret) {
        Some(t) => format!("Bearer {t}"),
        None => {
            let login = if config.login.is_empty() { &config.email } else { &config.login };
            format!("Basic {}", base64::engine::general_purpose::STANDARD.encode(format!("{login}:{secret}")))
        }
    }
}

impl Client {
    /// A client for a calendar home found earlier: no network.
    pub fn with_home(config: &AccountConfig, secret: &str, home: &str) -> Result<Self, MailError> {
        let home = Url::parse(home).map_err(|_| MailError::Protocol { message: format!("not a calendar address: {home}") })?;
        Ok(Self {
            http: build_http(config)?,
            auth: auth_header(config, secret),
            site: home.host_str().unwrap_or_default().to_string(),
            home,
            service: &CALENDARS,
            unasked: Default::default(),
        })
    }

    /// Find where the account's calendars are. The login is checked on the way:
    /// a wrong password is a 401 on the first probe.
    pub async fn discover(config: &AccountConfig, secret: &str, server: Option<&str>) -> Result<Self, MailError> {
        let starts = candidates(config, server);
        if starts.is_empty() {
            return Err(MailError::Protocol { message: "no calendar server address to look at: enter the server address".into() });
        }
        let (refused, unreachable) = match Self::look(config, secret, &starts, &CALENDARS).await? {
            Ok(found) => return Ok(found),
            Err(why) => why,
        };
        if let Some(e) = refused {
            return Err(e);
        }
        let http = build_http(config)?;
        // Microsoft Exchange has no CalDAV at all: say so, instead of a DNS error for a made-up address.
        if exchange_host_with(&http, config).await.is_some() {
            return Err(MailError::Protocol { message: EXCHANGE_NO_CALDAV.into() });
        }
        if let Some(e) = unreachable {
            return Err(e);
        }
        Err(MailError::NotFound { what: format!("a calendar server at {}", starts.iter().filter_map(|u| u.host_str()).collect::<Vec<_>>().join(", ")) })
    }

    /// The first of the servers that has the service; else who refused the login and who did not answer.
    #[allow(clippy::type_complexity)]
    pub(crate) async fn look(
        config: &AccountConfig,
        secret: &str,
        starts: &[Url],
        service: &'static Service,
    ) -> Result<Result<Self, (Option<MailError>, Option<MailError>)>, MailError> {
        let http = build_http(config)?;
        let auth = auth_header(config, secret);
        let mut refused: Option<MailError> = None;
        let mut unreachable: Option<MailError> = None;
        for start in starts {
            let probe = Self { http: http.clone(), auth: auth.clone(), site: start.host_str().unwrap_or_default().to_string(), home: start.clone(), service, unasked: Arc::new(AtomicBool::new(is_website(config, start))) };
            match probe.find_home(start).await {
                Ok(home) => return Ok(Ok(Self { home, ..probe })),
                Err(e @ MailError::Auth { .. }) => refused = Some(e),
                Err(e @ MailError::Network { .. }) => unreachable = Some(e),
                Err(_) => {}
            }
        }
        Ok(Err((refused, unreachable)))
    }

    /// The calendar home of the account on one server: the standard address
    /// first, then where the usual servers keep theirs.
    async fn find_home(&self, start: &Url) -> Result<Url, MailError> {
        let mut places: Vec<Url> = Vec::new();
        // An address with a path is where the person said the service is.
        if !start.path().trim_matches('/').is_empty() {
            places.push(start.clone());
        }
        for p in self.service.probes {
            if let Ok(u) = start.join(p) {
                places.push(u);
            }
        }
        let mut last: Option<MailError> = None;
        for place in places {
            match self.home_at(&place).await {
                Ok(home) => return Ok(home),
                // The login is wrong, or the server is not there: more probes will not help.
                Err(e @ (MailError::Auth { .. } | MailError::Network { .. })) => return Err(e),
                Err(e) => last = Some(e),
            }
        }
        Err(last.unwrap_or(MailError::NotFound { what: "a calendar home".into() }))
    }

    /// Ask one address for the account's calendar home, directly or by way of
    /// the principal it names.
    async fn home_at(&self, url: &Url) -> Result<Url, MailError> {
        let (at, resps) = self.multistatus("PROPFIND", url, "0", self.service.home_body, &format!("{} discovery", self.service.what)).await?;
        let mut principal: Option<Url> = None;
        for r in &resps {
            if let Some(h) = r.prop(self.service.home_ns, self.service.home_name).map(|p| p.href.as_str()).filter(|h| !h.is_empty()) {
                return at.join(h).map_err(MailError::protocol);
            }
            if let Some(h) = r.prop(DAV, "current-user-principal").map(|p| p.href.as_str()).filter(|h| !h.is_empty()) {
                principal = at.join(h).ok();
            }
        }
        let principal = principal.ok_or_else(|| MailError::NotFound { what: "the account's principal".into() })?;
        let (at, resps) = self.multistatus("PROPFIND", &principal, "0", self.service.home_of_principal_body, &format!("{} discovery", self.service.what)).await?;
        resps
            .iter()
            .filter_map(|r| r.prop(self.service.home_ns, self.service.home_name))
            .map(|p| p.href.as_str())
            .find(|h| !h.is_empty())
            .and_then(|h| at.join(h).ok())
            .ok_or_else(|| MailError::NotFound { what: format!("the account's {} home", self.service.what) })
    }

    pub fn home(&self) -> String {
        self.home.to_string()
    }

    pub(crate) fn url_of(&self, href: &str) -> Result<Url, MailError> {
        self.home.join(href).map_err(|_| MailError::Protocol { message: format!("not an address: {href}") })
    }

    /// One request, redirects followed by hand with the verb and body kept.
    pub(crate) async fn send(&self, method: &str, url: &Url, headers: &[(&str, String)], body: Option<String>) -> Result<Reply, MailError> {
        let mut method = Method::from_bytes(method.as_bytes()).map_err(MailError::protocol)?;
        let mut url = url.clone();
        let mut body = body;
        for _ in 0..=MAX_REDIRECTS + 1 {
            let unasked = self.unasked.load(Ordering::Relaxed);
            let mut req = self.http.request(method.clone(), url.clone()).timeout(WAIT);
            // The password goes only to this site.
            if url.host_str().is_some_and(|h| same_site(&self.site, h)) {
                crate::netpolicy::check(url.as_str())?;
                if !unasked {
                    req = req.header("Authorization", &self.auth);
                }
            }
            for (k, v) in headers {
                req = req.header(*k, v);
            }
            if let Some(b) = &body {
                req = req.body(b.clone());
            }
            let resp = req.send().await.map_err(http_error)?;
            let status = resp.status().as_u16();
            if matches!(status, 301 | 302 | 303 | 307 | 308) {
                let next = resp
                    .headers()
                    .get(reqwest::header::LOCATION)
                    .and_then(|v| v.to_str().ok())
                    .and_then(|l| url.join(l).ok())
                    .ok_or_else(|| MailError::Protocol { message: format!("the server redirected ({status}) without saying where") })?;
                if url.scheme() == "https" && next.scheme() != "https" {
                    return Err(MailError::Network { message: "the server redirected to an unencrypted address".into() });
                }
                if status == 303 {
                    method = Method::GET;
                    body = None;
                }
                url = next;
                continue;
            }
            // It asks for a sign-in, or it is a calendar server that also speaks to strangers.
            if unasked && matches!(status, 401 | 207) && url.host_str().is_some_and(|h| same_site(&self.site, h)) {
                self.unasked.store(false, Ordering::Relaxed);
                continue;
            }
            let etag = resp.headers().get(reqwest::header::ETAG).and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
            let dav = resp.headers().get("DAV").and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
            let final_url = resp.url().clone();
            let text = resp.text().await.map_err(http_error)?;
            return Ok(Reply { status, url: final_url, etag, body: text, dav });
        }
        Err(MailError::Protocol { message: "the server redirected too many times".into() })
    }

    /// A DAV request that must be answered with 207; returns where it was
    /// finally answered (what relative addresses in the answer are relative to).
    pub(crate) async fn multistatus(&self, method: &str, url: &Url, depth: &str, body: &str, what: &str) -> Result<(Url, Vec<Resp>), MailError> {
        let headers = [("Content-Type", "application/xml; charset=utf-8".to_string()), ("Depth", depth.to_string())];
        let reply = self.send(method, url, &headers, Some(body.to_string())).await?;
        if reply.status != 207 {
            return Err(status_error(reply.status, what));
        }
        Ok((reply.url.clone(), parse_multistatus(&reply.body)?))
    }

    // MARK: Calendars

    /// The calendars of the account that can hold events.
    pub async fn calendars(&self) -> Result<Vec<RemoteCalendar>, MailError> {
        let (at, resps) = self.multistatus("PROPFIND", &self.home, "1", CALENDARS_BODY, "calendar list").await?;
        Ok(calendars_of(&at, &resps))
    }

    // MARK: Events

    /// The event files that touch `from..to`. With `expand` the server writes
    /// the repeats out itself (one `VEVENT` per occurrence), without it the
    /// files come whole.
    pub async fn query(&self, calendar_url: &str, from: i64, to: i64, expand: bool) -> Result<Vec<Resource>, MailError> {
        self.run_query(calendar_url, &query_body(from, to, expand)).await
    }

    /// Every reminder file of a list, done or not.
    pub async fn query_todos(&self, calendar_url: &str) -> Result<Vec<Resource>, MailError> {
        self.run_query(calendar_url, TODO_QUERY_BODY).await
    }

    async fn run_query(&self, calendar_url: &str, body: &str) -> Result<Vec<Resource>, MailError> {
        let url = self.url_of(calendar_url)?;
        let (at, resps) = self.multistatus("REPORT", &url, "1", body, "calendar query").await?;
        let mut out = resources_of(&at, &resps);
        // A server may list the files and keep their content back: ask for those.
        let missing: Vec<String> = out.iter().filter(|r| r.ics.is_empty()).map(|r| r.href.clone()).collect();
        if !missing.is_empty() {
            out.retain(|r| !r.ics.is_empty());
            let (at, resps) = self.multistatus("REPORT", &url, "1", &multiget_body(&missing), "calendar multiget").await?;
            out.extend(resources_of(&at, &resps).into_iter().filter(|r| !r.ics.is_empty()));
        }
        Ok(out)
    }

    /// A new list of reminders (or a calendar of events) in the account's home.
    pub async fn make_calendar(&self, name: &str, color: &str, todos: bool) -> Result<String, MailError> {
        let slug: String = (0..8).map(|_| format!("{:02x}", rand::random::<u8>())).collect();
        let url = self.home.join(&format!("{slug}/")).map_err(MailError::protocol)?;
        let component = if todos { "VTODO" } else { "VEVENT" };
        let color_xml = if color.is_empty() {
            String::new()
        } else {
            format!("<a:calendar-color xmlns:a=\"http://apple.com/ns/ical/\">{}</a:calendar-color>", xml_escape(color))
        };
        let body = format!(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<c:mkcalendar xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><d:set><d:prop>\
<d:displayname>{}</d:displayname>{color_xml}\
<c:supported-calendar-component-set><c:comp name=\"{component}\"/></c:supported-calendar-component-set>\
</d:prop></d:set></c:mkcalendar>",
            xml_escape(name)
        );
        let reply = self.send("MKCALENDAR", &url, &[("Content-Type", "application/xml; charset=utf-8".to_string())], Some(body)).await?;
        if (200..300).contains(&reply.status) {
            Ok(path_of(&url))
        } else {
            Err(status_error(reply.status, "list"))
        }
    }

    /// Remove a whole calendar or list.
    pub async fn remove_calendar(&self, calendar_url: &str) -> Result<(), MailError> {
        self.delete(calendar_url, "").await
    }

    /// Change a calendar's name and colour on the server (`PROPPATCH`). An empty `color` leaves the colour.
    pub async fn update_calendar(&self, calendar_url: &str, name: &str, color: &str) -> Result<(), MailError> {
        let url = self.url_of(calendar_url)?;
        let color_xml = if color.is_empty() {
            String::new()
        } else {
            format!("<a:calendar-color>{}FF</a:calendar-color>", xml_escape(color.trim_end_matches("FF")))
        };
        let body = format!(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propertyupdate xmlns:d=\"DAV:\" xmlns:a=\"http://apple.com/ns/ical/\"><d:set><d:prop>\
<d:displayname>{}</d:displayname>{color_xml}</d:prop></d:set></d:propertyupdate>",
            xml_escape(name)
        );
        let headers = [("Content-Type", "application/xml; charset=utf-8".to_string())];
        let reply = self.send("PROPPATCH", &url, &headers, Some(body)).await?;
        match reply.status {
            200 | 204 => Ok(()),
            207 => {
                // The server answers for each property: the name has to be among those it took.
                let done = parse_multistatus(&reply.body)?.iter().any(|r| r.prop(DAV, "displayname").is_some());
                if done {
                    Ok(())
                } else {
                    Err(MailError::Protocol { message: "the server does not allow changes to this calendar".into() })
                }
            }
            403 => Err(MailError::Protocol { message: "the server does not allow changes to this calendar".into() }),
            s => Err(status_error(s, "renaming the calendar")),
        }
    }

    /// What the server says about the calendar's sharing: whom it is shared with, whether it is somebody
    /// else's, whether it is public. A server without sharing answers with `supported: false`.
    pub async fn sharing(&self, calendar_url: &str) -> Result<SharingInfo, MailError> {
        let url = self.url_of(calendar_url)?;
        let options = self.send("OPTIONS", &url, &[], None).await?;
        let dav = options.dav.to_ascii_lowercase();
        let supported = dav.contains("calendarserver-sharing") || dav.contains("oc-resource-sharing");
        let mut info = SharingInfo { supported, publish_supported: supported, ..Default::default() };
        if !supported {
            return Ok(info);
        }
        let headers = [("Content-Type", "application/xml; charset=utf-8".to_string()), ("Depth", "0".to_string())];
        let reply = self.send("PROPFIND", &url, &headers, Some(SHARING_BODY.to_string())).await?;
        if reply.status != 207 {
            return Ok(info);
        }
        if let Ok(resps) = parse_multistatus(&reply.body) {
            if let Some(r) = resps.first() {
                info.owner = r.prop(DAV, "owner").map(|p| p.href.clone()).unwrap_or_default();
                let kind = r.prop(DAV, "resourcetype");
                // Somebody else's: the server marks it, or the owner is not the one whose home this is.
                info.shared_with_me = kind.is_some_and(|k| k.inner.iter().any(|n| n == "shared") && !k.inner.iter().any(|n| n == "shared-owner"))
                    || (!info.owner.is_empty() && !self.owner_is_me(&info.owner));
                info.public_url = r
                    .prop(CALSERVER, "publish-url")
                    .map(|p| p.href.clone())
                    .filter(|h| !h.is_empty())
                    .map(|h| self.url_of(&h).map(|u| u.to_string()).unwrap_or(h))
                    .unwrap_or_default();
            }
        }
        info.people = sharees_of(&reply.body, &info.owner);
        Ok(info)
    }

    /// Whether the owner of a calendar is the person whose home it is in: the owner's address and the
    /// home's address share the account's own name (`/dav/calendars/bob/` and `/principals/users/bob/`,
    /// iCloud's number in both).
    fn owner_is_me(&self, owner: &str) -> bool {
        const GENERIC: [&str; 10] = ["remote.php", "dav", "calendars", "calendar", "caldav", "cal", "principals", "principal", "users", "dav.php"];
        let mine: Vec<String> = self
            .home
            .path_segments()
            .map(|s| s.filter(|x| !x.is_empty() && !GENERIC.contains(&x.to_ascii_lowercase().as_str())).map(|x| x.to_ascii_lowercase()).collect())
            .unwrap_or_default();
        let theirs = owner.to_ascii_lowercase();
        mine.is_empty() || mine.iter().any(|m| theirs.split('/').any(|seg| seg == m))
    }

    /// Make the calendar public at a link, or private again.
    pub async fn publish(&self, calendar_url: &str, on: bool) -> Result<(), MailError> {
        let root = if on { "publish-calendar" } else { "unpublish-calendar" };
        let body = format!(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?><cs:{root} xmlns:cs=\"http://calendarserver.org/ns/\"/>"
        );
        self.share_request(calendar_url, body).await
    }

    /// Which words the server shares in: CalendarServer's (iCloud, Sabre servers) or ownCloud's
    /// (Nextcloud takes the same document in its own namespace).
    async fn share_namespace(&self, url: &Url) -> &'static str {
        match self.send("OPTIONS", url, &[], None).await {
            Ok(r) if r.dav.to_ascii_lowercase().contains("oc-resource-sharing") => OWNCLOUD,
            _ => CALSERVER,
        }
    }

    /// How a person is named to the server: an address as `mailto:`, a Nextcloud user name as its principal.
    fn share_href(ns: &str, who: &str) -> String {
        let who = who.trim();
        if who.starts_with("principal:") || who.starts_with("mailto:") || who.starts_with("http") {
            who.to_string()
        } else if ns == OWNCLOUD && !who.contains('@') {
            format!("principal:principals/users/{who}")
        } else {
            format!("mailto:{who}")
        }
    }

    /// Invite `address` to a calendar, to read it or to change it too.
    pub async fn share(&self, calendar_url: &str, address: &str, read_only: bool) -> Result<(), MailError> {
        let url = self.url_of(calendar_url)?;
        let ns = self.share_namespace(&url).await;
        let access = if read_only { "<x:read/>" } else { "<x:read-write/>" };
        let body = format!(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<x:share xmlns:d=\"DAV:\" xmlns:x=\"{ns}\"><x:set><d:href>{}</d:href>{access}</x:set></x:share>",
            xml_escape(&Self::share_href(ns, address))
        );
        self.share_request(calendar_url, body).await
    }

    /// Take a person off a calendar's list of people (`address` as the list gave it).
    pub async fn unshare(&self, calendar_url: &str, address: &str) -> Result<(), MailError> {
        let url = self.url_of(calendar_url)?;
        let ns = self.share_namespace(&url).await;
        let body = format!(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<x:share xmlns:d=\"DAV:\" xmlns:x=\"{ns}\"><x:remove><d:href>{}</d:href></x:remove></x:share>",
            xml_escape(&Self::share_href(ns, address))
        );
        self.share_request(calendar_url, body).await
    }

    async fn share_request(&self, calendar_url: &str, body: String) -> Result<(), MailError> {
        let url = self.url_of(calendar_url)?;
        let headers = [("Content-Type", "application/xml; charset=utf-8".to_string())];
        let reply = self.send("POST", &url, &headers, Some(body)).await?;
        match reply.status {
            200..=299 => Ok(()),
            403 | 405 | 415 | 501 => Err(MailError::Protocol { message: "this server does not share calendars".into() }),
            s => Err(status_error(s, "sharing the calendar")),
        }
    }

    /// One event file.
    pub async fn get(&self, href: &str) -> Result<Resource, MailError> {
        let url = self.url_of(href)?;
        let reply = self.send("GET", &url, &[("Accept", "text/calendar".to_string())], None).await?;
        if !(200..300).contains(&reply.status) {
            return Err(status_error(reply.status, "event"));
        }
        Ok(Resource { href: path_of(&url), etag: reply.etag, ics: reply.body })
    }

    /// The version mark of one file.
    pub async fn etag(&self, href: &str) -> Result<String, MailError> {
        let url = self.url_of(href)?;
        let (_, resps) = self.multistatus("PROPFIND", &url, "0", ETAG_BODY, "event").await?;
        Ok(resps.iter().find_map(|r| r.prop(DAV, "getetag")).map(|p| p.text.clone()).unwrap_or_default())
    }

    /// Write an event file. Returns its new version mark (looked up if the server
    /// did not send one). A file that is not what `cond` says is a conflict.
    pub async fn put(&self, href: &str, ics: &str, cond: Cond<'_>) -> Result<String, MailError> {
        let url = self.url_of(href)?;
        let mut headers = vec![("Content-Type", "text/calendar; charset=utf-8".to_string())];
        match cond {
            Cond::Create => headers.push(("If-None-Match", "*".to_string())),
            Cond::Match(etag) if !etag.trim().is_empty() => headers.push(("If-Match", etag_header(etag))),
            Cond::Match(_) => {}
        }
        let reply = self.send("PUT", &url, &headers, Some(ics.to_string())).await?;
        match reply.status {
            200 | 201 | 204 => {}
            403 => return Err(MailError::Protocol { message: "the server does not allow changes to this calendar".into() }),
            s => return Err(status_error(s, "saving the event")),
        }
        if !reply.etag.is_empty() {
            return Ok(reply.etag);
        }
        // Not every server says; ask, but a failure here does not undo the write.
        Ok(self.etag(&path_of(&url)).await.unwrap_or_default())
    }

    /// Whether the server itself tells the organiser of an answer written into the event (RFC 6638).
    pub async fn schedules_itself(&self, href: &str) -> bool {
        let Ok(url) = self.url_of(href) else { return false };
        match self.send("OPTIONS", &url, &[], None).await {
            Ok(r) => (200..300).contains(&r.status) && r.dav.split(',').any(|t| t.trim().eq_ignore_ascii_case("calendar-auto-schedule")),
            Err(_) => false,
        }
    }

    /// Remove an event file. One that is already gone counts as removed.
    pub async fn delete(&self, href: &str, etag: &str) -> Result<(), MailError> {
        let url = self.url_of(href)?;
        let mut headers = Vec::new();
        if !etag.trim().is_empty() {
            headers.push(("If-Match", etag_header(etag)));
        }
        let reply = self.send("DELETE", &url, &headers, None).await?;
        match reply.status {
            200 | 202 | 204 | 404 | 410 => Ok(()),
            403 => Err(MailError::Protocol { message: "the server does not allow changes to this calendar".into() }),
            s => Err(status_error(s, "deleting the event")),
        }
    }
}

/// `#RRGGBB` from the forms servers write (`#RRGGBBAA`, `#RRGGBB`, `#RGB`).
pub fn normalise_color(raw: &str) -> String {
    let t = raw.trim().trim_start_matches('#');
    if !t.chars().all(|c| c.is_ascii_hexdigit()) {
        return String::new();
    }
    match t.len() {
        6 | 8 => format!("#{}", t[..6].to_ascii_uppercase()),
        3 => format!("#{}", t.chars().flat_map(|c| [c, c]).collect::<String>().to_ascii_uppercase()),
        _ => String::new(),
    }
}

fn calendars_of(at: &Url, resps: &[Resp]) -> Vec<RemoteCalendar> {
    let mut out = Vec::new();
    for r in resps {
        let Some(kind) = r.prop(DAV, "resourcetype") else { continue };
        // Inboxes and outboxes of scheduling are collections of messages, not calendars.
        if !kind.inner.iter().any(|n| n == "calendar") || kind.inner.iter().any(|n| n.starts_with("schedule-")) {
            continue;
        }
        // Absent means the server does not say: assume events.
        let (mut events, mut todos) = (true, false);
        if let Some(set) = r.prop(CALDAV, "supported-calendar-component-set") {
            events = set.names.iter().any(|n| n.eq_ignore_ascii_case("VEVENT"));
            todos = set.names.iter().any(|n| n.eq_ignore_ascii_case("VTODO"));
            if !events && !todos {
                continue;
            }
        }
        let Ok(url) = at.join(&r.href) else { continue };
        let id = path_of(&url);
        // The home itself is listed too.
        if same_path(&id, &path_of(at)) {
            continue;
        }
        let name = r
            .prop(DAV, "displayname")
            .map(|p| p.text.clone())
            .filter(|n| !n.is_empty())
            .unwrap_or_else(|| id.trim_matches('/').rsplit('/').next().unwrap_or("").to_string());
        // Read-only when the server lists what the person may do and writing is not in it.
        let read_only = r.prop(DAV, "current-user-privilege-set").is_some_and(|p| {
            !p.inner.is_empty() && !p.inner.iter().any(|n| matches!(n.as_str(), "all" | "write" | "write-content" | "bind"))
        });
        out.push(RemoteCalendar {
            id,
            url: url.to_string(),
            name,
            color: r.prop(APPLE, "calendar-color").map(|p| normalise_color(&p.text)).unwrap_or_default(),
            read_only,
            ctag: r.prop(CALSERVER, "getctag").map(|p| p.text.clone()).unwrap_or_default(),
            sync_token: r.prop(DAV, "sync-token").map(|p| p.text.clone()).unwrap_or_default(),
            order: r.prop(APPLE, "calendar-order").and_then(|p| p.text.parse().ok()).unwrap_or(i64::MAX),
            events,
            todos,
        });
    }
    out.sort_by(|a, b| a.order.cmp(&b.order).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase())));
    out
}

/// For the tests of the calendar module.
#[cfg(test)]
pub fn sharees_of_for_tests(body: &str) -> Vec<Sharee> {
    sharees_of(body, "")
}

/// The people in an invite property (CalendarServer's or ownCloud's words) of a PROPFIND answer; the
/// calendar's owner, whom some servers list too, is left out.
fn sharees_of(body: &str, owner: &str) -> Vec<Sharee> {
    let Ok(doc) = Document::parse(body) else { return Vec::new() };
    let named = |n: Node, name: &str| n.is_element() && n.tag_name().name() == name && matches!(n.tag_name().namespace(), Some(CALSERVER) | Some(OWNCLOUD));
    let last = |s: &str| s.trim_end_matches('/').rsplit('/').next().unwrap_or("").to_ascii_lowercase();
    let owner_name = last(owner);
    let mut out = Vec::new();
    for user in doc.descendants().filter(|n| named(*n, "user")) {
        let href = user.descendants().find(|d| is(*d, DAV, "href")).map(|d| text_of(d).trim().to_string()).unwrap_or_default();
        let address = href.strip_prefix("mailto:").unwrap_or(&href).to_string();
        if address.is_empty() || (!owner_name.is_empty() && last(&address.replace("principal:", "")) == owner_name) {
            continue;
        }
        let has = |name: &str| user.descendants().any(|d| named(d, name));
        let status = if has("invite-accepted") {
            "accepted"
        } else if has("invite-declined") {
            "declined"
        } else if has("invite-invalid") {
            "invalid"
        } else {
            "invited"
        };
        let name = user.descendants().find(|d| named(*d, "common-name")).map(|d| text_of(d).trim().to_string()).unwrap_or_default();
        out.push(Sharee { name, address, status: status.into(), read_only: !has("read-write") });
    }
    out
}

fn resources_of(at: &Url, resps: &[Resp]) -> Vec<Resource> {
    resps
        .iter()
        .filter(|r| !(400..600).contains(&r.status))
        .filter_map(|r| {
            let etag = r.prop(DAV, "getetag").map(|p| p.text.clone());
            let data = r.prop(CALDAV, "calendar-data").map(|p| p.text.clone());
            // A response with neither is a collection or an error: not an event file.
            if etag.is_none() && data.is_none() {
                return None;
            }
            let url = at.join(&r.href).ok()?;
            // A collection is listed beside the events in some servers' answers.
            if url.path().ends_with('/') {
                return None;
            }
            Some(Resource { href: path_of(&url), etag: etag.unwrap_or_default(), ics: data.unwrap_or_default() })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A site that answers every request alike, or with 207 or 200 once the password came along.
    async fn site(first: &'static str) -> (Url, Arc<AtomicBool>) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = at(&format!("http://{}/", l.local_addr().unwrap()));
        let told = Arc::new(AtomicBool::new(false));
        let t = told.clone();
        tokio::spawn(async move {
            while let Ok((mut c, _)) = l.accept().await {
                let mut b = [0u8; 4096];
                let n = c.read(&mut b).await.unwrap_or(0);
                let with = String::from_utf8_lossy(&b[..n]).to_ascii_lowercase().contains("authorization:");
                if with { t.store(true, Ordering::SeqCst); }
                let _ = c.write_all(format!("HTTP/1.1 {}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", if with { "200 OK" } else { first }).as_bytes()).await;
            }
        });
        (url, told)
    }

    #[tokio::test]
    async fn a_website_gets_the_password_only_when_it_asks() {
        // The site is the domain of the mail address, or it is the server the person named.
        for (first, mail, named, given) in [
            ("404 Not Found", "me@127.0.0.1", "mail.example.org", false),
            ("401 Unauthorized", "me@127.0.0.1", "mail.example.org", true),
            ("404 Not Found", "me@example.org", "127.0.0.1", true),
        ] {
            let (url, told) = site(first).await;
            let config = AccountConfig { email: mail.into(), imap_host: named.into(), ..AccountConfig::default() };
            let _ = Client::look(&config, "pw", &[url], &super::CALENDARS).await;
            assert_eq!(told.load(Ordering::SeqCst), given, "{first} {mail}");
        }
    }

    fn at(s: &str) -> Url {
        Url::parse(s).unwrap()
    }

    const CALENDARS: &str = r#"<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:a="http://apple.com/ns/ical/" xmlns:cs="http://calendarserver.org/ns/">
 <d:response><d:href>/dav/cal/me/</d:href>
  <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:displayname>Home</d:displayname></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
 <d:response><d:href>/dav/cal/me/work/</d:href>
  <d:propstat><d:prop>
   <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
   <d:displayname>Work</d:displayname>
   <a:calendar-color>#3366CCFF</a:calendar-color>
   <a:calendar-order>2</a:calendar-order>
   <c:supported-calendar-component-set><c:comp name="VEVENT"/><c:comp name="VTODO"/></c:supported-calendar-component-set>
   <d:current-user-privilege-set><d:privilege><d:read/></d:privilege><d:privilege><d:write-content/></d:privilege></d:current-user-privilege-set>
   <cs:getctag>ctag-7</cs:getctag>
   <d:sync-token>http://example.org/sync/9</d:sync-token>
  </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
  <d:propstat><d:prop><a:nothing/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>
 <d:response><d:href>/dav/cal/me/holidays/</d:href>
  <d:propstat><d:prop>
   <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
   <d:displayname>Holidays</d:displayname><a:calendar-color>#0F0</a:calendar-color><a:calendar-order>1</a:calendar-order>
   <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
   <d:current-user-privilege-set><d:privilege><d:read/></d:privilege><d:privilege><d:read-current-user-privilege-set/></d:privilege></d:current-user-privilege-set>
  </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
 <d:response><d:href>/dav/cal/me/tasks/</d:href>
  <d:propstat><d:prop><d:resourcetype><d:collection/><c:calendar/></d:resourcetype><d:displayname>Tasks</d:displayname>
   <c:supported-calendar-component-set><c:comp name="VTODO"/></c:supported-calendar-component-set></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
 <d:response><d:href>/dav/cal/me/inbox/</d:href>
  <d:propstat><d:prop><d:resourcetype><d:collection/><c:schedule-inbox/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
 <d:response><d:href>/dav/cal/me/plain/</d:href>
  <d:propstat><d:prop><d:resourcetype><d:collection/><c:calendar/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
</d:multistatus>"#;

    #[test]
    fn calendars_are_listed_with_name_color_rights_and_marks() {
        let resps = parse_multistatus(CALENDARS).unwrap();
        let list = calendars_of(&at("https://dav.example.org/dav/cal/me/"), &resps);
        let names: Vec<&str> = list.iter().map(|c| c.name.as_str()).collect();
        // The home and the scheduling inbox are not calendars; the tasks-only list is a list
        // of reminders, not of events. The order is the server's `calendar-order`, then by name.
        assert_eq!(names, vec!["Holidays", "Work", "plain", "Tasks"]);
        assert_eq!(list.iter().map(|c| (c.events, c.todos)).collect::<Vec<_>>(), [(true, false), (true, true), (true, false), (false, true)]);
        let work = &list[1];
        assert_eq!(work.id, "/dav/cal/me/work/");
        assert_eq!(work.url, "https://dav.example.org/dav/cal/me/work/");
        assert_eq!(work.color, "#3366CC");
        assert!(!work.read_only);
        assert_eq!(work.ctag, "ctag-7");
        assert_eq!(work.sync_token, "http://example.org/sync/9");
        // A calendar that lists the person's rights without writing among them is read-only.
        assert!(list[0].read_only);
        assert_eq!(list[0].color, "#00FF00");
        // One that says nothing is taken as writable.
        assert!(!list[2].read_only);
        assert_eq!(list[2].color, "");
    }

    #[test]
    fn colors_come_in_several_forms() {
        assert_eq!(normalise_color("#FF2968FF"), "#FF2968");
        assert_eq!(normalise_color("ff2968"), "#FF2968");
        assert_eq!(normalise_color("#abc"), "#AABBCC");
        assert_eq!(normalise_color("red"), "");
        assert_eq!(normalise_color(""), "");
    }

    #[test]
    fn event_files_come_with_their_marks_and_content() {
        let body = r#"<?xml version="1.0"?>
<D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
 <D:response><D:href>/dav/cal/me/work/a.ics</D:href><D:propstat><D:prop><D:getetag>"e1"</D:getetag>
  <C:calendar-data><![CDATA[BEGIN:VCALENDAR
BEGIN:VEVENT
UID:a
END:VEVENT
END:VCALENDAR
]]></C:calendar-data></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
 <D:response><D:href>https://dav.example.org/dav/cal/me/work/b%20c.ics</D:href><D:propstat><D:prop><D:getetag>"e2"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
 <D:response><D:href>/dav/cal/me/work/</D:href><D:propstat><D:prop><D:getetag>"c"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
 <D:response><D:href>/dav/cal/me/work/gone.ics</D:href><D:status>HTTP/1.1 404 Not Found</D:status></D:response>
</D:multistatus>"#;
        let resps = parse_multistatus(body).unwrap();
        let files = resources_of(&at("https://dav.example.org/dav/cal/me/work/"), &resps);
        assert_eq!(files.len(), 2);
        assert_eq!(files[0].href, "/dav/cal/me/work/a.ics");
        assert_eq!(files[0].etag, "\"e1\"");
        assert!(files[0].ics.contains("UID:a"));
        // Content kept back is empty here, so the caller asks for it by address.
        assert_eq!(files[1].href, "/dav/cal/me/work/b%20c.ics");
        assert!(files[1].ics.is_empty());
    }

    #[test]
    fn answers_that_are_not_multistatus_are_refused() {
        assert!(parse_multistatus("<html><body>hi</body></html>").is_err());
        assert!(parse_multistatus("not xml at all").is_err());
        assert!(parse_multistatus("<d:multistatus xmlns:d=\"DAV:\"/>").unwrap().is_empty());
    }

    #[test]
    fn requests_are_written_the_way_servers_expect() {
        let body = query_body(1_797_325_200, 1_797_411_600, true);
        assert!(body.contains("<c:expand start=\"20261215T090000Z\" end=\"20261216T090000Z\"/>"));
        assert!(body.contains("<c:time-range start=\"20261215T090000Z\" end=\"20261216T090000Z\"/>"));
        assert!(!query_body(0, 1, false).contains("expand"));
        assert!(multiget_body(&["/a&b.ics".into()]).contains("<d:href>/a&amp;b.ics</d:href>"));
        // Every body is well-formed XML.
        for b in [query_body(0, 1, true), query_body(0, 1, false), multiget_body(&["/x".into()]), HOME_BODY.into(), HOME_OF_PRINCIPAL_BODY.into(), CALENDARS_BODY.into(), ETAG_BODY.into()] {
            Document::parse(&b).unwrap_or_else(|e| panic!("{e}: {b}"));
        }
    }

    #[test]
    fn etags_are_quoted_for_headers() {
        assert_eq!(etag_header("abc"), "\"abc\"");
        assert_eq!(etag_header("\"abc\""), "\"abc\"");
        assert_eq!(etag_header("W/\"abc\""), "W/\"abc\"");
    }

    #[test]
    fn errors_are_typed_by_what_the_person_can_do() {
        assert!(matches!(status_error(401, "x"), MailError::Auth { .. }));
        assert!(matches!(status_error(404, "x"), MailError::NotFound { .. }));
        assert!(matches!(status_error(503, "x"), MailError::Network { .. }));
        assert!(matches!(status_error(415, "x"), MailError::Protocol { .. }));
        assert!(is_conflict(&status_error(412, "x")));
        assert!(!is_conflict(&status_error(415, "x")));
    }

    #[test]
    fn only_the_same_site_is_given_the_password() {
        assert!(same_site("caldav.icloud.com", "p12-caldav.icloud.com"));
        assert!(same_site("localhost", "LOCALHOST"));
        assert!(!same_site("caldav.icloud.com", "evil.example.com"));
        assert!(!same_site("10.0.0.1", "10.0.0.2"));
        assert!(!same_site("localhost", "otherhost"));
    }

    fn config(email: &str) -> AccountConfig {
        AccountConfig { email: email.into(), ..Default::default() }
    }

    #[test]
    fn servers_are_found_from_the_provider_the_address_belongs_to() {
        let urls = |c: &AccountConfig, s: Option<&str>| candidates(c, s).iter().map(Url::to_string).collect::<Vec<_>>();
        assert_eq!(urls(&config("a@icloud.com"), None), vec!["https://caldav.icloud.com/"]);
        assert_eq!(urls(&config("a@fastmail.com"), None), vec!["https://caldav.fastmail.com/"]);
        assert_eq!(urls(&config("a@yahoo.co.uk"), None), vec!["https://caldav.calendar.yahoo.com/"]);
        // Anything else: the servers the account names, then the domain.
        let mut c = config("a@example.org");
        c.imap_host = "mail.example.org".into();
        assert_eq!(urls(&c, None), vec!["https://mail.example.org/", "https://example.org/"]);
        c.jmap_url = "http://localhost:8080/jmap/session".into();
        assert_eq!(urls(&c, None)[0], "http://localhost:8080/");
        // What the person typed is the only place looked at.
        assert_eq!(urls(&c, Some("cloud.example.org/remote.php/dav")), vec!["https://cloud.example.org/remote.php/dav"]);
        assert!(urls(&config(""), None).is_empty());
    }

    #[test]
    fn a_sub_domain_address_also_looks_at_the_main_site() {
        let mut c = config("a@student.uni.example");
        c.imap_host = "mail.uni.example".into();
        let urls: Vec<String> = candidates(&c, None).iter().map(Url::to_string).collect();
        assert_eq!(urls, vec!["https://mail.uni.example/", "https://student.uni.example/", "https://uni.example/"]);
        assert!(parent_domains("example.org").is_empty());
        assert!(parent_domains("localhost").is_empty());
    }
}
