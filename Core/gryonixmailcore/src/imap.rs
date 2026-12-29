use std::sync::Arc;
use std::time::Duration;

use tokio::sync::Notify;

use async_imap::extensions::idle::IdleResponse;
use async_imap::types::NameAttribute;
use async_imap::{Client, Session};
use futures::TryStreamExt;
use mail_parser::{Address as ParsedAddress, HeaderValue, MessageParser};

use crate::error::MailError;
use crate::model::{AccountConfig, ConnectionSecurity, MailboxInfo, MailboxRole, MessageBody, MessageHeader};
use crate::tls::MailStream;
use crate::pool::Lease;

/// The connection is encrypted the way the mailbox says: TLS from the first
/// byte (the default), STARTTLS, or — only when the person chose it — not at all.
pub type ImapSession = Session<MailStream>;

/// How much of a header block we are willing to read before deciding the
/// server is misbehaving.
const HEADER_QUERY: &str = "(UID FLAGS RFC822.SIZE INTERNALDATE BODY.PEEK[HEADER])";

pub async fn connect(
    host: &str,
    port: u16,
    login: &str,
    password: &str,
    security: ConnectionSecurity,
    pin: &str,
) -> Result<ImapSession, MailError> {
    let stream = crate::tls::open_imap(host, port, security, pin).await?;
    sign_in(Client::new(stream), login, password).await
}

/// Connect the way an account is set up to.
pub async fn connect_account(config: &AccountConfig, password: &str) -> Result<ImapSession, MailError> {
    connect(
        &config.imap_host,
        config.imap_port,
        &config.login,
        password,
        config.imap_security,
        &config.trusted_cert,
    )
    .await
}

/// NTLM as an IMAP `AUTHENTICATE` mechanism (Exchange and other Windows-domain
/// servers): the opening, then the answer to the server's challenge.
struct NtlmAuth(crate::ntlm::Sasl);

impl async_imap::Authenticator for NtlmAuth {
    type Response = Vec<u8>;

    fn process(&mut self, challenge: &[u8]) -> Self::Response {
        self.0.step(challenge)
    }
}

/// Sign in: an access token with `AUTHENTICATE XOAUTH2`, a password with
/// `LOGIN`, and — when the server refuses that — with NTLM, which is what a
/// domain server may accept in place of a plain password.
pub(crate) async fn sign_in<T>(
    client: Client<T>,
    login: &str,
    password: &str,
) -> Result<Session<T>, MailError>
where
    T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + std::fmt::Debug + Send,
{
    let refused = |(e, _client): (async_imap::error::Error, _)| match e {
        // A refused LOGIN comes back as a tagged NO, not as an IO failure.
        async_imap::error::Error::No(msg) => MailError::Auth { message: msg },
        other => MailError::from(other),
    };
    match crate::auth::oauth_token(password) {
        Some(token) => client
            .authenticate(
                "XOAUTH2",
                crate::auth::XOauth2 { user: login.to_string(), token: token.to_string() },
            )
            .await
            .map_err(refused),
        None => match client.login(login, password).await {
            Ok(session) => Ok(session),
            Err((async_imap::error::Error::No(first), client)) => {
                let creds = crate::ntlm::Creds::parse(login, password);
                match client.authenticate("NTLM", NtlmAuth(crate::ntlm::Sasl::new(creds))).await {
                    Ok(session) => Ok(session),
                    // Both refused: the server's own words for the first.
                    Err(_) => Err(MailError::Auth { message: first }),
                }
            }
            Err(other) => Err(refused(other)),
        },
    }
}

