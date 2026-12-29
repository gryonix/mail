//! CardDAV (RFC 6352): the address books of an account. It is WebDAV as CalDAV is, so the connection, the
//! redirects and the search for the account's home are those of `caldav.rs`; here are only the address books and
//! their cards, one `.vcf` file each.

use reqwest::Url;

use crate::caldav::{self, etag_header, path_of, same_path, status_error, xml_escape, Cond, Resp, Service, DAV};
use crate::error::MailError;
use crate::model::AccountConfig;

const CARDDAV: &str = "urn:ietf:params:xml:ns:carddav";

const BOOKS: Service = Service {
    probes: &["/.well-known/carddav", "/dav/card", "/remote.php/dav", "/dav.php", "/SOGo/dav", "/"],
    home_ns: CARDDAV,
    home_name: "addressbook-home-set",
    home_body: "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:carddav\">\
<d:prop><d:current-user-principal/><c:addressbook-home-set/></d:prop></d:propfind>",
    home_of_principal_body: "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:carddav\">\
<d:prop><c:addressbook-home-set/></d:prop></d:propfind>",
    what: "contacts",
};

const LIST_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:carddav\">\
<d:prop><d:resourcetype/><d:displayname/><d:current-user-privilege-set/></d:prop></d:propfind>";

const MARKS_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<d:propfind xmlns:d=\"DAV:\"><d:prop><d:getetag/><d:resourcetype/></d:prop></d:propfind>";

#[derive(Debug, Clone, PartialEq)]
pub struct Book {
    /// The path of its address.
    pub id: String,
    pub name: String,
    pub read_only: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Card {
    pub href: String,
    pub etag: String,
    pub vcard: String,
}

pub struct Client(caldav::Client);

/// Where to look: the provider's own address where it is known, then beside the calendar the person named, then the
/// servers the account names.
fn starts(config: &AccountConfig) -> Vec<Url> {
    let domain = config.email.rsplit_once('@').map(|(_, d)| d.trim().to_ascii_lowercase()).unwrap_or_default();
    let known = match domain.as_str() {
        "icloud.com" | "me.com" | "mac.com" => Some("https://contacts.icloud.com"),
        "fastmail.com" | "fastmail.fm" | "messagingengine.com" => Some("https://carddav.fastmail.com"),
        "gmail.com" | "googlemail.com" => Some("https://www.googleapis.com"),
        "ymail.com" | "rocketmail.com" => Some("https://carddav.address.yahoo.com"),
        d if d.starts_with("yahoo.") => Some("https://carddav.address.yahoo.com"),
        _ => None,
    };
    if let Some(u) = known.and_then(|k| Url::parse(k).ok()) {
        return vec![u];
    }
    let mut out: Vec<Url> = Vec::new();
    let typed = config.calendar_server.trim();
    if !typed.is_empty() {
        if let Ok(mut u) = Url::parse(&caldav::with_scheme(typed)) {
            // The calendar's own path leads to no contacts; its server may well.
            u.set_path("/");
            u.set_query(None);
            if let Some(rest) = u.host_str().and_then(|h| h.strip_prefix("caldav.")).map(|r| format!("carddav.{r}")) {
                let mut other = u.clone();
                if other.set_host(Some(&rest)).is_ok() {
                    out.push(other);
                }
            }
            out.push(u);
        }
    }
    for u in caldav::candidates(config, None) {
        if !out.contains(&u) {
            out.push(u);
        }
    }
    out
}

impl Client {
    pub async fn discover(config: &AccountConfig, secret: &str) -> Result<Self, MailError> {
        let starts = starts(config);
        match caldav::Client::look(config, secret, &starts, &BOOKS).await? {
            Ok(c) => Ok(Self(c)),
            Err((Some(e), _)) | Err((None, Some(e))) => Err(e),
            Err((None, None)) => Err(MailError::NotFound {
                what: format!("contacts at {}", starts.iter().filter_map(|u| u.host_str()).collect::<Vec<_>>().join(", ")),
            }),
        }
    }

    pub async fn books(&self) -> Result<Vec<Book>, MailError> {
        let home = self.0.url_of("")?;
        let (at, resps) = self.0.multistatus("PROPFIND", &home, "1", LIST_BODY, "contacts").await?;
        Ok(books_of(&at, &resps))
    }

    /// Every card of a book by its address and version mark, without what is in it.
    pub async fn marks(&self, book: &str) -> Result<Vec<(String, String)>, MailError> {
        let url = self.0.url_of(book)?;
        let (at, resps) = self.0.multistatus("PROPFIND", &url, "1", MARKS_BODY, "contacts").await?;
        Ok(resps
            .iter()
            .filter(|r| !(400..600).contains(&r.status))
            .filter(|r| !r.prop(DAV, "resourcetype").is_some_and(|p| p.inner.iter().any(|n| n == "collection")))
            .filter_map(|r| {
                let etag = r.prop(DAV, "getetag")?.text.clone();
                let path = path_of(&at.join(&r.href).ok()?);
                (!path.ends_with('/')).then_some((path, etag))
            })
            .collect())
    }

