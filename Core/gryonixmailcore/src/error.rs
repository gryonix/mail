use std::fmt::Display;

/// Every failure the Swift side can see. Kept deliberately small: the UI shows
/// one of these, so a new variant means a new user-facing message.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum MailError {
    /// Host unreachable, TLS refused, connection dropped mid-command.
    #[error("network: {message}")]
    Network { message: String },
    /// Server said the credentials are wrong.
    #[error("auth: {message}")]
    Auth { message: String },
    /// Server answered, but with something we did not ask for.
    #[error("protocol: {message}")]
    Protocol { message: String },
    /// Local database.
    #[error("storage: {message}")]
    Storage { message: String },
    /// Account is known but its password has not been handed to the engine yet.
    #[error("locked: {account_id}")]
    Locked { account_id: String },
    /// Asked for something that is not there.
    #[error("not found: {what}")]
    NotFound { what: String },
}

impl MailError {
    pub fn network(e: impl Display) -> Self {
        Self::Network { message: e.to_string() }
    }
    pub fn protocol(e: impl Display) -> Self {
        Self::Protocol { message: e.to_string() }
    }
    pub fn storage(e: impl Display) -> Self {
        Self::Storage { message: e.to_string() }
    }
}

impl From<rusqlite::Error> for MailError {
    fn from(e: rusqlite::Error) -> Self {
        Self::Storage { message: e.to_string() }
    }
}

/// async-imap reports a failed LOGIN as a NO response, not as a typed error,
/// so authentication is split off by hand where the login happens.
impl From<async_imap::error::Error> for MailError {
    fn from(e: async_imap::error::Error) -> Self {
        match e {
            async_imap::error::Error::Io(io) => Self::network(io),
            other => Self::protocol(other),
        }
    }
}