/// LIST every folder, with the well-known ones tagged. Counts are left at zero
/// here: STATUS on every folder turns a fast sidebar into a slow one, so the
/// counts are filled by whatever folder the user actually opens.
pub async fn list_mailboxes(session: &mut ImapSession) -> Result<Vec<MailboxInfo>, MailError> {
    let names = session.list(Some(""), Some("*")).await?;
    let names: Vec<_> = names.try_collect().await?;

    // A role the server has marked itself is that folder's alone, whatever another is called.
    let marked: Vec<MailboxRole> = names.iter().filter_map(|n| attribute_role(n.attributes())).collect();
    let mut out = Vec::with_capacity(names.len());
    for name in names {
        // \Noselect folders are pure containers — showing them gets the user
        // an error when they click.
        if name.attributes().contains(&NameAttribute::NoSelect) {
            continue;
        }
        let raw = name.name().to_string();
        let delimiter = name.delimiter().unwrap_or("/");
        let display = raw.rsplit(delimiter).next().unwrap_or(&raw).to_string();
        let mut role = role_of(&raw, name.attributes());
        if attribute_role(name.attributes()).is_none() && marked.contains(&role) {
            role = MailboxRole::Other;
        }
        out.push(MailboxInfo {
            role,
            display_name: decode_mutf7(&display),
            name: raw,
            total: 0,
            unread: 0,
        });
    }
    Ok(out)
}

/// Make a folder at the top level and return the name it was given: the
/// server's own separator cannot be part of a name, so it is replaced.
/// A folder that is already there is not an error.
pub async fn create_mailbox(session: &mut ImapSession, name: &str) -> Result<String, MailError> {
    let delimiter = {
        let found = session.list(Some(""), Some("")).await?;
        let found: Vec<_> = found.try_collect().await?;
        found.first().and_then(|n| n.delimiter()).unwrap_or("/").to_string()
    };
    let clean = name.replace(delimiter.as_str(), "-");
    if let Err(e) = session.create(&clean).await {
        let text = e.to_string().to_lowercase();
        if !(text.contains("exist") || text.contains("already")) {
            return Err(e.into());
        }
    }
    // Some servers need a new folder to be subscribed before clients list it.
    let _ = session.subscribe(&clean).await;
    Ok(clean)
}

/// RFC 6154 attributes first; the name only when the server sends none. Both
/// have to be here — Gmail sends attributes, plenty of Dovecot setups do not.
fn role_of(name: &str, attributes: &[NameAttribute]) -> MailboxRole {
    attribute_role(attributes).unwrap_or_else(|| role_by_name(name))
}

fn attribute_role(attributes: &[NameAttribute]) -> Option<MailboxRole> {
    attributes.iter().find_map(|attr| match attr {
        NameAttribute::Sent => Some(MailboxRole::Sent),
        NameAttribute::Drafts => Some(MailboxRole::Drafts),
        NameAttribute::Trash => Some(MailboxRole::Trash),
        NameAttribute::Junk => Some(MailboxRole::Junk),
        // Not `All`: Gmail's "All Mail" holds every inbox letter once more, and conversations
        // are put together with the archive's letters.
        NameAttribute::Archive => Some(MailboxRole::Archive),
        _ => None,
    })
}

