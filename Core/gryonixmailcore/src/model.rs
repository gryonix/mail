/// Everything the app stores about one account except the password: secrets
/// live in the Keychain on the Swift side and reach the engine only through
/// `unlock`, so a stolen database is not a stolen mailbox.
/// Another address the mailbox may send as (an alias, a shared address), with
/// the name that goes beside it. No mailbox of its own: the one it belongs to
/// sends the mail.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SenderAlias {
    pub email: String,
    /// Empty: the mailbox's own display name.
    pub name: String,
    /// Off: kept in the list, but not offered in a message and refused as a sender.
    #[uniffi(default = true)]
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AccountConfig {
    pub id: String,
    pub email: String,
    pub display_name: String,
    pub imap_host: String,
    pub imap_port: u16,
    pub smtp_host: String,
    pub smtp_port: u16,
    pub login: String,
    /// Which wire protocol this account speaks. IMAP accounts use the four
    /// `*_host`/`*_port` fields; JMAP accounts use `jmap_url` and leave them
    /// empty; EWS accounts keep the server address in `jmap_url` too (empty:
    /// found by Autodiscover); Graph needs neither.
    pub protocol: MailProtocol,
    /// JMAP only: the server's origin (`https://mail.example.com`) or its full
    /// session URL. An origin is resolved through `/.well-known/jmap`.
    pub jmap_url: String,
    /// How the IMAP connection is encrypted. `Auto` is implicit TLS, as it
    /// always was.
    pub imap_security: ConnectionSecurity,
    /// The same for SMTP. `Auto` is implicit TLS on port 465 and STARTTLS on
    /// any other port, as it always was.
    pub smtp_security: ConnectionSecurity,
    /// The login SMTP signs in with, when it is not the IMAP one. Empty: the same.
    #[uniffi(default = "")]
    pub smtp_login: String,
    /// SHA-256 (hex) of a server certificate the person chose to trust, for a
    /// server whose certificate no public authority vouches for (a self-signed
    /// one). Empty: only publicly trusted certificates are accepted.
    #[uniffi(default = "")]
    pub trusted_cert: String,
    /// The account's calendar is used too (CalDAV with the same login).
    #[uniffi(default = false)]
    pub use_calendar: bool,
    /// Where the calendar is, when it is not where the mail is (or the
    /// automatic search does not reach it). Empty: look automatically.
    #[uniffi(default = "")]
    pub calendar_server: String,
    /// The login for the calendar, when it differs from the mail login.
    /// Empty: the mail login. Its password is kept apart (`calendar_unlock`);
    /// without one the mail password is tried.
    #[uniffi(default = "")]
    pub calendar_login: String,
    /// Addresses this mailbox may send as, besides its own.
    #[uniffi(default = [])]
    pub aliases: Vec<SenderAlias>,
    /// The account's reminders are used too (CalDAV, the same login as the calendar).
    #[uniffi(default = false)]
    pub use_reminders: bool,
    /// The account's mail is used. Off: only its calendar and reminders are.
    #[uniffi(default = true)]
    pub use_mail: bool,
}

impl Default for AccountConfig {
    fn default() -> Self {
        Self {
            id: String::new(),
            email: String::new(),
            display_name: String::new(),
            imap_host: String::new(),
            imap_port: 0,
            smtp_host: String::new(),
            smtp_port: 0,
            login: String::new(),
            protocol: MailProtocol::Imap,
            jmap_url: String::new(),
            imap_security: ConnectionSecurity::Auto,
            smtp_security: ConnectionSecurity::Auto,
            smtp_login: String::new(),
            trusted_cert: String::new(),
            use_calendar: false,
            calendar_server: String::new(),
            calendar_login: String::new(),
            aliases: Vec::new(),
            use_reminders: false,
            use_mail: true,
        }
    }
}

/// How a connection to a mail server is protected.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionSecurity {
    /// What the port usually means: implicit TLS for IMAP and for SMTP on 465,
    /// STARTTLS for SMTP on any other port.
    Auto,
    /// TLS from the first byte.
    Tls,
    /// A plain connection upgraded to TLS before any password is sent; if the
    /// server does not offer the upgrade, the connection is refused.
    StartTls,
    /// No encryption at all: the password and the mail cross the network in the
    /// clear. Only for a server on the person's own network.
    Plain,
}

impl ConnectionSecurity {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Tls => "tls",
            Self::StartTls => "starttls",
            Self::Plain => "none",
        }
    }

    pub fn parse(s: &str) -> Self {
        match s {
            "tls" => Self::Tls,
            "starttls" => Self::StartTls,
            "none" => Self::Plain,
            _ => Self::Auto,
        }
    }

    /// What `Auto` comes to for IMAP.
    pub fn for_imap(self) -> Self {
        if self == Self::Auto { Self::Tls } else { self }
    }

    /// What `Auto` comes to for SMTP on `port`.
    pub fn for_smtp(self, port: u16) -> Self {
        match self {
            Self::Auto if port == 465 => Self::Tls,
            Self::Auto => Self::StartTls,
            other => other,
        }
    }
}

