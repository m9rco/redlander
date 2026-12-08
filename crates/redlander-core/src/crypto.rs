//! Redlander E2E v1: mutually authenticated Ed25519 + ephemeral X25519 + HKDF-SHA256 + ChaCha20-Poly1305.
//!
//! Designed for byte-for-byte interoperability between Rust and Apple CryptoKit.

use anyhow::{Context, Result, anyhow, bail, ensure};
use base64::{Engine, engine::general_purpose};
use chacha20poly1305::{
    ChaCha20Poly1305, Key, Nonce,
    aead::{Aead, KeyInit, Payload},
};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use hkdf::Hkdf;
use rand_core::OsRng;
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use x25519_dalek::{PublicKey as X25519PublicKey, StaticSecret as X25519Secret};

pub const MAGIC: [u8; 4] = *b"RDL1";
pub const HELLO_LEN: usize = 136;
pub const MAX_PLAINTEXT_FRAME: usize = 4 * 1024 * 1024;
pub const POLY1305_TAG_LEN: usize = 16;
pub const MAX_CIPHERTEXT_FRAME: usize = MAX_PLAINTEXT_FRAME + POLY1305_TAG_LEN;

const CLIENT_HELLO_DOMAIN: &[u8] = b"redlander-e2e-v1-client-hello";
const TRANSCRIPT_DOMAIN: &[u8] = b"redlander-e2e-v1-transcript";
const SESSION_KEYS_INFO: &[u8] = b"redlander-e2e-v1-session-keys";
const AAD_PREFIX: &[u8] = b"rdl1:";
const DIR_CLIENT_TO_HOST: u8 = 0x01;
const DIR_HOST_TO_CLIENT: u8 = 0x02;

/// Persistent Ed25519 identity keypair for a host or phone.
#[derive(Clone)]
pub struct IdentityKey {
    signing: SigningKey,
}

impl IdentityKey {
    pub fn generate() -> Self {
        let signing = SigningKey::generate(&mut OsRng);
        Self { signing }
    }

    pub fn from_seed(seed: [u8; 32]) -> Self {
        Self {
            signing: SigningKey::from_bytes(&seed),
        }
    }

    pub fn seed_bytes(&self) -> [u8; 32] {
        self.signing.to_bytes()
    }

    pub fn public_bytes(&self) -> [u8; 32] {
        self.signing.verifying_key().to_bytes()
    }

    pub fn fingerprint(&self) -> String {
        fingerprint_from_public(&self.public_bytes())
    }

    pub fn public_line(&self) -> String {
        format_public_key(&self.public_bytes())
    }

    pub fn sign(&self, message: &[u8]) -> [u8; 64] {
        self.signing.sign(message).to_bytes()
    }
}

pub fn fingerprint_from_public(public_key: &[u8; 32]) -> String {
    let digest = Sha256::digest(public_key);
    format!("SHA256:{}", general_purpose::STANDARD_NO_PAD.encode(digest))
}

pub fn validate_fingerprint(pin: &str) -> Result<()> {
    let encoded = pin
        .strip_prefix("SHA256:")
        .context("fingerprint must start with SHA256:")?;
    let bytes = general_purpose::STANDARD_NO_PAD
        .decode(encoded)
        .context("invalid base64 fingerprint")?;
    ensure!(bytes.len() == 32, "fingerprint must decode to 32 bytes");
    Ok(())
}

pub fn format_public_key(public_key: &[u8; 32]) -> String {
    format!(
        "redlander-ed25519 {}",
        general_purpose::STANDARD.encode(public_key)
    )
}

pub fn parse_public_key(line: &str) -> Result<[u8; 32]> {
    let fields: Vec<_> = line.split_whitespace().collect();
    ensure!(
        fields.len() == 2 && fields[0] == "redlander-ed25519",
        "expected 'redlander-ed25519 <base64>' public key"
    );
    let raw = general_purpose::STANDARD
        .decode(fields[1])
        .context("invalid base64 in public key")?;
    ensure!(raw.len() == 32, "Ed25519 public key must be 32 bytes");
    let mut out = [0u8; 32];
    out.copy_from_slice(&raw);
    // Validate point decoding eagerly
    VerifyingKey::from_bytes(&out).context("invalid Ed25519 public key point")?;
    Ok(out)
}