/// The names the usual programs and servers give these folders. Exchange sends no attributes
/// over IMAP and names them in the mailbox's own language ("Gesendete Elemente").
fn role_by_name(name: &str) -> MailboxRole {
    let name = decode_mutf7(name);
    let leaf = name.rsplit(['/', '.']).next().unwrap_or(&name).trim().to_lowercase();
    match leaf.as_str() {
        "inbox" => MailboxRole::Inbox,
        "sent" | "sent items" | "sent messages" | "sent mail" | "отправленные" | "надіслані" | "відправлені"
        | "gesendet" | "gesendete elemente" | "gesendete objekte" | "gesendete nachrichten"
        | "éléments envoyés" | "messages envoyés" | "envoyés" | "elementos enviados" | "enviados"
        | "itens enviados" | "posta inviata" | "elementi inviati" | "inviati" | "verzonden items"
        | "verzonden" | "elementy wysłane" | "wysłane" | "skickat" | "sendt post" | "sendt"
        | "sendte elementer" | "odeslaná pošta" | "odoslaná pošta" | "elküldött elemek"
        | "elemente trimise" | "poslano" | "poslane stavke" | "lähetetyt" | "saadetud" | "изпратени"
        | "απεσταλμένα" | "送信済みアイテム" | "送信済み" | "已发送邮件" | "已发送" => MailboxRole::Sent,
        "draft" | "drafts" | "черновики" | "чернетки" | "entwurf" | "entwürfe" | "brouillons" | "borradores"
        | "rascunhos" | "bozze" | "concepten" | "wersje robocze" | "robocze" | "utkast" | "kladder"
        | "koncepty" | "piszkozatok" | "schițe" | "skice" | "osnutki" | "luonnokset" | "чернови"
        | "πρόχειρα" | "下書き" | "草稿" => MailboxRole::Drafts,
        "trash" | "bin" | "deleted" | "deleted items" | "deleted messages" | "корзина" | "удалённые" | "удаленные"
        | "видалені" | "кошик" | "gelöschte elemente" | "gelöschte objekte" | "papierkorb"
        | "éléments supprimés" | "corbeille" | "elementos eliminados" | "papelera" | "itens excluídos"
        | "posta eliminata" | "cestino" | "verwijderde items" | "prullenbak" | "elementy usunięte"
        | "kosz" | "borttaget" | "slettet post" | "slettede elementer" | "odstraněná pošta"
        | "odstránená pošta" | "törölt elemek" | "elemente șterse" | "削除済みアイテム" | "已删除邮件" => MailboxRole::Trash,
        "junk" | "spam" | "junk email" | "junk e-mail" | "junk-e-mail" | "junk mail" | "bulk mail" | "спам"
        | "нежелательная почта" | "небажана пошта" | "spamverdacht" | "courrier indésirable"
        | "indésirables" | "correo no deseado" | "lixo eletrônico" | "posta indesiderata"
        | "ongewenste e-mail" | "wiadomości-śmieci" | "skräppost" | "uønsket mail"
        | "søppelpost" | "nevyžádaná pošta" | "nevyžiadaná pošta" | "levélszemét" | "迷惑メール" | "垃圾邮件" => MailboxRole::Junk,
        "archive" | "archives" | "архив" | "архів" | "archiv" | "archivo" | "arquivo" | "archivio"
        | "archief" | "archiwum" | "arkiv" => MailboxRole::Archive,
        _ => MailboxRole::Other,
    }
}

/// Folder names travel in "modified UTF-7" (RFC 3501, 5.1.3): "Entw&APw-rfe" is "Entwürfe".
/// What is not well formed stays as it came.
fn decode_mutf7(name: &str) -> String {
    use base64::engine::{general_purpose::NO_PAD, GeneralPurpose};
    use base64::Engine;
    let engine = GeneralPurpose::new(&base64::alphabet::IMAP_MUTF7, NO_PAD);
    let mut out = String::new();
    let mut rest = name;
    while let Some(start) = rest.find('&') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        let Some(end) = after.find('-') else {
            out.push_str(&rest[start..]);
            return out;
        };
        let code = &after[..end];
        let text = if code.is_empty() {
            Some("&".to_string())
        } else {
            engine.decode(code).ok().filter(|b| b.len() % 2 == 0).and_then(|bytes| {
                let units: Vec<u16> = bytes.chunks_exact(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
                String::from_utf16(&units).ok()
            })
        };
        match text {
            Some(t) => out.push_str(&t),
            None => out.push_str(&rest[start..start + end + 2]),
        }
        rest = &after[end + 1..];
    }
    out.push_str(rest);
    out
}

pub struct SelectedMailbox {
    pub uidvalidity: u32,
    pub exists: u32,
}