    pub async fn cards(&self, book: &str, hrefs: &[String]) -> Result<Vec<Card>, MailError> {
        let url = self.0.url_of(book)?;
        let list: String = hrefs.iter().map(|h| format!("<d:href>{}</d:href>", xml_escape(h))).collect();
        let body = format!(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<c:addressbook-multiget xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:carddav\">\
<d:prop><d:getetag/><c:address-data/></d:prop>{list}</c:addressbook-multiget>"
        );
        let (at, resps) = self.0.multistatus("REPORT", &url, "1", &body, "contacts").await?;
        Ok(resps
            .iter()
            .filter_map(|r| {
                let vcard = r.prop(CARDDAV, "address-data")?.text.clone();
                let etag = r.prop(DAV, "getetag").map(|p| p.text.clone()).unwrap_or_default();
                (!vcard.is_empty()).then(|| at.join(&r.href).ok().map(|u| Card { href: path_of(&u), etag, vcard }))?
            })
            .collect())
    }

    /// Writes a card; its new version mark, empty when the server does not say.
    pub async fn put(&self, href: &str, vcard: &str, cond: Cond<'_>) -> Result<String, MailError> {
        let mut headers = vec![("Content-Type", "text/vcard; charset=utf-8".to_string())];
        match cond {
            Cond::Create => headers.push(("If-None-Match", "*".to_string())),
            Cond::Match(etag) if !etag.trim().is_empty() => headers.push(("If-Match", etag_header(etag))),
            Cond::Match(_) => {}
        }
        let reply = self.0.send("PUT", &self.0.url_of(href)?, &headers, Some(vcard.to_string())).await?;
        match reply.status {
            200 | 201 | 204 => {}
            s => return Err(status_error(s, "saving the contact")),
        }
        if !reply.etag.is_empty() {
            return Ok(reply.etag);
        }
        Ok(self.0.etag(href).await.unwrap_or_default())
    }

    /// One that is already gone counts as removed.
    pub async fn delete(&self, href: &str, etag: &str) -> Result<(), MailError> {
        let headers = if etag.trim().is_empty() { vec![] } else { vec![("If-Match", etag_header(etag))] };
        let reply = self.0.send("DELETE", &self.0.url_of(href)?, &headers, None).await?;
        match reply.status {
            200 | 202 | 204 | 404 | 410 => Ok(()),
            s => Err(status_error(s, "deleting the contact")),
        }
    }
}

fn books_of(at: &Url, resps: &[Resp]) -> Vec<Book> {
    let mut out: Vec<Book> = resps
        .iter()
        .filter(|r| r.prop(DAV, "resourcetype").is_some_and(|k| k.inner.iter().any(|n| n == "addressbook")))
        .filter_map(|r| {
            let id = path_of(&at.join(&r.href).ok()?);
            let name = r.prop(DAV, "displayname").map(|p| p.text.clone()).filter(|n| !n.is_empty());
            let read_only = r.prop(DAV, "current-user-privilege-set").is_some_and(|p| {
                !p.inner.is_empty() && !p.inner.iter().any(|n| matches!(n.as_str(), "all" | "write" | "write-content" | "bind"))
            });
            Some(Book { name: name.unwrap_or_else(|| id.trim_matches('/').rsplit('/').next().unwrap_or("").to_string()), id, read_only })
        })
        .collect();
    // Some servers name the home itself an address book too: then its own books stand under it.
    if out.len() > 1 {
        out.retain(|b| !same_path(&b.id, &path_of(at)));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contacts_are_looked_for_where_the_provider_has_them() {
        let at = |email: &str, calendar: &str| {
            let c = AccountConfig { email: email.into(), imap_host: "mail.example.org".into(), calendar_server: calendar.into(), ..Default::default() };
            starts(&c).iter().map(Url::to_string).collect::<Vec<_>>()
        };
        assert_eq!(at("a@icloud.com", ""), ["https://contacts.icloud.com/"]);
        assert_eq!(at("a@yahoo.de", ""), ["https://carddav.address.yahoo.com/"]);
        assert_eq!(at("a@example.org", "")[0], "https://mail.example.org/");
        let own = at("a@example.org", "https://caldav.other.net/me/work/?x=1");
        assert_eq!(own[..2], ["https://carddav.other.net/", "https://caldav.other.net/"]);
    }
}
