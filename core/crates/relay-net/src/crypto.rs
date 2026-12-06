//! Pairing codes, pairing proofs and device-auth MACs.
//!
//! Adapted from VirtualKmSwitch `vkms-net/src/pairing/{code,handshake}.rs`.
//! Every MAC input is a list of fields, each written as a `u32` little-endian
//! length followed by the bytes, so field boundaries can't be shifted.

use base64::{engine::general_purpose::STANDARD as B64, Engine};
use ring::{
    digest, hmac,
    rand::{SecureRandom, SystemRandom},
};

pub const NONCE_SIZE: usize = 32;
pub const SECRET_SIZE: usize = 32;
pub const CODE_LEN: usize = 16;
const CODE_ALPHABET: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const PAIR_CONTEXT: &str = "relaydeck-pair-v1";
const AUTH_CONTEXT: &str = "relaydeck-auth-v1";
const PAIRING_ID_CONTEXT: &str = "relaydeck-pairing-v1:";

/// Which side computed a pairing proof. The roles are part of the MAC input,
/// so a proof can't be reflected back to the side that made it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    Server,
    Client,
}

impl Role {
    fn label(self) -> &'static str {
        match self {
            Role::Server => "server",
            Role::Client => "client",
        }
    }
}

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut out = [0u8; N];
    SystemRandom::new().fill(&mut out).expect("system RNG failed");
    out
}

pub fn b64(bytes: &[u8]) -> String {
    B64.encode(bytes)
}

pub fn unb64(s: &str) -> Option<Vec<u8>> {
    B64.decode(s).ok()
}

/// SHA-256 of `der`, uppercase hex.
pub fn thumbprint(der: &[u8]) -> String {
    hex_upper(digest::digest(&digest::SHA256, der).as_ref())
}

pub fn hex_upper(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02X}")).collect()
}

/// A new 80-bit code, formatted `XXXX-XXXX-XXXX-XXXX`.
pub fn create_pairing_code() -> String {
    let raw = random_bytes::<CODE_LEN>();
    let chars: Vec<char> = raw.iter().map(|b| CODE_ALPHABET[(b & 0x1F) as usize] as char).collect();
    chars.chunks(4).map(|c| c.iter().collect::<String>()).collect::<Vec<_>>().join("-")
}

/// Strips separators and whitespace and uppercases. Returns `None` unless the
/// result is exactly 16 characters of the code alphabet.
pub fn normalize_pairing_code(input: &str) -> Option<String> {
    let s: String = input
        .chars()
        .filter(|c| !c.is_whitespace() && *c != '-')
        .map(|c| c.to_ascii_uppercase())
        .collect();
    (s.len() == CODE_LEN && s.bytes().all(|b| CODE_ALPHABET.contains(&b))).then_some(s)
}

/// Short public id of a pairing code, advertised over mDNS so a phone that was
/// given the code can find the right PC without revealing the code.
pub fn pairing_id(normalized_code: &str) -> String {
    let d = digest::digest(&digest::SHA256, format!("{PAIRING_ID_CONTEXT}{normalized_code}").as_bytes());
    hex_upper(&d.as_ref()[..8])
}

fn framed(fields: &[&[u8]]) -> Vec<u8> {
    let mut out = Vec::new();
    for f in fields {
        out.extend_from_slice(&(f.len() as u32).to_le_bytes());
        out.extend_from_slice(f);
    }
    out
}

fn pair_message(role: Role, server_thumbprint: &str, client_nonce: &[u8], server_nonce: &[u8]) -> Vec<u8> {
    framed(&[
        PAIR_CONTEXT.as_bytes(),
        role.label().as_bytes(),
        server_thumbprint.to_ascii_uppercase().as_bytes(),
        client_nonce,
        server_nonce,
    ])
}

/// HMAC-SHA256 keyed by the normalized pairing code over the role, the PC's
/// certificate thumbprint *as observed by the verifier*, and both nonces.
pub fn pairing_proof(
    normalized_code: &str,
    role: Role,
    server_thumbprint: &str,
    client_nonce: &[u8],
    server_nonce: &[u8],
) -> Vec<u8> {
    let key = hmac::Key::new(hmac::HMAC_SHA256, normalized_code.as_bytes());
    hmac::sign(&key, &pair_message(role, server_thumbprint, client_nonce, server_nonce)).as_ref().to_vec()
}