pub async fn select(session: &mut ImapSession, mailbox: &str) -> Result<SelectedMailbox, MailError> {
    let selected = session.select(mailbox).await?;
    Ok(SelectedMailbox {
        uidvalidity: selected.uid_validity.unwrap_or(0),
        exists: selected.exists,
    })
}

/// Envelopes for the newest `window` messages. UID-based throughout: sequence
/// numbers shift under any concurrent expunge, UIDs do not.
pub async fn fetch_headers(
    session: &mut ImapSession,
    account_id: &str,
    mailbox: &str,
    exists: u32,
    window: u32,
) -> Result<Vec<MessageHeader>, MailError> {
    if exists == 0 {
        return Ok(vec![]);
    }
    // Sequence range for the newest `window`, then ask for their UIDs — the
    // server maps it, and we never guess a UID we have not been told.
    let first = exists.saturating_sub(window.saturating_sub(1)).max(1);
    fetch_range(session, account_id, mailbox, &format!("{first}:{exists}")).await
}

/// The page BELOW what is cached — the older half of "load more".
///
/// **Anchored on a UID and resolved to sequence numbers by the server.** The
/// alternative was `UID FETCH 1:<oldest-1>`, which asks for the whole rest of
/// the folder and then throws most of it away, and `UID SEARCH UID 1:<oldest-1>`,
/// which is one round trip that answers with every older UID there is — two
/// hundred thousand numbers in a mailbox somebody has had for a decade. A
/// SEARCH for the anchor alone costs one number back, and the page under it is
/// then an ordinary sequence range.
///
/// The anchor is looked up FRESH, after the SELECT that precedes this call, so
/// an expunge between pages moves the range rather than skipping a message. If
/// the anchor itself was expunged, the search for it comes back empty and the
/// range form (`1:<uid>`, newest match) answers with the message that now sits
/// where it was.
pub async fn fetch_older_headers(
    session: &mut ImapSession,
    account_id: &str,
    mailbox: &str,
    before_uid: u32,
    count: u32,
) -> Result<Vec<MessageHeader>, MailError> {
    if before_uid <= 1 || count == 0 {
        return Ok(vec![]);
    }
    let anchor = match sequence_of(session, &format!("UID {before_uid}")).await? {
        Some(seq) => seq,
        None => match sequence_of(session, &format!("UID 1:{before_uid}")).await? {
            Some(seq) => seq,
            None => return Ok(vec![]),
        },
    };
    if anchor <= 1 {
        return Ok(vec![]);
    }
    let last = anchor - 1;
    let first = last.saturating_sub(count.saturating_sub(1)).max(1);
    fetch_range(session, account_id, mailbox, &format!("{first}:{last}")).await
}

/// The highest sequence number a SEARCH matches, or `None` for no match.
/// Highest and not lowest: every caller here is asking "where does the newest
/// message satisfying this sit", and a lowest would page from the wrong end.
async fn sequence_of(session: &mut ImapSession, query: &str) -> Result<Option<u32>, MailError> {
    let found = session.search(query).await?;
    Ok(found.into_iter().max())
}

/// Headers of everything with a UID above `after`. The answer to "what is
/// new" in one round trip, instead of re-reading the whole window.
///
/// `UID FETCH n:*` always includes the highest message even when it is below
/// `n` (the `*` is the largest UID, and a reversed range is legal), so the
/// result is filtered rather than trusted.
pub async fn fetch_headers_after(
    session: &mut ImapSession,
    account_id: &str,
    mailbox: &str,
    after: u32,
) -> Result<Vec<MessageHeader>, MailError> {
    let fetches = session
        .uid_fetch(format!("{}:*", after.saturating_add(1)), HEADER_QUERY)
        .await?;
    let fetches: Vec<_> = fetches.try_collect().await?;
    let mut out = parse_fetches(account_id, mailbox, fetches);
    out.retain(|h| h.uid > after);
    Ok(out)
}

