//! A sealed box with a hybrid post-quantum key exchange, for the one place
//! secrets leave the device: registering a mailbox with a push relay.
//!
//! The recipient publishes X25519 and ML-KEM-768 public keys. The sender makes
//! an ephemeral X25519 key, encapsulates to the ML-KEM key, and derives one
//! XChaCha20-Poly1305 key from BOTH shared secrets with HKDF-SHA256. Breaking
//! the box therefore takes breaking both X25519 (a quantum computer could) and
//! ML-KEM (which is what the second half is for). This sits UNDER TLS, not
//! instead of it.
//!
//! Layout: `0x01 | eph_x25519 (32) | mlkem_ct (1088) | nonce (24) | ciphertext`.
//!
//! **What it does not do:** the relay has to read the secret to use it, so
//! this protects the secret on the wire and on the relay's disk — not from the
//! relay's operator while it runs.

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use hkdf::Hkdf;
use ml_kem::kem::{Decapsulate, DecapsulationKey, Encapsulate, EncapsulationKey};
use ml_kem::{Encoded, EncodedSizeUser, KemCore, MlKem768, MlKem768Params};
use rand::RngCore;
use sha2::Sha256;
use x25519_dalek::{PublicKey, StaticSecret};

const VERSION: u8 = 1;
const X_LEN: usize = 32;
const CT_LEN: usize = 1088;
const NONCE_LEN: usize = 24;
const INFO: &[u8] = b"gryonixmail-push-v1";

type Ek = EncapsulationKey<MlKem768Params>;
type Dk = DecapsulationKey<MlKem768Params>;

#[derive(Debug, PartialEq, Eq)]
pub enum SealError {
    Malformed,
    Authentication,
}

impl std::fmt::Display for SealError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Malformed => write!(f, "malformed sealed box"),
            Self::Authentication => write!(f, "sealed box did not authenticate"),
        }
    }
}

/// What the relay publishes.
pub struct PublicKeys {
    pub x25519: [u8; X_LEN],
    pub mlkem: Vec<u8>,
}

/// What the relay keeps.
pub struct SecretKeys {
    pub x25519: [u8; X_LEN],
    pub mlkem: Vec<u8>,
}

pub fn generate() -> (PublicKeys, SecretKeys) {
    let mut rng = rand::thread_rng();
    let x = StaticSecret::random_from_rng(&mut rng);
    let (dk, ek) = MlKem768::generate(&mut rng);
    (
        PublicKeys { x25519: PublicKey::from(&x).to_bytes(), mlkem: ek.as_bytes().to_vec() },
        SecretKeys { x25519: x.to_bytes(), mlkem: dk.as_bytes().to_vec() },
    )
}

impl PublicKeys {
    /// `gmp1.<hex>` — one printable string a person can paste.
    pub fn encode(&self) -> String {
        let mut raw = self.x25519.to_vec();
        raw.extend_from_slice(&self.mlkem);
        format!("gmp1.{}", hex::encode(raw))
    }

    pub fn decode(text: &str) -> Result<Self, SealError> {
        let raw = hex::decode(text.strip_prefix("gmp1.").ok_or(SealError::Malformed)?)
            .map_err(|_| SealError::Malformed)?;
        if raw.len() <= X_LEN {
            return Err(SealError::Malformed);
        }
        let mut x25519 = [0u8; X_LEN];
        x25519.copy_from_slice(&raw[..X_LEN]);
        Ok(Self { x25519, mlkem: raw[X_LEN..].to_vec() })
    }
}

fn derive(ss_x: &[u8], ss_k: &[u8], eph: &[u8], recipient_x: &[u8], ct: &[u8]) -> [u8; 32] {
    let mut ikm = ss_x.to_vec();
    ikm.extend_from_slice(ss_k);
    let mut salt = eph.to_vec();
    salt.extend_from_slice(recipient_x);
    salt.extend_from_slice(ct);
    let mut key = [0u8; 32];
    Hkdf::<Sha256>::new(Some(&salt), &ikm).expand(INFO, &mut key).expect("32 bytes is a valid length");
    key
}

