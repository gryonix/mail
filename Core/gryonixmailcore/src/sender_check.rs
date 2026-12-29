//! Whether a letter only pretends to come from who it says. Three signs, each strict enough to be silent
//! about ordinary mail: a warning seen every day is a warning nobody reads.

use mail_parser::MessageParser;

use crate::error::MailError;
use crate::MailEngine;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ForgerySign {
    /// The name is an address of another domain: `"service@paypal.com" <x@evil.example>`.
    NameIsAnotherAddress,
    /// The name is a well-known company's, the address is not.
    NameIsACompany,
    /// The person's own mail server says that the domain's owner did not send it (DMARC).
    ServerDoubts,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SenderWarning {
    pub sign: ForgerySign,
    /// Who the letter says it is from: the address or company in the name, or the domain.
    pub claimed: String,
    /// The address it is from.
    pub address: String,
}

/// Companies that forged letters like to name, and the domains they write from. A domain is theirs too when
/// its own name is the company's in any country (`amazon.de`), or has it inside (`facebookmail.com`).
const COMPANIES: &[(&str, &[&str])] = &[
    ("paypal", &[]), ("amazon", &["primevideo.com", "audible.com", "audible.de"]), ("apple", &["icloud.com", "itunes.com", "me.com"]),
    ("icloud", &["apple.com"]), ("microsoft", &["office.com", "office365.com", "outlook.com", "live.com", "azure.com", "xbox.com", "skype.com"]),
    ("google", &["youtube.com", "gmail.com", "android.com"]), ("netflix", &[]), ("facebook", &["meta.com"]), ("instagram", &["facebookmail.com", "meta.com"]),
    ("whatsapp", &["facebookmail.com", "meta.com"]), ("linkedin", &[]), ("ebay", &[]), ("klarna", &[]), ("booking.com", &["booking.com"]),
    ("airbnb", &[]), ("steam", &["steampowered.com", "valvesoftware.com"]), ("spotify", &[]), ("dropbox", &[]), ("docusign", &["docusign.net"]),
    ("dhl", &["deutschepost.de", "dpdhl.com"]), ("deutsche post", &["deutschepost.de", "dhl.de", "dhl.com", "dpdhl.com"]), ("fedex", &[]),
    ("dpd", &[]), ("sparkasse", &[]), ("volksbank", &["vr.de", "atruvia.de"]), ("commerzbank", &[]), ("deutsche bank", &["db.com"]),
    ("postbank", &["db.com"]), ("n26", &[]), ("revolut", &[]), ("mastercard", &[]), ("telekom", &["t-online.de", "magenta.de"]), ("vodafone", &[]),
    ("elster", &[]), ("binance", &[]), ("coinbase", &[]), ("metamask", &["metamask.io", "consensys.net", "consensys.io"]),
    ("приватбанк", &["privatbank.ua", "pb.ua"]), ("privatbank", &["pb.ua"]), ("monobank", &[]), ("нова пошта", &["novaposhta.ua", "novapost.com"]),
    ("дія", &["diia.gov.ua"]), ("сбербанк", &["sberbank.ru", "sber.ru"]), ("госуслуги", &["gosuslugi.ru"]),
];

/// Words that add nothing to a company's name: "PayPal Kundenservice" says PayPal.
const PLAIN: &[&str] = &[
    "service", "services", "support", "team", "security", "help", "helpdesk", "center", "centre", "customer", "care", "account", "accounts",
    "billing", "info", "noreply", "no-reply", "notification", "notifications", "alert", "alerts", "online", "official", "id", "the", "inc",
    "de", "com", "gmbh", "ag", "ltd", "llc", "sicherheit", "kundenservice", "kundendienst", "kundenbetreuung", "konto", "kunden", "paket", "zustellung",
    "servicio", "soporte", "seguridad", "sécurité", "client", "служба", "поддержки", "поддержка", "безопасности", "безопасность", "банк", "підтримка",
    "служба", "підтримки", "безпека", "безпеки",
];

/// Endings with two labels, where the name stands one label further left.
const SECOND_LEVEL: &[&str] = &["co", "com", "org", "net", "ac", "gov", "edu", "ne", "or"];

/// `mail.example.co.uk` → `example.co.uk`.
fn registrable(host: &str) -> String {
    let labels: Vec<&str> = host.trim_matches(['.', ' ', '>', '<']).split('.').filter(|l| !l.is_empty()).collect();
    let n = labels.len();
    let take = if n >= 3 && labels[n - 1].len() == 2 && SECOND_LEVEL.contains(&labels[n - 2]) { 3 } else { 2 };
    labels[n.saturating_sub(take)..].join(".")
}

fn domain_of(address: &str) -> Option<String> {
    let host = address.rsplit_once('@')?.1.to_lowercase();
    let root = registrable(&host);
    root.contains('.').then_some(root)
}

/// The address written in a name, if there is one.
fn address_in(name: &str) -> Option<&str> {
    name.split(|c: char| c.is_whitespace() || "\"'<>()[],;:".contains(c))
        .map(|w| w.trim_matches('.'))
        .find(|w| w.split_once('@').is_some_and(|(who, host)| !who.is_empty() && !host.contains('@') && domain_of(w).is_some_and(|d| d.rsplit('.').next().is_some_and(|t| t.len() >= 2 && t.chars().all(char::is_alphabetic)))))
}

/// The company a name stands for: nothing in it but the company and plain words.
fn company_in(name: &str) -> Option<&'static (&'static str, &'static [&'static str])> {
    let name = name.to_lowercase();
    COMPANIES.iter().find(|(company, _)| {
        let Some(at) = name.find(company) else { return false };
        let rest = format!("{} {}", &name[..at], &name[at + company.len()..]);
        let edge = |c: Option<char>| !c.is_some_and(char::is_alphanumeric);
        edge(name[..at].chars().next_back())
            && edge(name[at + company.len()..].chars().next())
            && rest.split(|c: char| !(c.is_alphanumeric() || c == '-' || c == '.')).filter(|w| w.chars().any(char::is_alphanumeric)).all(|w| PLAIN.contains(&w.trim_matches('.')))
    })
}

