use crate::model::AccountConfig;

/// What the "Add account" sheet fills in before the user types anything.
/// `needs_app_password` is the difference between a working setup and a
/// support thread: these providers reject the account password over IMAP and
/// say only "authentication failed".
#[derive(Debug, Clone, uniffi::Record)]
pub struct Suggestion {
    pub provider: String,
    pub imap_host: String,
    pub imap_port: u16,
    pub smtp_host: String,
    pub smtp_port: u16,
    /// The provider requires a generated app password, not the account one.
    pub needs_app_password: bool,
    /// Where the user goes to generate it. Empty when not applicable.
    pub app_password_url: String,
    /// True when the settings are a guess from the domain, not a known entry.
    pub guessed: bool,
    /// Names a provider-specific warning the app shows in the user's language
    /// (`outlook_oauth`, `gmx_imap`). Empty when there is nothing to say.
    pub note_key: String,
}

/// Known providers first, `imap.<domain>` / `smtp.<domain>` as the fallback —
/// which is what a self-hosted server set up by gryonixNexus looks like.
pub fn suggest(email: &str) -> Suggestion {
    let domain = email.rsplit('@').next().unwrap_or("").to_lowercase();

    let known = |provider: &str, imap: &str, smtp: &str, app_pw: bool, url: &str| Suggestion {
        provider: provider.to_string(),
        imap_host: imap.to_string(),
        imap_port: 993,
        smtp_host: smtp.to_string(),
        smtp_port: 465,
        needs_app_password: app_pw,
        app_password_url: url.to_string(),
        guessed: false,
        note_key: String::new(),
    };
    // iCloud and Outlook accept submission only on 587 with STARTTLS.
    let starttls = |mut s: Suggestion, note: &str| {
        s.smtp_port = 587;
        s.note_key = note.to_string();
        s
    };

    match domain.as_str() {
        "gmail.com" | "googlemail.com" => {
            let mut s = known(
                "Gmail",
                "imap.gmail.com",
                "smtp.gmail.com",
                true,
                "https://myaccount.google.com/apppasswords",
            );
            // Gmail is signed in to with an app password, not with OAuth.
            s.note_key = "gmail_app_password".to_string();
            s
        }
        "icloud.com" | "me.com" | "mac.com" => starttls(
            known(
                "iCloud",
                "imap.mail.me.com",
                "smtp.mail.me.com",
                true,
                "https://account.apple.com/account/manage",
            ),
            "",
        ),
        "outlook.com" | "hotmail.com" | "live.com" | "msn.com" => starttls(
            known(
                "Outlook",
                "outlook.office365.com",
                "smtp.office365.com",
                true,
                "https://account.microsoft.com/security",
            ),
            "outlook_oauth",
        ),
        "gmx.com" | "gmx.net" | "gmx.de" => starttls(
            known("GMX", "imap.gmx.net", "mail.gmx.net", false, ""),
            "gmx_imap",
        ),
        "aol.com" => known(
            "AOL",
            "imap.aol.com",
            "smtp.aol.com",
            true,
            "https://login.aol.com/account/security",
        ),
        "zoho.com" | "zohomail.com" => known("Zoho", "imap.zoho.com", "smtp.zoho.com", true, ""),
        "yahoo.com" | "ymail.com" | "rocketmail.com" => known(
            "Yahoo",
            "imap.mail.yahoo.com",
            "smtp.mail.yahoo.com",
            true,
            "https://login.yahoo.com/account/security",
        ),
        "fastmail.com" | "fastmail.fm" => known(
            "Fastmail",
            "imap.fastmail.com",
            "smtp.fastmail.com",
            true,
            "https://app.fastmail.com/settings/security/apppasswords",
        ),
        "yandex.ru" | "yandex.com" | "ya.ru" => known(
            "Yandex",
            "imap.yandex.ru",
            "smtp.yandex.ru",
            true,
            "https://id.yandex.ru/security/app-passwords",
        ),
        "mail.ru" | "inbox.ru" | "bk.ru" | "list.ru" => known(
            "Mail.ru",
            "imap.mail.ru",
            "smtp.mail.ru",
            true,
            "https://account.mail.ru/user/2-step-auth/passwords",
        ),
        // Proton speaks IMAP only through the local Bridge process.
        "proton.me" | "protonmail.com" | "pm.me" => Suggestion {
            provider: "Proton Mail Bridge".to_string(),
            imap_host: "127.0.0.1".to_string(),
            imap_port: 1143,
            smtp_host: "127.0.0.1".to_string(),
            smtp_port: 1025,
            needs_app_password: true,
            app_password_url: "https://proton.me/mail/bridge".to_string(),
            guessed: false,
            note_key: String::new(),
        },
        "" => Suggestion {
            provider: String::new(),
            imap_host: String::new(),
            imap_port: 993,
            smtp_host: String::new(),
            smtp_port: 465,
            needs_app_password: false,
            app_password_url: String::new(),
            guessed: true,
            note_key: String::new(),
        },
        other => Suggestion {
            provider: other.to_string(),
            imap_host: format!("imap.{other}"),
            imap_port: 993,
            smtp_host: format!("smtp.{other}"),
            smtp_port: 465,
            needs_app_password: false,
            app_password_url: String::new(),
            guessed: true,
            note_key: String::new(),
        },
    }
}