fn build_client_hello_sign_input(client_eph_pub: &[u8; 32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(CLIENT_HELLO_DOMAIN.len() + 32);
    out.extend_from_slice(CLIENT_HELLO_DOMAIN);
    out.extend_from_slice(client_eph_pub);
    out
}

fn build_transcript(
    client_eph_pub: &[u8; 32],
    client_id_pub: &[u8; 32],
    host_eph_pub: &[u8; 32],
    host_id_pub: &[u8; 32],
) -> Vec<u8> {
    let mut out = Vec::with_capacity(TRANSCRIPT_DOMAIN.len() + 128);
    out.extend_from_slice(TRANSCRIPT_DOMAIN);
    out.extend_from_slice(client_eph_pub);
    out.extend_from_slice(client_id_pub);
    out.extend_from_slice(host_eph_pub);
    out.extend_from_slice(host_id_pub);
    out
}

fn encode_hello(eph_pub: &[u8; 32], id_pub: &[u8; 32], sig: &[u8; 64]) -> [u8; HELLO_LEN] {
    let mut buf = [0u8; HELLO_LEN];
    buf[0..4].copy_from_slice(&MAGIC);
    buf[4..36].copy_from_slice(eph_pub);
    buf[36..68].copy_from_slice(id_pub);
    buf[68..132].copy_from_slice(sig);
    buf[132..136].copy_from_slice(&0u32.to_be_bytes());
    buf
}

fn decode_hello(buf: &[u8]) -> Result<([u8; 32], [u8; 32], [u8; 64])> {
    ensure!(buf.len() == HELLO_LEN, "invalid hello frame length");
    ensure!(buf[0..4] == MAGIC, "invalid Redlander E2E magic");
    ensure!(buf[132..136] == [0, 0, 0, 0], "unsupported E2E flags");
    let mut eph = [0u8; 32];
    let mut id = [0u8; 32];
    let mut sig = [0u8; 64];
    eph.copy_from_slice(&buf[4..36]);
    id.copy_from_slice(&buf[36..68]);
    sig.copy_from_slice(&buf[68..132]);
    Ok((eph, id, sig))
}

pub fn derive_session_keys(
    shared_secret: &[u8; 32],
    transcript: &[u8],
) -> Result<([u8; 32], [u8; 32])> {
    let all_zero = shared_secret.ct_eq(&[0u8; 32]).unwrap_u8() == 1;
    ensure!(!all_zero, "rejected low-order X25519 shared secret");

    let salt = Sha256::digest(transcript);
    let hk = Hkdf::<Sha256>::new(Some(&salt), shared_secret);
    let mut okm = [0u8; 64];
    hk.expand(SESSION_KEYS_INFO, &mut okm)
        .map_err(|_| anyhow!("HKDF-SHA256 expansion failed"))?;

    let mut c2h = [0u8; 32];
    let mut h2c = [0u8; 32];
    c2h.copy_from_slice(&okm[0..32]);
    h2c.copy_from_slice(&okm[32..64]);
    Ok((c2h, h2c))
}

fn make_nonce(seq: u64) -> [u8; 12] {
    let mut nonce = [0u8; 12];
    nonce[4..12].copy_from_slice(&seq.to_be_bytes());
    nonce
}

fn make_aad(direction: u8, seq: u64) -> [u8; 14] {
    let mut aad = [0u8; 14];
    aad[0..5].copy_from_slice(AAD_PREFIX);
    aad[5] = direction;
    aad[6..14].copy_from_slice(&seq.to_be_bytes());
    aad
}

async fn write_raw_frame(stream: &mut (impl AsyncWrite + Unpin), payload: &[u8]) -> Result<()> {
    let len = u32::try_from(payload.len()).context("frame length overflow")?;
    stream.write_u32(len).await?;
    stream.write_all(payload).await?;
    stream.flush().await?;
    Ok(())
}

async fn read_raw_frame(stream: &mut (impl AsyncRead + Unpin), max_len: usize) -> Result<Vec<u8>> {
    let len = stream.read_u32().await? as usize;
    ensure!(
        len >= 1 && len <= max_len,
        "frame size {len} outside allowed range 1..={max_len}"
    );
    let mut buf = vec![0u8; len];
    stream.read_exact(&mut buf).await?;
    Ok(buf)
}

pub struct EncryptedReader<R> {
    reader: R,
    cipher: ChaCha20Poly1305,
    direction: u8,
    seq: u64,
}

pub struct EncryptedWriter<W> {
    writer: W,
    cipher: ChaCha20Poly1305,
    direction: u8,
    seq: u64,
}

impl<R: AsyncRead + Unpin> EncryptedReader<R> {
    pub async fn read_frame(&mut self) -> Result<Vec<u8>> {
        let ciphertext = read_raw_frame(&mut self.reader, MAX_CIPHERTEXT_FRAME).await?;
        ensure!(
            ciphertext.len() >= POLY1305_TAG_LEN,
            "encrypted frame shorter than AEAD tag"
        );
        let seq = self.seq;
        self.seq = self
            .seq
            .checked_add(1)
            .context("receive sequence counter overflow")?;
        let nonce_bytes = make_nonce(seq);
        let aad = make_aad(self.direction, seq);
        let plaintext = self
            .cipher
            .decrypt(
                Nonce::from_slice(&nonce_bytes),
                Payload {
                    msg: &ciphertext,
                    aad: &aad,
                },
            )
            .map_err(|_| anyhow!("AEAD decryption failed (invalid tag or sequence)"))?;
        Ok(plaintext)
    }

    pub async fn read_json<T: serde::de::DeserializeOwned>(&mut self) -> Result<T> {
        let bytes = self.read_frame().await?;
        Ok(serde_json::from_slice(&bytes)?)
    }
}

impl<W: AsyncWrite + Unpin> EncryptedWriter<W> {
    pub async fn write_frame(&mut self, plaintext: &[u8]) -> Result<()> {
        ensure!(
            plaintext.len() <= MAX_PLAINTEXT_FRAME,
            "plaintext frame exceeds maximum allowed size"
        );
        let seq = self.seq;
        self.seq = self
            .seq
            .checked_add(1)
            .context("send sequence counter overflow")?;
        let nonce_bytes = make_nonce(seq);
        let aad = make_aad(self.direction, seq);
        let ciphertext = self
            .cipher
            .encrypt(
                Nonce::from_slice(&nonce_bytes),
                Payload {
                    msg: plaintext,
                    aad: &aad,
                },
            )
            .map_err(|_| anyhow!("AEAD encryption failed"))?;
        write_raw_frame(&mut self.writer, &ciphertext).await
    }

    pub async fn write_json<T: serde::Serialize>(&mut self, value: &T) -> Result<()> {
        let bytes = serde_json::to_vec(value)?;
        self.write_frame(&bytes).await
    }
}

pub struct EncryptedSession<S> {
    pub reader: EncryptedReader<tokio::io::ReadHalf<S>>,
    pub writer: EncryptedWriter<tokio::io::WriteHalf<S>>,
    pub peer_public_key: [u8; 32],
    pub peer_fingerprint: String,
}

/// Perform the host side of the Redlander E2E v1 handshake.
/// `is_authorized` checks whether the presenting phone's Ed25519 public key is allowed.
pub async fn handshake_host<S, F>(
    mut stream: S,
    host_identity: &IdentityKey,
    is_authorized: F,
) -> Result<EncryptedSession<S>>
where
    S: AsyncRead + AsyncWrite + Unpin,
    F: FnOnce(&[u8; 32]) -> bool,
{
    let raw_hello = read_raw_frame(&mut stream, HELLO_LEN)
        .await
        .context("failed to read ClientHello")?;
    let (client_eph_bytes, client_id_bytes, client_sig_bytes) = decode_hello(&raw_hello)?;

    if !is_authorized(&client_id_bytes) {
        bail!("unauthorized phone identity key");
    }

    let client_vk =
        VerifyingKey::from_bytes(&client_id_bytes).context("invalid client Ed25519 public key")?;
    let client_sig = Signature::from_bytes(&client_sig_bytes);
    let sign_input = build_client_hello_sign_input(&client_eph_bytes);
    client_vk
        .verify_strict(&sign_input, &client_sig)
        .context("ClientHello signature verification failed")?;

    let host_eph_secret = X25519Secret::random_from_rng(OsRng);
    let host_eph_pub = X25519PublicKey::from(&host_eph_secret).to_bytes();
    let host_id_pub = host_identity.public_bytes();

    let transcript = build_transcript(
        &client_eph_bytes,
        &client_id_bytes,
        &host_eph_pub,
        &host_id_pub,
    );
    let host_sig = host_identity.sign(&transcript);
    let server_hello = encode_hello(&host_eph_pub, &host_id_pub, &host_sig);
    write_raw_frame(&mut stream, &server_hello)
        .await
        .context("failed to write ServerHello")?;

    let shared = host_eph_secret.diffie_hellman(&X25519PublicKey::from(client_eph_bytes));
    let (c2h_key, h2c_key) = derive_session_keys(shared.as_bytes(), &transcript)?;

    let (r, w) = tokio::io::split(stream);
    let peer_fingerprint = fingerprint_from_public(&client_id_bytes);
    Ok(EncryptedSession {
        reader: EncryptedReader {
            reader: r,
            cipher: ChaCha20Poly1305::new(Key::from_slice(&c2h_key)),
            direction: DIR_CLIENT_TO_HOST,
            seq: 0,
        },
        writer: EncryptedWriter {
            writer: w,
            cipher: ChaCha20Poly1305::new(Key::from_slice(&h2c_key)),
            direction: DIR_HOST_TO_CLIENT,
            seq: 0,
        },
        peer_public_key: client_id_bytes,
        peer_fingerprint,
    })
}

/// Perform the client (phone / CLI) side of the Redlander E2E v1 handshake.
pub async fn handshake_client<S>(
    mut stream: S,
    client_identity: &IdentityKey,
    expected_host_pin: &str,
) -> Result<EncryptedSession<S>>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    validate_fingerprint(expected_host_pin)?;

    let client_eph_secret = X25519Secret::random_from_rng(OsRng);
    let client_eph_pub = X25519PublicKey::from(&client_eph_secret).to_bytes();
    let client_id_pub = client_identity.public_bytes();
    let sign_input = build_client_hello_sign_input(&client_eph_pub);
    let client_sig = client_identity.sign(&sign_input);
    let client_hello = encode_hello(&client_eph_pub, &client_id_pub, &client_sig);
    write_raw_frame(&mut stream, &client_hello)
        .await
        .context("failed to write ClientHello")?;

    let raw_server = read_raw_frame(&mut stream, HELLO_LEN)
        .await
        .context("failed to read ServerHello")?;
    let (host_eph_bytes, host_id_bytes, host_sig_bytes) = decode_hello(&raw_server)?;

    let actual_pin = fingerprint_from_public(&host_id_bytes);
    let pin_matches = actual_pin
        .as_bytes()
        .ct_eq(expected_host_pin.as_bytes())
        .unwrap_u8()
        == 1;
    ensure!(
        pin_matches,
        "host fingerprint mismatch (expected {expected_host_pin}, got {actual_pin})"
    );

    let host_vk =
        VerifyingKey::from_bytes(&host_id_bytes).context("invalid host Ed25519 public key")?;
    let host_sig = Signature::from_bytes(&host_sig_bytes);
    let transcript = build_transcript(
        &client_eph_pub,
        &client_id_pub,
        &host_eph_bytes,
        &host_id_bytes,
    );
    host_vk
        .verify_strict(&transcript, &host_sig)
        .context("ServerHello signature verification failed")?;

    let shared = client_eph_secret.diffie_hellman(&X25519PublicKey::from(host_eph_bytes));
    let (c2h_key, h2c_key) = derive_session_keys(shared.as_bytes(), &transcript)?;

    let (r, w) = tokio::io::split(stream);
    Ok(EncryptedSession {
        reader: EncryptedReader {
            reader: r,
            cipher: ChaCha20Poly1305::new(Key::from_slice(&h2c_key)),
            direction: DIR_HOST_TO_CLIENT,
            seq: 0,
        },
        writer: EncryptedWriter {
            writer: w,
            cipher: ChaCha20Poly1305::new(Key::from_slice(&c2h_key)),
            direction: DIR_CLIENT_TO_HOST,
            seq: 0,
        },
        peer_public_key: host_id_bytes,
        peer_fingerprint: actual_pin,
    })
}