/// The headers of just these letters.
pub async fn fetch_headers_of(session: &mut ImapSession, account_id: &str, mailbox: &str, uids: &[u32]) -> Result<Vec<MessageHeader>, MailError> {
    let set = uids.iter().map(|u| u.to_string()).collect::<Vec<_>>().join(",");
    let fetches = session.uid_fetch(set, HEADER_QUERY).await?;
    let fetches: Vec<_> = fetches.try_collect().await?;
    Ok(parse_fetches(account_id, mailbox, fetches))
}

/// Flags of every message from `from` up, nothing else. Tiny compared with a
/// header fetch; it is how a read-elsewhere or an expunge-elsewhere shows up.
pub async fn fetch_flags_from(
    session: &mut ImapSession,
    from: u32,
) -> Result<Vec<(u32, bool, bool)>, MailError> {
    let fetches = session.uid_fetch(format!("{from}:*"), "(UID FLAGS)").await?;
    let fetches: Vec<_> = fetches.try_collect().await?;
    Ok(fetches
        .iter()
        .filter_map(|f| {
            let uid = f.uid?;
            let flags: Vec<_> = f.flags().collect();
            let seen = flags.iter().any(|fl| matches!(fl, async_imap::types::Flag::Seen));
            let flagged = flags.iter().any(|fl| matches!(fl, async_imap::types::Flag::Flagged));
            Some((uid, seen, flagged))
        })
        .collect())
}

/// One FETCH of a sequence range, parsed into headers.
async fn fetch_range(
    session: &mut ImapSession,
    account_id: &str,
    mailbox: &str,
    range: &str,
) -> Result<Vec<MessageHeader>, MailError> {
    let fetches = session.fetch(range, HEADER_QUERY).await?;
    let fetches: Vec<_> = fetches.try_collect().await?;
    Ok(parse_fetches(account_id, mailbox, fetches))
}

fn parse_fetches(
    account_id: &str,
    mailbox: &str,
    fetches: Vec<async_imap::types::Fetch>,
) -> Vec<MessageHeader> {

    let parser = MessageParser::default();
    let mut out = Vec::with_capacity(fetches.len());
    for f in fetches {
        let Some(uid) = f.uid else { continue };
        let flags: Vec<_> = f.flags().collect();
        let seen = flags.iter().any(|fl| matches!(fl, async_imap::types::Flag::Seen));
        let flagged = flags.iter().any(|fl| matches!(fl, async_imap::types::Flag::Flagged));
        let date_unix = f.internal_date().map(|d| d.timestamp()).unwrap_or(0);
        let size = f.size.unwrap_or(0);

        let parsed = f.header().and_then(|h| parser.parse_headers(h));
        let fields = parsed.as_ref().map(|msg| {
            let (from_name, from_addr) = first_address(msg.from());
            HeaderFields {
                subject: msg.subject().unwrap_or_default().to_string(),
                from_name,
                from_addr,
                to_addrs: all_addresses(msg.to()),
                cc_addrs: all_addresses(msg.cc()),
                reply_to: all_addresses(msg.reply_to()),
                message_id: msg.message_id().unwrap_or_default().to_string(),
                in_reply_to: message_ids(msg.in_reply_to()).join(" "),
                references: message_ids(msg.references()).join(" "),
            }
        });
        let fields = fields.unwrap_or_default();

        out.push(MessageHeader {
            account_id: account_id.to_string(),
            mailbox: mailbox.to_string(),
            uid,
            subject: fields.subject,
            from_name: fields.from_name,
            from_addr: fields.from_addr,
            to_addrs: fields.to_addrs,
            cc_addrs: fields.cc_addrs,
            reply_to: fields.reply_to,
            message_id: fields.message_id,
            in_reply_to: fields.in_reply_to,
            references: fields.references,
            date_unix,
            seen,
            flagged,
            has_attachments: false,
            preview: String::new(),
            size,
        });
    }
    out
}

