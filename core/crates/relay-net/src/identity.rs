//! The PC's TLS identity: a self-signed ECDSA P-256 certificate whose SHA-256
//! thumbprint phones pin at pairing time.

use anyhow::{Context, Result};
use std::path::Path;

use crate::{crypto, protect};

const CERT_FILE: &str = "node.crt";
const KEY_FILE: &str = "node.key";

#[derive(Clone)]
pub struct Identity {
    pub cert_der: Vec<u8>,
    pub key_pkcs8: Vec<u8>,
    /// SHA-256 of `cert_der`, uppercase hex.
    pub thumbprint: String,
}

impl std::fmt::Debug for Identity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Identity").field("thumbprint", &self.thumbprint).finish_non_exhaustive()
    }
}

impl Identity {
    pub fn generate() -> Result<Self> {
        let ck = rcgen::generate_simple_self_signed(vec!["relaydeck.local".to_string()])?;
        let cert_der = ck.cert.der().to_vec();
        Ok(Self {
            thumbprint: crypto::thumbprint(&cert_der),
            cert_der,
            key_pkcs8: ck.key_pair.serialize_der(),
        })
    }

    /// Loads the identity from `dir`, or creates and saves a new one. The key
    /// is stored DPAPI-protected. If it can't be read, a new identity is made,
    /// which means every phone has to pair again.
    pub fn load_or_create(dir: &Path) -> Result<Self> {
        let cert_path = dir.join(CERT_FILE);
        let key_path = dir.join(KEY_FILE);
        if let (Ok(cert_der), Ok(sealed)) = (std::fs::read(&cert_path), std::fs::read(&key_path)) {
            match protect::unprotect(&sealed) {
                Ok(key_pkcs8) => {
                    return Ok(Self { thumbprint: crypto::thumbprint(&cert_der), cert_der, key_pkcs8 });
                }
                Err(e) => tracing::warn!("cannot read the saved TLS key, creating a new identity: {e:#}"),
            }
        }
        let id = Self::generate()?;
        std::fs::create_dir_all(dir)?;
        std::fs::write(&cert_path, &id.cert_der).context("writing certificate")?;
        std::fs::write(&key_path, protect::protect(&id.key_pkcs8)?).context("writing key")?;
        Ok(id)
    }
}