/// Deterministic test vector computation so Swift CryptoKit tests can verify byte-for-byte parity.
#[cfg(test)]
pub fn deterministic_vector(
    client_id_seed: [u8; 32],
    host_id_seed: [u8; 32],
    client_eph_seed: [u8; 32],
    host_eph_seed: [u8; 32],
    plaintext: &[u8],
) -> (String, [u8; 32], [u8; 32], Vec<u8>) {
    let client_id = IdentityKey::from_seed(client_id_seed);
    let host_id = IdentityKey::from_seed(host_id_seed);
    let client_eph = X25519Secret::from(client_eph_seed);
    let host_eph = X25519Secret::from(host_eph_seed);
    let client_eph_pub = X25519PublicKey::from(&client_eph).to_bytes();
    let host_eph_pub = X25519PublicKey::from(&host_eph).to_bytes();

    let transcript = build_transcript(
        &client_eph_pub,
        &client_id.public_bytes(),
        &host_eph_pub,
        &host_id.public_bytes(),
    );
    let shared = client_eph.diffie_hellman(&X25519PublicKey::from(host_eph_pub));
    let (c2h, h2c) = derive_session_keys(shared.as_bytes(), &transcript).unwrap();

    let cipher = ChaCha20Poly1305::new(Key::from_slice(&c2h));
    let nonce = make_nonce(0);
    let aad = make_aad(DIR_CLIENT_TO_HOST, 0);
    let ct = cipher
        .encrypt(
            Nonce::from_slice(&nonce),
            Payload {
                msg: plaintext,
                aad: &aad,
            },
        )
        .unwrap();
    (host_id.fingerprint(), c2h, h2c, ct)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn e2e_handshake_and_bidirectional_frames() -> Result<()> {
        let host_key = IdentityKey::generate();
        let phone_key = IdentityKey::generate();
        let phone_pub = phone_key.public_bytes();
        let host_pin = host_key.fingerprint();

        let (a, b) = tokio::io::duplex(65536);

        let host_task = tokio::spawn(async move {
            let mut session = handshake_host(a, &host_key, |k| *k == phone_pub).await?;
            let msg = session.reader.read_frame().await?;
            assert_eq!(msg, b"hello from iphone");
            session.writer.write_frame(b"hello from mac").await?;
            Ok::<_, anyhow::Error>(())
        });

        let mut client = handshake_client(b, &phone_key, &host_pin).await?;
        client.writer.write_frame(b"hello from iphone").await?;
        let reply = client.reader.read_frame().await?;
        assert_eq!(reply, b"hello from mac");

        host_task.await??;
        Ok(())
    }

    #[tokio::test]
    async fn rejects_wrong_host_pin() -> Result<()> {
        let host_key = IdentityKey::generate();
        let wrong_key = IdentityKey::generate();
        let phone_key = IdentityKey::generate();
        let phone_pub = phone_key.public_bytes();
        let wrong_pin = wrong_key.fingerprint();

        let (a, b) = tokio::io::duplex(65536);
        let _host_task =
            tokio::spawn(async move { handshake_host(a, &host_key, |k| *k == phone_pub).await });

        let err = handshake_client(b, &phone_key, &wrong_pin)
            .await
            .err()
            .expect("expected fingerprint mismatch error");
        assert!(err.to_string().contains("fingerprint mismatch"));
        Ok(())
    }

    #[tokio::test]
    async fn rejects_unauthorized_phone() -> Result<()> {
        let host_key = IdentityKey::generate();
        let phone_key = IdentityKey::generate();
        let host_pin = host_key.fingerprint();

        let (a, b) = tokio::io::duplex(65536);
        let host_task = tokio::spawn(async move { handshake_host(a, &host_key, |_| false).await });
        let _ = handshake_client(b, &phone_key, &host_pin).await;
        let err = host_task
            .await?
            .err()
            .expect("expected unauthorized phone error");
        assert!(err.to_string().contains("unauthorized phone"));
        Ok(())
    }

    #[test]
    fn public_key_roundtrip() -> Result<()> {
        let key = IdentityKey::generate();
        let line = key.public_line();
        let parsed = parse_public_key(&line)?;
        assert_eq!(parsed, key.public_bytes());
        Ok(())
    }

    #[test]
    fn deterministic_cross_language_vector_is_stable() {
        let (pin, c2h, h2c, ct) = deterministic_vector(
            [1u8; 32],
            [2u8; 32],
            [3u8; 32],
            [4u8; 32],
            b"redlander-vector-v1",
        );
        assert!(pin.starts_with("SHA256:"));
        assert_eq!(ct.len(), b"redlander-vector-v1".len() + 16);
        assert_ne!(c2h, h2c);
        // Print vector values when run with --nocapture so Swift tests stay locked to exact bytes.
        println!("VECTOR_PIN={pin}");
        println!("VECTOR_C2H={}", general_purpose::STANDARD.encode(c2h));
        println!("VECTOR_H2C={}", general_purpose::STANDARD.encode(h2c));
        println!("VECTOR_CT={}", general_purpose::STANDARD.encode(ct));
    }
}