/// How an account talks to its server.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MailProtocol {
    Imap,
    Jmap,
    /// Microsoft 365 / Outlook.com through Microsoft Graph.
    Graph,
    /// A company's own Exchange server through Exchange Web Services.
    Ews,
}

impl MailProtocol {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Imap => "imap",
            Self::Jmap => "jmap",
            Self::Graph => "graph",
            Self::Ews => "ews",
        }
    }

    pub fn parse(s: &str) -> Self {
        match s {
            "jmap" => Self::Jmap,
            "graph" => Self::Graph,
            "ews" => Self::Ews,
            _ => Self::Imap,
        }
    }
}

/// A folder as the server named it, plus what we made of that name.
/// A letter that came before another one in the same conversation.
#[derive(Debug, Clone, uniffi::Record)]
pub struct EarlierLetter {
    pub subject: String,
    /// The sender's name, or the address when there is none.
    pub from: String,
    /// The person's own letter.
    pub mine: bool,
    pub text: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct MailboxInfo {
    /// Raw IMAP name — the only thing safe to send back to the server.
    pub name: String,
    /// Last path segment, for the sidebar.
    pub display_name: String,
    pub role: MailboxRole,
    pub total: u32,
    pub unread: u32,
}

/// Which of the well-known folders this is. Derived from RFC 6154 attributes
/// when the server sends them and from the name when it does not.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MailboxRole {
    Inbox,
    Sent,
    Drafts,
    Trash,
    Junk,
    Archive,
    Other,
}

impl MailboxRole {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Inbox => "inbox",
            Self::Sent => "sent",
            Self::Drafts => "drafts",
            Self::Trash => "trash",
            Self::Junk => "junk",
            Self::Archive => "archive",
            Self::Other => "other",
        }
    }

    pub fn parse(s: &str) -> Self {
        match s {
            "inbox" => Self::Inbox,
            "sent" => Self::Sent,
            "drafts" => Self::Drafts,
            "trash" => Self::Trash,
            "junk" => Self::Junk,
            "archive" => Self::Archive,
            _ => Self::Other,
        }
    }

    /// Order the sidebar the way every mail client orders it.
    pub fn sort_rank(self) -> u8 {
        match self {
            Self::Inbox => 0,
            Self::Drafts => 1,
            Self::Sent => 2,
            Self::Junk => 3,
            Self::Trash => 4,
            Self::Archive => 5,
            Self::Other => 6,
        }
    }
}

/// One row in the message list. No body: the list must open on a cold cache
/// without touching the network, so this is all we sync up front.
#[derive(Debug, Clone, uniffi::Record)]
pub struct MessageHeader {
    pub account_id: String,
    pub mailbox: String,
    pub uid: u32,
    pub subject: String,
    pub from_name: String,
    pub from_addr: String,
    pub to_addrs: String,
    pub cc_addrs: String,
    /// `Reply-To:` when the sender asked for answers elsewhere, else empty.
    pub reply_to: String,
    /// RFC 5322 `Message-ID`, angle brackets included. Empty when the sender
    /// sent none — rare, and the reason threading falls back to the subject.
    pub message_id: String,
    pub in_reply_to: String,
    /// Space-separated `References`, oldest first.
    pub references: String,
    /// Seconds since the epoch, from the server's INTERNALDATE.
    pub date_unix: i64,
    pub seen: bool,
    pub flagged: bool,
    pub has_attachments: bool,
    /// Filled in only once the body has been fetched.
    pub preview: String,
    pub size: u32,
}