/// The suggestion as a ready-to-edit account, so the sheet has one source of
/// truth instead of copying fields around in Swift.
#[uniffi::export]
pub fn suggest_account(email: String, account_id: String) -> AccountConfig {
    let s = suggest(&email);
    AccountConfig {
        id: account_id,
        email: email.clone(),
        display_name: String::new(),
        imap_host: s.imap_host,
        imap_port: s.imap_port,
        smtp_host: s.smtp_host,
        smtp_port: s.smtp_port,
        login: email,
        protocol: crate::model::MailProtocol::Imap,
        jmap_url: String::new(),
        ..Default::default()
    }
}

/// A JMAP account to start from. Fastmail is the one provider whose session
/// URL is not discoverable from the domain; for everything else the sheet
/// asks for the server, and the engine resolves `/.well-known/jmap` itself.
#[uniffi::export]
pub fn suggest_jmap_account(email: String, account_id: String) -> AccountConfig {
    let domain = email.rsplit('@').next().unwrap_or("").to_lowercase();
    let jmap_url = match domain.as_str() {
        "fastmail.com" | "fastmail.fm" | "messagingengine.com" => {
            "https://api.fastmail.com/jmap/session".to_string()
        }
        _ => String::new(),
    };
    AccountConfig {
        id: account_id,
        email: email.clone(),
        display_name: String::new(),
        imap_host: String::new(),
        imap_port: 0,
        smtp_host: String::new(),
        smtp_port: 0,
        login: email,
        protocol: crate::model::MailProtocol::Jmap,
        jmap_url,
        ..Default::default()
    }
}

/// A Microsoft 365 / Outlook.com account read through Microsoft Graph. It
/// needs no server settings: the sign-in (Microsoft's, in the browser) is all.
#[uniffi::export]
pub fn suggest_graph_account(email: String, account_id: String) -> AccountConfig {
    AccountConfig {
        id: account_id,
        email,
        display_name: String::new(),
        imap_host: String::new(),
        imap_port: 0,
        smtp_host: String::new(),
        smtp_port: 0,
        login: String::new(),
        protocol: crate::model::MailProtocol::Graph,
        jmap_url: String::new(),
        ..Default::default()
    }
}

/// An account on a company's own Exchange server, over EWS. `server` may be
/// empty: the engine then asks the domain's Autodiscover service.
#[uniffi::export]
pub fn suggest_ews_account(email: String, account_id: String, server: String) -> AccountConfig {
    AccountConfig {
        id: account_id,
        email: email.clone(),
        display_name: String::new(),
        imap_host: String::new(),
        imap_port: 0,
        smtp_host: String::new(),
        smtp_port: 0,
        login: email,
        protocol: crate::model::MailProtocol::Ews,
        jmap_url: server,
        ..Default::default()
    }
}

#[uniffi::export]
pub fn suggest_settings(email: String) -> Suggestion {
    suggest(&email)
}

/// The domains to look for servers on: the address's own, then each parent down to the
/// registrable one (`student.uni.example` → `uni.example`). Schools and companies often keep
/// the mail server on the parent domain, not on the subdomain the addresses use.
fn candidate_domains(domain: &str) -> Vec<String> {
    let labels: Vec<&str> = domain.split('.').filter(|l| !l.is_empty()).collect();
    (0..labels.len().saturating_sub(1)).map(|i| labels[i..].join("."))
        .filter(|d| d == domain || crate::netpolicy::registered(d).is_some())
        .collect()
}

/// The host names worth trying, in order, for one kind of server.
fn candidate_hosts(domain: &str, first: &str) -> Vec<String> {
    candidate_domains(domain)
        .iter()
        .flat_map(|d| [format!("{first}.{d}"), format!("mail.{d}"), d.clone()])
        .collect()
}