fn belongs(domain: &str, (company, more): &(&str, &[&str])) -> bool {
    more.contains(&domain) || domain.split('.').next().is_some_and(|label| label.contains(&company.replace([' ', '.'], "")))
}

pub(crate) fn check(name: &str, address: &str, raw: &[u8]) -> Option<SenderWarning> {
    let domain = domain_of(address)?;
    let warning = |sign, claimed: &str| Some(SenderWarning { sign, claimed: claimed.to_string(), address: address.to_string() });
    let message = MessageParser::default().parse(raw);
    let list = message.as_ref().is_some_and(|m| m.headers_raw().any(|(n, _)| n.eq_ignore_ascii_case("List-Id")));
    // A mailing list and a form write under their own address and name the person: "'ann@x.org' via Club".
    if !list && !name.to_lowercase().contains(" via ") {
        if let Some(other) = address_in(name) {
            if domain_of(other).is_some_and(|d| d != domain) {
                return warning(ForgerySign::NameIsAnotherAddress, other);
            }
        }
    }
    if let Some(company) = company_in(name) {
        if !belongs(&domain, company) {
            return warning(ForgerySign::NameIsACompany, name.trim());
        }
    }
    // The first one is the newest: put there by the server the letter came to.
    let result = message.as_ref().and_then(|m| {
        m.headers_raw().find(|(n, _)| n.eq_ignore_ascii_case("Authentication-Results")).map(|(_, v)| v.to_lowercase().replace(char::is_whitespace, " "))
    })?;
    let words: Vec<&str> = result.split([' ', ';']).collect();
    // A domain whose owner asks for nothing to be done (`p=none`) is often only badly set up; a list breaks
    // the signature by adding its own footer.
    if !list && words.contains(&"dmarc=fail") && !result.contains("p=none") {
        return warning(ForgerySign::ServerDoubts, &domain);
    }
    None
}