/// Whole message by UID. PEEK so that opening a message in the reader is not
/// what marks it read — that is a deliberate act, done by `store_seen`.
pub async fn fetch_body(
    session: &mut ImapSession,
    uid: u32,
) -> Result<(MessageBody, Vec<u8>), MailError> {
    let raw = fetch_raw(session, uid).await?;
    let body = crate::mime::parse_body(uid, &raw);
    Ok((body, raw))
}

pub async fn store_flag(
    session: &mut ImapSession,
    uid: u32,
    flag: &str,
    on: bool,
) -> Result<(), MailError> {
    let op = if on { "+FLAGS.SILENT" } else { "-FLAGS.SILENT" };
    let updates = session
        .uid_store(uid.to_string(), format!("{op} ({flag})"))
        .await?;
    let _: Vec<_> = updates.try_collect().await?;
    Ok(())
}

/// Cheapest possible "are you still there". A pooled session that has been
/// sitting gets one of these before it is trusted with a real command.
pub async fn ping(session: &mut ImapSession) -> Result<(), MailError> {
    session.noop().await?;
    Ok(())
}

/// SELECT only when the session is not already on that folder. Re-selecting is
/// a round trip and, on some servers, a re-read of the whole folder state.
pub async fn ensure_selected(lease: &mut Lease, mailbox: &str) -> Result<(), MailError> {
    if lease.mailbox.as_deref() == Some(mailbox) {
        return Ok(());
    }
    // Forget the old folder before the command, not after: a SELECT that fails
    // leaves the session with no mailbox selected, not with the previous one.
    lease.mailbox = None;
    select(&mut lease.session, mailbox).await?;
    lease.mailbox = Some(mailbox.to_string());
    Ok(())
}

/// Park on the selected folder until the server says something changed.
///
/// Returns the session either way, because the caller wants it back in the
/// pool: an IDLE that timed out is a perfectly healthy connection. `true`
/// means "something happened, go re-sync", `false` means the timeout won.
pub async fn idle_for(
    session: ImapSession,
    timeout: Duration,
    stop: Arc<Notify>,
) -> Result<(ImapSession, bool), MailError> {
    let mut handle = session.idle();
    handle.init().await?;
    // `wait_with_timeout` borrows the handle until the future resolves, which
    // is why `done` cannot be called until after this block.
    let outcome = {
        let (wait, _interrupt) = handle.wait_with_timeout(timeout);
        tokio::pin!(wait);
        tokio::select! {
            responded = &mut wait => Some(responded?),
            // Somebody wants this connection back. DONE below is what actually
            // ends the IDLE; abandoning the socket would leave the server
            // holding it until its own timeout.
            _ = stop.notified() => None,
        }
    };
    let session = handle.done().await?;
    Ok((session, matches!(outcome, Some(IdleResponse::NewData(_)))))
}

/// Put a message the client built into a folder on the server — how a draft
/// and a copy of what we sent get there. `flags` is IMAP's parenthesised form,
/// e.g. `(\Draft)`.
pub async fn append(
    session: &mut ImapSession,
    mailbox: &str,
    flags: Option<&str>,
    raw: &[u8],
) -> Result<(), MailError> {
    session.append(mailbox, flags, None, raw).await?;
    Ok(())
}

/// Server-side move, with a copy+delete fallback for the servers that never
/// implemented RFC 6851. The fallback leaves the original flagged `\Deleted`
/// and expunges it, which is the historical way and what those servers expect.
pub async fn move_uid(
    session: &mut ImapSession,
    uid: u32,
    destination: &str,
) -> Result<(), MailError> {
    if session.uid_mv(uid.to_string(), destination).await.is_ok() {
        return Ok(());
    }
    session.uid_copy(uid.to_string(), destination).await?;
    expunge_uid(session, uid).await
}