/// Whether something answers on `host:port` within a short time.
async fn answers(host: &str, port: u16) -> bool {
    let connect = tokio::net::TcpStream::connect((host, port));
    matches!(tokio::time::timeout(std::time::Duration::from_secs(3), connect).await, Ok(Ok(_)))
}

/// The first host of `hosts` that answers on one of `ports`; all are asked at once.
async fn first_answering(hosts: Vec<String>, ports: &[u16]) -> Option<(String, u16)> {
    let mut tries = Vec::new();
    for host in &hosts {
        for &port in ports {
            let host = host.clone();
            tries.push(tokio::spawn(async move { answers(&host, port).await.then_some((host, port)) }));
        }
    }
    // Kept in the order of `hosts` and `ports`: the likelier name wins, not the quicker one.
    let mut found = None;
    for t in tries {
        if let Ok(Some(hit)) = t.await {
            if found.is_none() {
                found = Some(hit);
            }
        }
    }
    found
}

/// The settings for an address, checked against the network: for a domain that is not a
/// known provider the guessed `imap.<domain>` often does not exist at all, so the usual
/// names on the domain and its parents are tried and the first server that answers is
/// taken. A known provider is returned as it is.
#[uniffi::export(async_runtime = "tokio")]
pub async fn discover_settings(email: String) -> Suggestion {
    let mut s = suggest(&email);
    if !s.guessed {
        return s;
    }
    let domain = email.rsplit('@').next().unwrap_or("").to_lowercase();
    if domain.is_empty() {
        return s;
    }
    let (imap, smtp) = tokio::join!(
        first_answering(candidate_hosts(&domain, "imap"), &[993, 143]),
        first_answering(candidate_hosts(&domain, "smtp"), &[465, 587]),
    );
    if let Some((host, port)) = imap {
        s.imap_host = host;
        s.imap_port = port;
    }
    if let Some((host, mut port)) = smtp {
        // An Exchange may keep 465 for its own servers and take passwords on 587 only.
        if port == 465
            && crate::smtp_client::takes_password(&host, 465).await == Some(false)
            && crate::smtp_client::takes_password(&host, 587).await == Some(true)
        {
            port = 587;
        }
        s.smtp_host = host;
        s.smtp_port = port;
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parent_domains_are_tried_after_the_address_domain() {
        assert_eq!(candidate_domains("student.uni.example"), vec!["student.uni.example", "uni.example"]);
        assert_eq!(candidate_domains("example.org"), vec!["example.org"]);
        let hosts = candidate_hosts("student.uni.example", "imap");
        assert_eq!(&hosts[..3], &["imap.student.uni.example", "mail.student.uni.example", "student.uni.example"]);
        assert!(hosts.contains(&"mail.uni.example".to_string()));
    }

    #[test]
    fn known_provider_is_not_a_guess() {
        let s = suggest("someone@gmail.com");
        assert_eq!(s.imap_host, "imap.gmail.com");
        assert!(s.needs_app_password);
        assert!(!s.guessed);
    }

    #[test]
    fn self_hosted_domain_falls_back_to_the_usual_names() {
        let s = suggest("me@example.org");
        assert_eq!(s.imap_host, "imap.example.org");
        assert_eq!(s.smtp_host, "smtp.example.org");
        assert!(s.guessed);
        assert!(!s.needs_app_password);
    }

    #[test]
    fn proton_points_at_the_local_bridge() {
        let s = suggest("me@proton.me");
        assert_eq!(s.imap_host, "127.0.0.1");
        assert_eq!(s.imap_port, 1143);
    }

    #[test]
    fn account_template_keeps_login_as_the_full_address() {
        let a = suggest_account("me@gmail.com".into(), "acc-1".into());
        assert_eq!(a.login, "me@gmail.com");
        assert_eq!(a.smtp_port, 465);
    }
}

#[cfg(test)]
mod provider_tests {
    use super::suggest;

    #[test]
    fn icloud_and_outlook_submit_on_587() {
        assert_eq!(suggest("a@icloud.com").smtp_port, 587);
        assert_eq!(suggest("a@me.com").imap_host, "imap.mail.me.com");
        let o = suggest("a@outlook.com");
        assert_eq!(o.smtp_port, 587);
        assert!(!o.note_key.is_empty());
    }

    #[test]
    fn gmail_keeps_implicit_tls_and_wants_an_app_password() {
        let g = suggest("a@gmail.com");
        assert_eq!((g.imap_port, g.smtp_port), (993, 465));
        assert!(g.needs_app_password && !g.guessed);
        assert_eq!(g.note_key, "gmail_app_password");
    }
}

