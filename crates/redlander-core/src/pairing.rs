//! Control frames and pairing helpers modeled after tmux-link's outbound pairing flow.

use crate::crypto::{parse_public_key, validate_fingerprint};
use anyhow::{Context, Result, ensure};
use percent_encoding::{NON_ALPHANUMERIC, utf8_percent_encode};
use rand_core::{OsRng, RngCore};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const MAX_CONTROL: usize = 8192;
pub const PAIR_TTL_SECS: u64 = 600;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostInfo {
    pub name: String,
    pub user: String,
    pub pin: String,
}

impl HostInfo {
    pub fn validate(&self) -> Result<()> {
        ensure!(
            !self.name.trim().is_empty()
                && self.name.len() <= 128
                && !self.name.chars().any(char::is_control),
            "invalid host name"
        );
        ensure!(
            !self.user.is_empty()
                && self.user.len() <= 128
                && !self
                    .user
                    .chars()
                    .any(|c| c.is_whitespace() || c.is_control()),
            "invalid host user"
        );
        validate_fingerprint(&self.pin)?;
        Ok(())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    Register {
        token: String,
        code: String,
        host: HostInfo,
    },
    Status {
        token: String,
    },
    Approve {
        code: String,
        pin: String,
        phone_key: String,
    },
    Tunnel {
        token: String,
    },
    Ready {
        id: String,
    },
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Reply {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub approved: bool,
    #[serde(default)]
    pub ready: bool,
    #[serde(default)]
    pub phone_key: Option<String>,
    #[serde(default)]
    pub error: Option<String>,
}

pub fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn random_secret_hex() -> String {
    let mut bytes = [0u8; 32];
    OsRng.fill_bytes(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn valid_secret(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

pub fn hash_secret(text: &str) -> String {
    Sha256::digest(text.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn normalize_phone_key(text: &str) -> Result<String> {
    let bytes = parse_public_key(text)?;
    Ok(crate::crypto::format_public_key(&bytes))
}

pub fn pair_link(center_host: &str, port: u16, code: &str, host: &HostInfo) -> String {
    let enc = |s: &str| utf8_percent_encode(s, NON_ALPHANUMERIC).to_string();
    format!(
        "redlander://pair?host={}&port={}&code={}&name={}&user={}&pin={}",
        enc(center_host),
        port,
        enc(code),
        enc(&host.name),
        enc(&host.user),
        enc(&host.pin),
    )
}

pub fn lan_link(ws_base_url: &str, code: &str, host: &HostInfo) -> String {
    let enc = |s: &str| utf8_percent_encode(s, NON_ALPHANUMERIC).to_string();
    format!(
        "redlander://lan?url={}&code={}&name={}&user={}&pin={}",
        enc(ws_base_url),
        enc(code),
        enc(&host.name),
        enc(&host.user),
        enc(&host.pin),
    )
}

pub async fn read_control<T: DeserializeOwned>(stream: &mut (impl AsyncRead + Unpin)) -> Result<T> {
    let length = stream.read_u32().await? as usize;
    ensure!((1..=MAX_CONTROL).contains(&length), "invalid control size");
    let mut bytes = vec![0; length];
    stream.read_exact(&mut bytes).await?;
    Ok(serde_json::from_slice(&bytes)?)
}

pub async fn write_control<T: Serialize>(
    stream: &mut (impl AsyncWrite + Unpin),
    value: &T,
) -> Result<()> {
    let bytes = serde_json::to_vec(value)?;
    ensure!(bytes.len() <= MAX_CONTROL, "control message too large");
    stream.write_u32(bytes.len() as u32).await?;
    stream.write_all(&bytes).await?;
    stream.flush().await?;
    Ok(())
}

pub fn checked_reply(reply: Reply) -> Result<Reply> {
    if let Some(error) = &reply.error {
        anyhow::bail!("{error}");
    }
    Ok(reply)
}

pub async fn request(url: &str, message: &Request) -> Result<Reply> {
    tokio::time::timeout(std::time::Duration::from_secs(20), async {
        let mut stream = crate::websocket::connect(url)
            .await
            .context("Center TCP/TLS/WebSocket connection failed")?;
        write_control(&mut stream, message)
            .await
            .context("Could not send pairing request")?;
        checked_reply(
            read_control(&mut stream)
                .await
                .context("Center closed before completing pairing response")?,
        )
    })
    .await?
}