/// Really remove one message: flag it `\Deleted`, then expunge.
///
/// `UID EXPUNGE` (RFC 4315) takes exactly the one message. Servers without it
/// only have plain `EXPUNGE`, which also clears anything else already flagged
/// deleted in this folder — the historical behaviour, and the reason nothing
/// in this client leaves messages sitting flagged.
pub async fn expunge_uid(session: &mut ImapSession, uid: u32) -> Result<(), MailError> {
    store_flag(session, uid, "\\Deleted", true).await?;

    let uidplus = match session.uid_expunge(uid.to_string()).await {
        Ok(stream) => {
            let _: Vec<_> = stream.try_collect().await?;
            true
        }
        Err(_) => false,
    };
    if !uidplus {
        let stream = session.expunge().await?;
        let _: Vec<_> = stream.try_collect().await?;
    }
    Ok(())
}

/// Whether the server keeps its own copy of everything we send. Gmail does,
/// and appending to Sent there gets the user two of every message.
pub async fn files_sent_mail_itself(session: &mut ImapSession) -> bool {
    match session.capabilities().await {
        Ok(caps) => caps.iter().any(|c| {
            matches!(c, async_imap::types::Capability::Atom(name) if name.eq_ignore_ascii_case("X-GM-EXT-1"))
        }),
        Err(_) => false,
    }
}

/// The raw bytes of one message, straight from the server, uncached.
pub async fn fetch_raw(session: &mut ImapSession, uid: u32) -> Result<Vec<u8>, MailError> {
    let fetches = session.uid_fetch(uid.to_string(), "(BODY.PEEK[])").await?;
    let fetches: Vec<_> = fetches.try_collect().await?;
    fetches
        .iter()
        .find_map(|f| f.body().map(|b| b.to_vec()))
        .ok_or_else(|| MailError::NotFound { what: format!("body of uid {uid}") })
}

fn first_address(addr: Option<&ParsedAddress>) -> (String, String) {
    let Some(list) = addr.and_then(|a| a.clone().into_list().into_iter().next()) else {
        return (String::new(), String::new());
    };
    (
        list.name().unwrap_or_default().to_string(),
        list.address().unwrap_or_default().to_string(),
    )
}

fn all_addresses(addr: Option<&ParsedAddress>) -> String {
    let Some(a) = addr else { return String::new() };
    a.clone()
        .into_list()
        .iter()
        .filter_map(|x| x.address().map(|s| s.to_string()))
        .collect::<Vec<_>>()
        .join(", ")
}

/// What one header block yields. A struct rather than a tuple because there
/// are now nine of these and a tuple of nine strings is a bug waiting to be
/// written.
#[derive(Default)]
struct HeaderFields {
    subject: String,
    from_name: String,
    from_addr: String,
    to_addrs: String,
    cc_addrs: String,
    reply_to: String,
    message_id: String,
    in_reply_to: String,
    references: String,
}