/// Constant-time check of a pairing proof.
pub fn verify_pairing_proof(
    normalized_code: &str,
    role: Role,
    server_thumbprint: &str,
    client_nonce: &[u8],
    server_nonce: &[u8],
    proof: &[u8],
) -> bool {
    let key = hmac::Key::new(hmac::HMAC_SHA256, normalized_code.as_bytes());
    hmac::verify(&key, &pair_message(role, server_thumbprint, client_nonce, server_nonce), proof).is_ok()
}

fn auth_message(server_thumbprint: &str, nonce: &[u8], device_id: &str) -> Vec<u8> {
    framed(&[
        AUTH_CONTEXT.as_bytes(),
        server_thumbprint.to_ascii_uppercase().as_bytes(),
        nonce,
        device_id.as_bytes(),
    ])
}

/// HMAC-SHA256 keyed by the device secret over the PC thumbprint, the
/// per-connection nonce from `ServerHello` and the device id.
pub fn auth_mac(secret: &[u8], server_thumbprint: &str, nonce: &[u8], device_id: &str) -> Vec<u8> {
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    hmac::sign(&key, &auth_message(server_thumbprint, nonce, device_id)).as_ref().to_vec()
}

pub fn verify_auth_mac(secret: &[u8], server_thumbprint: &str, nonce: &[u8], device_id: &str, mac: &[u8]) -> bool {
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    hmac::verify(&key, &auth_message(server_thumbprint, nonce, device_id), mac).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    const TP: &str = "AB12";

    #[test]
    fn code_format_and_normalize() {
        let code = create_pairing_code();
        assert_eq!(code.len(), 19);
        assert_eq!(code.matches('-').count(), 3);
        let n = normalize_pairing_code(&code).unwrap();
        assert_eq!(normalize_pairing_code(&n.to_lowercase()), Some(n.clone()));
        assert_eq!(normalize_pairing_code(" abcd-efgh-jkmn-pqrs "), Some("ABCDEFGHJKMNPQRS".into()));
        assert_eq!(normalize_pairing_code("ABCD-EFGH-JKMN-PQR"), None);
        assert_eq!(normalize_pairing_code("ABCD-EFGH-JKMN-PQR0"), None, "0 is not in the alphabet");
    }

    #[test]
    fn pairing_proofs() {
        let (c, s) = (random_bytes::<32>(), random_bytes::<32>());
        let code = "ABCDEFGHJKMNPQRS";
        let p = pairing_proof(code, Role::Server, TP, &c, &s);
        assert!(verify_pairing_proof(code, Role::Server, TP, &c, &s, &p));
        assert!(verify_pairing_proof(code, Role::Server, "ab12", &c, &s, &p), "thumbprint case-insensitive");
        assert!(!verify_pairing_proof("ABCDEFGHJKMNPQRT", Role::Server, TP, &c, &s, &p), "wrong code");
        assert!(!verify_pairing_proof(code, Role::Server, "CD34", &c, &s, &p), "different cert (MITM)");
        assert!(!verify_pairing_proof(code, Role::Client, TP, &c, &s, &p), "reflected role");
        assert!(!verify_pairing_proof(code, Role::Server, TP, &s, &c, &p), "swapped nonces");
    }

    #[test]
    fn auth_macs() {
        let secret = random_bytes::<32>();
        let nonce = random_bytes::<32>();
        let mac = auth_mac(&secret, TP, &nonce, "dev");
        assert!(verify_auth_mac(&secret, TP, &nonce, "dev", &mac));
        assert!(!verify_auth_mac(&random_bytes::<32>(), TP, &nonce, "dev", &mac), "wrong secret");
        assert!(!verify_auth_mac(&secret, TP, &random_bytes::<32>(), "dev", &mac), "replay on new nonce");
        assert!(!verify_auth_mac(&secret, TP, &nonce, "other", &mac), "other device");
    }

    /// Fixed vectors shared with the Dart implementation
    /// (`packages/relay_protocol/test/crypto_test.dart`).
    #[test]
    fn cross_language_vectors() {
        let code = "ABCDEFGHJKMNPQRS";
        let client_nonce = [1u8; 32];
        let server_nonce = [2u8; 32];
        let tp = "00112233445566778899AABBCCDDEEFF00112233445566778899AABBCCDDEEFF";
        let v: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/crypto_vectors.json")).unwrap();
        assert_eq!(pairing_id(code), v["pairingId"]);
        assert_eq!(b64(&pairing_proof(code, Role::Server, tp, &client_nonce, &server_nonce)), v["serverProof"]);
        assert_eq!(b64(&pairing_proof(code, Role::Client, tp, &client_nonce, &server_nonce)), v["clientProof"]);
        assert_eq!(b64(&auth_mac(&[3u8; 32], tp, &server_nonce, "device-1")), v["authMac"]);
    }
}
