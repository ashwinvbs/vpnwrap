//! The WireGuard keypair: X25519, the same two operations `wg genkey` and
//! `wg pubkey` perform.
//!
//! `wg genkey` reads 32 bytes from the OS CSPRNG, clamps the scalar
//! (`secret[0] &= 248; secret[31] = (secret[31] & 127) | 64`) and base64
//! encodes it. `wg pubkey` multiplies the base point by that scalar with X25519
//! and base64 encodes the result. `StaticSecret`/`PublicKey` are the same
//! operations; the clamp is done here so the stored key matches `wg`'s bytes.

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use x25519_dalek::{PublicKey, StaticSecret};

/// A base64-encoded WireGuard keypair.
pub struct Keypair {
    pub private: String,
    pub public: String,
}

/// Generate a keypair from the OS CSPRNG. There is no weak fallback: a failure
/// to read the kernel's random source is a failure to produce an identity.
pub fn generate() -> Result<Keypair, String> {
    let mut secret = random_bytes::<32>()?;
    // `wg genkey` stores the clamped scalar; X25519 clamps again when it is
    // used, so the public key is the same either way.
    secret[0] &= 248;
    secret[31] = (secret[31] & 127) | 64;
    let secret = StaticSecret::from(secret);
    let public = PublicKey::from(&secret);
    Ok(Keypair {
        private: STANDARD.encode(secret.to_bytes()),
        public: STANDARD.encode(public.as_bytes()),
    })
}

/// Derive the public key from a base64 private key, as `wg pubkey` does.
pub fn public_from_private(private: &str) -> Result<String, String> {
    let bytes = STANDARD
        .decode(private.trim())
        .map_err(|err| format!("the private key is not base64: {err}"))?;
    let bytes: [u8; 32] = bytes
        .try_into()
        .map_err(|_| "the private key is not 32 bytes".to_string())?;
    let secret = StaticSecret::from(bytes);
    Ok(STANDARD.encode(PublicKey::from(&secret).as_bytes()))
}

/// `getrandom(2)`: the kernel CSPRNG, the same source `wg genkey` uses.
/// Retries on `EINTR` and on a partial read; a failure is returned, never
/// replaced with a weaker source.
fn random_bytes<const N: usize>() -> Result<[u8; N], String> {
    let mut bytes = [0u8; N];
    let mut filled = 0;

    while filled < N {
        let read = unsafe { libc::getrandom(bytes[filled..].as_mut_ptr().cast(), N - filled, 0) };
        if read < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(format!("getrandom failed: {err}"));
        }
        if read == 0 {
            return Err("getrandom returned no bytes".to_string());
        }
        filled += read as usize;
    }

    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Generated with `wg genkey` and `wg pubkey`: a test vector, not a secret.
    const PRIVATE: &str = "UBLeG+u33QCs6MTkm/sL15YAG4zeud4+lGeqaZ6Pr00=";
    const PUBLIC: &str = "fdsCxptXBZR37R1CM6qWxyzb01RKcKXtr4lQPwc171w=";

    #[test]
    fn derives_the_same_public_key_as_wg() {
        assert_eq!(public_from_private(PRIVATE).unwrap(), PUBLIC);
    }

    #[test]
    fn generates_a_matching_pair() {
        let keypair = generate().unwrap();
        assert_eq!(keypair.private.len(), 44, "{}", keypair.private);
        assert_eq!(keypair.public.len(), 44, "{}", keypair.public);
        assert_eq!(
            public_from_private(&keypair.private).unwrap(),
            keypair.public
        );
    }
}