/// Message ids are stored without their angle brackets throughout the core;
/// they are put back exactly where RFC 5322 wants them, when a header is
/// written.
fn message_ids(value: &HeaderValue) -> Vec<String> {
    match value {
        HeaderValue::Text(one) => vec![one.trim().to_string()],
        HeaderValue::TextList(many) => many.iter().map(|s| s.trim().to_string()).collect(),
        _ => vec![],
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::{TcpListener, TcpStream};

    /// A Windows-domain server: LOGIN is refused, `AUTHENTICATE NTLM` is the way in.
    #[tokio::test]
    async fn a_refused_password_login_falls_back_to_ntlm() {
        let b64 = base64::engine::general_purpose::STANDARD;
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (sock, _) = listener.accept().await.unwrap();
            let mut io = BufReader::new(sock);
            async fn line(io: &mut BufReader<TcpStream>) -> String {
                let mut l = String::new();
                io.read_line(&mut l).await.unwrap();
                l.trim_end().to_string()
            }
            let b64 = base64::engine::general_purpose::STANDARD;
            io.get_mut().write_all(b"* OK ready\r\n").await.unwrap();
            let login = line(&mut io).await;
            let tag = login.split(' ').next().unwrap().to_string();
            assert!(login.contains("LOGIN"));
            io.get_mut().write_all(format!("{tag} NO LOGIN failed.\r\n").as_bytes()).await.unwrap();
            let auth = line(&mut io).await;
            let tag = auth.split(' ').next().unwrap().to_string();
            assert!(auth.ends_with("AUTHENTICATE NTLM"), "{auth}");
            io.get_mut().write_all(b"+ \r\n").await.unwrap();
            let opening = b64.decode(line(&mut io).await).unwrap();
            assert_eq!(&opening[8..12], &1u32.to_le_bytes());
            io.get_mut()
                .write_all(format!("+ {}\r\n", b64.encode(crate::ntlm::test_challenge())).as_bytes())
                .await
                .unwrap();
            let answer = b64.decode(line(&mut io).await).unwrap();
            assert_eq!(&answer[8..12], &3u32.to_le_bytes());
            io.get_mut().write_all(format!("{tag} OK AUTHENTICATE completed.\r\n").as_bytes()).await.unwrap();
            String::from_utf8_lossy(&answer).replace('\0', "")
        });
        let tcp = TcpStream::connect(addr).await.unwrap();
        let session = sign_in(Client::new(tcp), "CORP\\anna", "secret").await;
        assert!(session.is_ok(), "{:?}", session.err());
        let answer = server.await.unwrap();
        assert!(answer.contains("CORP") && answer.contains("anna"));
        let _ = b64;
    }

    /// Both ways refused: the error is the server's own words for the password.
    #[tokio::test]
    async fn a_wrong_password_is_still_an_auth_error() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let (sock, _) = listener.accept().await.unwrap();
            let mut io = BufReader::new(sock);
            io.get_mut().write_all(b"* OK ready\r\n").await.unwrap();
            for _ in 0..2 {
                let mut l = String::new();
                io.read_line(&mut l).await.unwrap();
                let tag = l.split(' ').next().unwrap().to_string();
                io.get_mut().write_all(format!("{tag} NO nope\r\n").as_bytes()).await.unwrap();
            }
        });
        let tcp = TcpStream::connect(addr).await.unwrap();
        let e = sign_in(Client::new(tcp), "anna", "bad").await.err().unwrap();
        assert!(matches!(e, MailError::Auth { ref message } if message.contains("nope")), "{e:?}");
    }

    #[test]
    fn folder_names_and_roles() {
        assert_eq!(decode_mutf7("Entw&APw-rfe"), "Entwürfe");
        assert_eq!(decode_mutf7("Kalender/&ANw-bungen"), "Kalender/Übungen");
        assert_eq!(decode_mutf7("&BB4EQgQ,BEAEMAQyBDsENQQ9BD0ESwQ1-"), "Отправленные");
        assert_eq!(decode_mutf7("A &- B"), "A & B");
        assert_eq!(decode_mutf7("Tom & Co"), "Tom & Co");
        // An Exchange server over IMAP: German names, no attributes.
        for (name, role) in [
            ("Gesendete Elemente", MailboxRole::Sent), ("Entw&APw-rfe", MailboxRole::Drafts),
            ("Gel&APY-schte Elemente", MailboxRole::Trash), ("Junk-E-Mail", MailboxRole::Junk),
            ("Postausgang", MailboxRole::Other), ("INBOX", MailboxRole::Inbox), ("INBOX.Sent", MailboxRole::Sent),
        ] {
            assert_eq!(role_of(name, &[]).as_str(), role.as_str(), "{name}");
        }
        assert_eq!(role_of("[Gmail]/Gesendet", &[NameAttribute::Sent]).as_str(), "sent");
        assert_eq!(role_of("[Gmail]/All Mail", &[NameAttribute::All]).as_str(), "other");
    }
}
