//! Signing in with a token instead of a password (OAuth 2.0, "XOAUTH2").
//!
//! The Swift side does the browser sign-in and keeps the refresh token in the
//! Keychain; the core only ever sees a short-lived **access token**. It is
//! handed over where a password would be, marked with a prefix no password
//! has, so everything that already passes a secret around — the session pool,
//! the watchers, verification — keeps working unchanged, and only the place
//! that actually logs in has to tell the two apart.

/// Starts every access token handed to the engine. Control characters are not
/// in passwords people type.
pub const OAUTH_PREFIX: &str = "\u{1}xoauth2\u{1}";

/// `Some(token)` when the secret is an access token.
pub fn oauth_token(secret: &str) -> Option<&str> {
    secret.strip_prefix(OAUTH_PREFIX)
}

/// The SASL XOAUTH2 initial response: `user=…^Aauth=Bearer …^A^A`.
pub fn xoauth2_response(user: &str, token: &str) -> String {
    format!("user={user}\u{1}auth=Bearer {token}\u{1}\u{1}")
}

/// An access token, in the form `unlock` and `add_account` take.
#[uniffi::export]
pub fn oauth_secret(access_token: String) -> String {
    format!("{OAUTH_PREFIX}{access_token}")
}

pub struct XOauth2 {
    pub user: String,
    pub token: String,
}

impl async_imap::Authenticator for XOauth2 {
    type Response = String;

    fn process(&mut self, _challenge: &[u8]) -> Self::Response {
        // After a refused token the server sends a JSON error as a challenge and
        // expects an empty reply, which then ends in a tagged NO; answering with
        // the same string again would loop. The first call is the initial
        // response, the rest are answered with nothing.
        if self.user.is_empty() {
            return String::new();
        }
        let response = xoauth2_response(&self.user, &self.token);
        self.user.clear();
        response
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_token_is_told_from_a_password() {
        assert_eq!(oauth_token("hunter2"), None);
        assert_eq!(oauth_token(&oauth_secret("ya29.abc".into())), Some("ya29.abc"));
    }

    #[test]
    fn the_sasl_string_has_the_shape_servers_expect() {
        assert_eq!(xoauth2_response("a@b.c", "tok"), "user=a@b.c\u{1}auth=Bearer tok\u{1}\u{1}");
    }

    #[test]
    fn the_authenticator_answers_once_then_stays_quiet() {
        use async_imap::Authenticator;
        let mut a = XOauth2 { user: "a@b.c".into(), token: "tok".into() };
        assert!(a.process(b"").starts_with("user=a@b.c"));
        assert_eq!(a.process(br#"{"status":"401"}"#), "");
    }
}
