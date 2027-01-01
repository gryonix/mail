//! Where a password may go: never in the clear over the internet, and never to a domain that is only a
//! public ending ("co.uk", "com.ua"), where anybody can own the name next to it.

use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use crate::error::MailError;

/// The domain somebody registered: `example.co.uk` of `mail.example.co.uk`; `None` for a public ending itself.
pub(crate) fn registered(host: &str) -> Option<String> {
    let host = host.trim().trim_end_matches('.').to_ascii_lowercase();
    psl::domain_str(&host).map(str::to_string)
}

fn local_v4(v: Ipv4Addr) -> bool {
    // 100.64/10 is what private networks over the internet (Tailscale) hand out.
    v.is_loopback() || v.is_private() || v.is_link_local() || (v.octets()[0] == 100 && v.octets()[1] & 0xc0 == 64)
}

/// A host of the person's own network, by its address or by a name the internet does not have.
pub fn is_local_host(host: &str) -> bool {
    let host = host.trim_matches(|c| c == '[' || c == ']').trim_end_matches('.').to_ascii_lowercase();
    match host.parse::<IpAddr>() {
        Ok(IpAddr::V4(v)) => local_v4(v),
        Ok(IpAddr::V6(v)) => match v.to_ipv4_mapped() {
            Some(v) => local_v4(v),
            None => v.is_loopback() || (v.segments()[0] & 0xfe00) == 0xfc00 || (v.segments()[0] & 0xffc0) == 0xfe80,
        },
        Err(_) => {
            !host.is_empty()
                && (!host.contains('.')
                    || ["localhost", "local", "lan", "internal", "home.arpa"].iter().any(|end| host.ends_with(&format!(".{end}"))))
        }
    }
}

/// Set by the push server: strangers name the mail servers it connects to, so none of its own network, whoever
/// names it: the registration, the mail server's own answers, a redirect, or a name that points elsewhere by now.
static PUBLIC_ONLY: AtomicBool = AtomicBool::new(false);

/// From now on this program connects to addresses of the open internet only. Before the first connection.
pub fn only_public() {
    PUBLIC_ONLY.store(true, Ordering::SeqCst);
}

fn public_only() -> bool {
    PUBLIC_ONLY.load(Ordering::SeqCst)
}

/// Addresses that belong to a private network or to the machine itself.
pub fn is_private(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => {
            let o = v.octets();
            v.is_loopback() || v.is_private() || v.is_link_local() || v.is_multicast()
                || o[0] == 0 || o[0] >= 240 || (o[0] == 100 && o[1] & 0xc0 == 64) || (o[0] == 198 && o[1] & 0xfe == 18)
                || (o[0] == 192 && o[1] == 0 && o[2] == 0)
        }
        IpAddr::V6(v) => {
            let s = v.segments();
            let v4 = |a: u16, b: u16| is_private(IpAddr::V4(Ipv4Addr::from((a as u32) << 16 | b as u32)));
            // `::ffff:127.0.0.1`, `::127.0.0.1`, `64:ff9b::7f00:1` and `2002:7f00:1::` are IPv4 addresses in other clothes.
            if s[..5] == [0; 5] && (s[5] == 0xffff || s[5] == 0) || s[..6] == [0x64, 0xff9b, 0, 0, 0, 0] {
                return v4(s[6], s[7]);
            }
            (s[0] == 0x2002 && v4(s[1], s[2])) || v.is_multicast() || (s[0] & 0xfe00) == 0xfc00 || (s[0] & 0xffc0) == 0xfe80
        }
    }
}

/// Where `host` is, without what may not be connected to.
async fn resolve(host: &str, port: u16) -> std::io::Result<Vec<SocketAddr>> {
    let all: Vec<SocketAddr> = tokio::net::lookup_host((host, port)).await?.collect();
    if public_only() && all.iter().any(|a| is_private(a.ip())) {
        return Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, "this address is not on the open internet"));
    }
    Ok(all)
}

/// A connection to a mail server. The very address that was looked at is the one connected to.
pub(crate) async fn connect(host: &str, port: u16) -> std::io::Result<tokio::net::TcpStream> {
    let host = host.trim_matches(|c| c == '[' || c == ']');
    tokio::net::TcpStream::connect(&resolve(host, port).await?[..]).await
}

struct Resolver;

impl reqwest::dns::Resolve for Resolver {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        Box::pin(async move {
            let found = resolve(name.as_str(), 0).await?;
            Ok(Box::new(found.into_iter()) as reqwest::dns::Addrs)
        })
    }
}

/// The same for web addresses: every redirect is looked at like the first address.
pub fn guard(builder: reqwest::ClientBuilder) -> reqwest::ClientBuilder {
    let builder = builder.redirect(reqwest::redirect::Policy::custom(|to| {
        if to.previous().len() > 10 {
            to.error("too many redirects")
        } else if let Err(e) = check(to.url().as_str()) {
            to.error(e.to_string())
        } else {
            to.follow()
        }
    }));
    if public_only() { builder.dns_resolver(Arc::new(Resolver)) } else { builder }
}

/// Refuses an address a password would travel to unencrypted; in the person's own network it is their choice.
pub(crate) fn check(url: &str) -> Result<(), MailError> {
    let parsed = reqwest::Url::parse(url).map_err(|_| MailError::Protocol { message: format!("not an address: {url}") })?;
    if public_only() {
        // A bare address never gets to the resolver.
        let ip = parsed.host_str().and_then(|h| h.trim_matches(|c| c == '[' || c == ']').parse::<IpAddr>().ok());
        if parsed.scheme() != "https" || ip.is_some_and(is_private) {
            return Err(MailError::Network { message: "this address is not on the open internet".into() });
        }
    }
    match parsed.scheme() {
        "https" => Ok(()),
        "http" if parsed.host_str().is_some_and(is_local_host) => Ok(()),
        _ => Err(MailError::Network { message: "this address is not encrypted: use https:// (http:// works only in your own network)".into() }),
    }
}

/// The same, for the app's settings.
#[uniffi::export]
pub fn address_is_safe(url: String) -> bool {
    check(url.trim()).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_password_goes_unencrypted_only_at_home() {
        for good in ["https://mail.example.com", "http://192.168.178.100:8490", "http://localhost:80", "http://nas.local/x", "http://nas:8080", "http://[::1]:1", "http://100.101.1.2"] {
            assert!(check(good).is_ok(), "{good}");
        }
        for bad in ["http://example.com", "http://8.8.8.8", "http://100.200.1.1", "ftp://nas.local", "http://192.168.1.1.example.com", "file:///etc/passwd", "http://user@example.com", "x"] {
            assert!(check(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn a_private_address_is_known_in_every_spelling() {
        for bad in ["127.0.0.1", "10.0.0.1", "172.17.0.1", "0.0.0.0", "100.100.1.1", "169.254.169.254", "255.255.255.255", "::", "::1", "::127.0.0.1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "64:ff9b::7f00:1", "2002:7f00:1::", "fd00::1", "fe80::1"] {
            assert!(is_private(bad.parse().unwrap()), "{bad}");
        }
        for good in ["1.1.1.1", "2606:4700::1111", "::ffff:1.1.1.1", "2002:101:101::"] {
            assert!(!is_private(good.parse().unwrap()), "{good}");
        }
    }

    #[test]
    fn a_public_ending_is_nobodys_domain() {
        assert_eq!(registered("mail.example.co.uk").as_deref(), Some("example.co.uk"));
        assert_eq!(registered("co.uk"), None);
        assert_eq!(registered("com.ua"), None);
        assert_eq!(registered("stud.uni.example").as_deref(), Some("uni.example"));
    }
}