#[uniffi::export(async_runtime = "tokio")]
impl MailEngine {
    /// A sign that the letter's sender is forged. Reads the raw letter the page has just fetched; asks no server.
    pub async fn sender_warning(&self, account_id: String, mailbox: String, uid: u32) -> Result<Option<SenderWarning>, MailError> {
        let store = self.store.lock().unwrap();
        let Some(h) = store.header(&account_id, &mailbox, uid)? else { return Ok(None) };
        if store.accounts()?.iter().any(|a| a.id == account_id && a.email.eq_ignore_ascii_case(&h.from_addr)) && Some(&mailbox) == store.mailbox_for_role(&account_id, crate::MailboxRole::Sent)?.as_ref() {
            return Ok(None);
        }
        let raw = store.cached_raw(&account_id, &mailbox, uid)?.unwrap_or_default();
        Ok(check(&h.from_name, &h.from_addr, &raw))
    }
}

#[cfg(test)]
mod tests {
    use super::{check, ForgerySign};

    fn sign(name: &str, address: &str, headers: &str) -> Option<ForgerySign> {
        check(name, address, format!("{headers}From: x\r\n\r\nhi").as_bytes()).map(|w| w.sign)
    }

    #[test]
    fn a_name_that_is_somebody_elses_address() {
        assert_eq!(sign("service@paypal.com", "x@evil.example", ""), Some(ForgerySign::NameIsAnotherAddress));
        assert_eq!(sign("\"Anna <anna@bank.de>\"", "x@evil.example", ""), Some(ForgerySign::NameIsAnotherAddress));
        for (name, address) in [
            ("ann@mail.example.org", "ann@example.org"), ("'ann@x.org' via Club", "club@lists.example"), ("Ann @ Work", "ann@x.org"), ("Ann", "ann@x.org"),
            ("a@b", "ann@x.org"), ("", "ann@x.org"), ("ann@x.co.uk", "news@mail.x.co.uk"),
        ] {
            assert_eq!(sign(name, address, ""), None, "{name} <{address}>");
        }
        assert_eq!(sign("ann@x.org", "club@lists.example", "List-Id: <club.lists.example>\r\n"), None);
    }

    #[test]
    fn a_companys_name_on_a_strangers_address() {
        for (name, address) in [
            ("PayPal", "x@secure-pay.example"), ("PayPal Kundenservice", "x@gmail.com"), ("Amazon.de", "a@b.example"), ("DHL Paket", "info@parcel.example"),
            ("Служба поддержки Apple", "x@mail.example"), ("Sparkasse", "x@ionos.example"),
        ] {
            assert_eq!(sign(name, address, ""), Some(ForgerySign::NameIsACompany), "{name} <{address}>");
        }
        for (name, address) in [
            ("PayPal", "service@paypal.de"), ("Amazon.de", "versand@amazon.de"), ("Apple", "no_reply@email.apple.com"), ("Facebook", "x@facebookmail.com"),
            ("Google", "no-reply@accounts.google.com"), ("Deutsche Post", "x@deutschepost.de"), ("Steam Support", "noreply@steampowered.com"),
            // People and others who only have the word in their name.
            ("Fiona Apple", "fiona@music.example"), ("Applebee's", "x@applebees.example"), ("Telekom-Shop Müller", "x@mueller.example"), ("Steamboat", "x@boat.example"),
            ("Sparkasse Köln", "info@sparkasse-koelnbonn.de"),
        ] {
            assert_eq!(sign(name, address, ""), None, "{name} <{address}>");
        }
    }

    #[test]
    fn what_the_own_server_found() {
        let fail = "Authentication-Results: mx.example;\r\n\tspf=fail smtp.mailfrom=bank.de;\r\n\tdmarc=fail (p=REJECT) header.from=bank.de\r\n";
        assert_eq!(sign("Bank", "x@bank.de", fail), Some(ForgerySign::ServerDoubts));
        assert_eq!(sign("Bank", "x@bank.de", "Authentication-Results: mx.example; dmarc=pass header.from=bank.de\r\n"), None);
        assert_eq!(sign("Shop", "x@shop.de", "Authentication-Results: mx.example; dmarc=fail (p=NONE) header.from=shop.de\r\n"), None);
        // Only what the last server wrote counts: a header further down came with the letter.
        let older = format!("Authentication-Results: mx.example; dmarc=pass\r\n{fail}");
        assert_eq!(sign("Bank", "x@bank.de", &older), None);
        assert_eq!(sign("Ann", "ann@x.org", &format!("{fail}List-Id: <club.example>\r\n")), None);
    }
}