/// A message body as the renderer wants it: HTML if the message had any, plain
/// text otherwise.
#[derive(Debug, Clone, uniffi::Record)]
pub struct MessageBody {
    pub uid: u32,
    pub html: Option<String>,
    pub text: Option<String>,
    pub attachments: Vec<AttachmentInfo>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct AttachmentInfo {
    /// Position in the message's attachment list — how the caller asks for the
    /// bytes later. Filenames are attacker-controlled and repeat; this does not.
    pub index: u32,
    pub filename: String,
    pub mime_type: String,
    pub size: u32,
    /// The part's `Content-ID`, without the angle brackets: what a `cid:` link
    /// in the letter's HTML points at. Empty when it has none.
    #[uniffi(default = "")]
    pub content_id: String,
    /// The letter's own page shows this attachment where the sender put it (a
    /// picture in the text, a file chip between two paragraphs), so the list
    /// above the letter leaves it out.
    #[uniffi(default = false)]
    pub shown_inline: bool,
}

/// One conversation: the messages whose `References` chains touch, plus the
/// summary the list row shows without having to walk them.
#[derive(Debug, Clone, uniffi::Record)]
pub struct MessageThread {
    /// Stable across syncs, so a row keeps its identity while the list
    /// refreshes underneath it.
    pub id: String,
    /// The subject the conversation started with.
    pub subject: String,
    /// Who wrote, oldest first.
    pub participants: Vec<String>,
    pub count: u32,
    pub unread: u32,
    pub flagged: bool,
    pub has_attachments: bool,
    /// The newest message's date — what the thread is sorted by.
    pub date_unix: i64,
    /// The newest message's preview line.
    pub preview: String,
    /// Newest first.
    pub messages: Vec<MessageHeader>,
}

/// How the list is ordered. Offered by the sort button; the default is the
/// one every mail client opens with.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MessageSort {
    DateNewest,
    DateOldest,
    Sender,
    Subject,
    UnreadFirst,
    FlaggedFirst,
    AttachmentsFirst,
}

impl MessageSort {
    /// The SQL `ORDER BY` body. Written out per case rather than assembled
    /// from user text: nothing here is ever built from input.
    pub fn order_by(self) -> &'static str {
        match self {
            Self::DateNewest => "date_unix DESC, uid DESC",
            Self::DateOldest => "date_unix ASC, uid ASC",
            Self::Sender => "lower(coalesce(nullif(from_name, ''), from_addr)) ASC, date_unix DESC",
            Self::Subject => "lower(subject) ASC, date_unix DESC",
            Self::UnreadFirst => "seen ASC, date_unix DESC",
            Self::FlaggedFirst => "flagged DESC, date_unix DESC",
            Self::AttachmentsFirst => "has_attachments DESC, date_unix DESC",
        }
    }
}

/// What the composer hands back when the user hits Send — and what
/// `reply_draft` hands it when the composer opens on an existing message.
#[derive(Debug, Clone, uniffi::Record)]
pub struct OutgoingMessage {
    pub to: Vec<String>,
    pub cc: Vec<String>,
    pub bcc: Vec<String>,
    pub subject: String,
    pub body_text: String,
    pub attachments: Vec<OutgoingAttachment>,
    /// Message-ID being answered, empty for a fresh message. Set together with
    /// `references` — a reply that carries only one of them threads wrong in
    /// half the clients that will receive it.
    pub in_reply_to: String,
    pub references: String,
    /// The plain-text quote `reply_draft` put at the end of `body_text`.
    /// Empty for a fresh message.
    pub quote_plain: String,
    /// The same quote as HTML, from the original's HTML body. When the person
    /// sent the quote on unedited, the message goes out as text AND HTML, with
    /// the original's formatting intact; if they edited the quote, it goes as
    /// text only — what they typed is what is sent.
    pub quoted_html: String,
    /// Small cards for the links in the text (page title and site), already
    /// escaped HTML, put under the text. When there are any, the message goes
    /// out as HTML too. Empty means no previews.
    pub link_cards_html: String,
    /// The address to send as: the mailbox's own (empty) or one of its aliases.
    #[uniffi(default = "")]
    pub from: String,
    /// `from` was typed for this one letter and is not in the mailbox's list; `from_name` is the name beside it.
    #[uniffi(default = false)]
    pub from_once: bool,
    #[uniffi(default = "")]
    pub from_name: String,
    /// Its `Message-ID`, where somebody has to know it before it goes (`new_message_id`); empty: one is made.
    #[uniffi(default = "")]
    pub message_id: String,
    /// S/MIME: it is to go out signed, encrypted, or both. What the app made of the letter for that is in
    /// `sealed`; without it such a letter is not sent at all, so that it never goes out open by mistake.
    #[uniffi(default = false)]
    pub sign: bool,
    #[uniffi(default = false)]
    pub encrypt: bool,
    #[uniffi(default = None)]
    pub sealed: Option<Vec<u8>>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct OutgoingAttachment {
    pub filename: String,
    pub mime_type: String,
    pub data: Vec<u8>,
}

/// Which of the three answers the composer is opening for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ReplyMode {
    /// Back to the sender alone.
    Reply,
    /// Sender plus everyone else who was on it, minus ourselves.
    ReplyAll,
    /// Nobody prefilled; the original rides along quoted.
    Forward,
}

/// The name a person gave one of their mailboxes ("Work", "Family").
#[derive(Debug, Clone, uniffi::Record)]
pub struct AccountLabel {
    pub account_id: String,
    pub label: String,
}

/// What `transfer_message` did.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TransferOutcome {
    /// A copy now sits in the other mailbox.
    Copied,
    /// The other folder already had this message (same `Message-ID`), so
    /// nothing was added — running a migration twice must not double the mail.
    AlreadyThere,
}