/// Seal `plaintext` to the recipient. `aad` is bound in but not carried: both
/// sides must supply the same one (the registration's purpose string).
pub fn seal(to: &PublicKeys, plaintext: &[u8], aad: &[u8]) -> Result<Vec<u8>, SealError> {
    let mut rng = rand::thread_rng();
    let eph = StaticSecret::random_from_rng(&mut rng);
    let eph_pub = PublicKey::from(&eph).to_bytes();
    let ss_x = eph.diffie_hellman(&PublicKey::from(to.x25519));

    let ek_bytes = Encoded::<Ek>::try_from(to.mlkem.as_slice()).map_err(|_| SealError::Malformed)?;
    let ek = Ek::from_bytes(&ek_bytes);
    let (ct, ss_k) = ek.encapsulate(&mut rng).map_err(|_| SealError::Malformed)?;

    let key = derive(ss_x.as_bytes(), ss_k.as_slice(), &eph_pub, &to.x25519, ct.as_slice());
    let mut nonce = [0u8; NONCE_LEN];
    rng.fill_bytes(&mut nonce);
    let body = XChaCha20Poly1305::new(&key.into())
        .encrypt(XNonce::from_slice(&nonce), Payload { msg: plaintext, aad })
        .map_err(|_| SealError::Malformed)?;

    let mut out = vec![VERSION];
    out.extend_from_slice(&eph_pub);
    out.extend_from_slice(ct.as_slice());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&body);
    Ok(out)
}

pub fn open(keys: &SecretKeys, sealed: &[u8], aad: &[u8]) -> Result<Vec<u8>, SealError> {
    if sealed.len() < 1 + X_LEN + CT_LEN + NONCE_LEN + 16 || sealed[0] != VERSION {
        return Err(SealError::Malformed);
    }
    let eph_pub: [u8; X_LEN] = sealed[1..1 + X_LEN].try_into().unwrap();
    let ct = &sealed[1 + X_LEN..1 + X_LEN + CT_LEN];
    let nonce = &sealed[1 + X_LEN + CT_LEN..1 + X_LEN + CT_LEN + NONCE_LEN];
    let body = &sealed[1 + X_LEN + CT_LEN + NONCE_LEN..];

    let x = StaticSecret::from(keys.x25519);
    let recipient_x = PublicKey::from(&x).to_bytes();
    let ss_x = x.diffie_hellman(&PublicKey::from(eph_pub));

    let dk_bytes = Encoded::<Dk>::try_from(keys.mlkem.as_slice()).map_err(|_| SealError::Malformed)?;
    let dk = Dk::from_bytes(&dk_bytes);
    let ct_arr = ml_kem::Ciphertext::<MlKem768>::try_from(ct).map_err(|_| SealError::Malformed)?;
    let ss_k = dk.decapsulate(&ct_arr).map_err(|_| SealError::Malformed)?;

    let key = derive(ss_x.as_bytes(), ss_k.as_slice(), &eph_pub, &recipient_x, ct);
    XChaCha20Poly1305::new(&key.into())
        .decrypt(XNonce::from_slice(nonce), Payload { msg: body, aad })
        .map_err(|_| SealError::Authentication)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_sealed_box_opens_with_the_right_keys_only() {
        let (public, secret) = generate();
        let sealed = seal(&public, b"app password", b"register").unwrap();
        assert_eq!(open(&secret, &sealed, b"register").unwrap(), b"app password");

        let (_, stranger) = generate();
        assert_eq!(open(&stranger, &sealed, b"register"), Err(SealError::Authentication));
    }

    #[test]
    fn any_tampering_or_wrong_purpose_is_refused() {
        let (public, secret) = generate();
        let sealed = seal(&public, b"x", b"register").unwrap();
        assert_eq!(open(&secret, &sealed, b"unregister"), Err(SealError::Authentication));
        for i in [0usize, 40, 1100, sealed.len() - 1] {
            let mut bad = sealed.clone();
            bad[i] ^= 1;
            assert!(open(&secret, &bad, b"register").is_err(), "flip at {i}");
        }
        assert_eq!(open(&secret, &sealed[..50], b"register"), Err(SealError::Malformed));
    }

    #[test]
    fn two_seals_of_one_message_differ() {
        let (public, _) = generate();
        assert_ne!(seal(&public, b"same", b"a").unwrap(), seal(&public, b"same", b"a").unwrap());
    }

    #[test]
    fn public_keys_survive_being_printed() {
        let (public, secret) = generate();
        let again = PublicKeys::decode(&public.encode()).unwrap();
        let sealed = seal(&again, b"hello", b"a").unwrap();
        assert_eq!(open(&secret, &sealed, b"a").unwrap(), b"hello");
        assert!(PublicKeys::decode("nope").is_err());
    }
}
