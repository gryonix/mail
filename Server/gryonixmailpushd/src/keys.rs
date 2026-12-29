//! The relay's long-lived secrets, kept in its data directory.
//!
//! * `keys.json` — the X25519 and ML-KEM secret keys clients seal to.
//! * `master.key` — the key that encrypts stored mailbox secrets on disk.
//!
//! Both are created on first start with mode 0600 and never leave the box.

use std::path::Path;

use gryonixmailcore::sealed::{self, PublicKeys, SecretKeys};
use rand::RngCore;

pub struct Keys {
    pub public: PublicKeys,
    pub secret: SecretKeys,
    pub master: [u8; 32],
}

fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
    f.write_all(bytes)
}

pub fn load_or_create(dir: &Path) -> std::io::Result<Keys> {
    std::fs::create_dir_all(dir)?;
    let keys_path = dir.join("keys.json");
    let master_path = dir.join("master.key");

    let (public, secret) = if keys_path.exists() {
        let doc: serde_json::Value = serde_json::from_slice(&std::fs::read(&keys_path)?)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        let get = |k: &str| hex::decode(doc[k].as_str().unwrap_or("")).unwrap_or_default();
        let x: [u8; 32] = get("x25519").try_into().map_err(|_| bad("keys.json: x25519"))?;
        let secret = SecretKeys { x25519: x, mlkem: get("mlkem") };
        let public = PublicKeys::decode(doc["public"].as_str().unwrap_or("")).map_err(|_| bad("keys.json: public"))?;
        (public, secret)
    } else {
        let (public, secret) = sealed::generate();
        let doc = serde_json::json!({
            "x25519": hex::encode(secret.x25519),
            "mlkem": hex::encode(&secret.mlkem),
            "public": public.encode(),
        });
        write_private(&keys_path, doc.to_string().as_bytes())?;
        (public, secret)
    };

    let master: [u8; 32] = if master_path.exists() {
        std::fs::read(&master_path)?.try_into().map_err(|_| bad("master.key must be 32 bytes"))?
    } else {
        let mut m = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut m);
        write_private(&master_path, &m)?;
        m
    };
    Ok(Keys { public, secret, master })
}

fn bad(what: &str) -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::InvalidData, what.to_string())
}
