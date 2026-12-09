//! Outbound-agent pairing broker & opaque E2E ciphertext relay.

use anyhow::{Context, Result, bail, ensure};
use fs2::FileExt;
use redlander_core::pairing::{self, HostInfo, PAIR_TTL_SECS, Reply, Request};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, VecDeque},
    fs::{self, File, OpenOptions},
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncWriteExt, DuplexStream, copy_bidirectional},
    sync::Mutex,
    time::timeout,
};

#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

const MAX_HOSTS: usize = 128;
const MAX_TUNNELS_PER_HOST: usize = 8;

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Record {
    id: String,
    token_hash: String,
    code_hash: String,
    created: u64,
    host: HostInfo,
    device: Option<String>,
    phone_key: Option<String>,
}

struct StandbyTunnel {
    stream: DuplexStream,
    alive: Arc<AtomicBool>,
}

impl StandbyTunnel {
    fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Acquire)
    }
}

pub struct Broker {
    directory: PathBuf,
    records: Mutex<Vec<Record>>,
    tunnels: Mutex<HashMap<String, VecDeque<StandbyTunnel>>>,
    _lock: File,
}

impl Broker {
    pub fn open(directory: PathBuf) -> Result<Self> {
        ensure!(
            directory.is_absolute(),
            "pairing directory must be an absolute path"
        );
        fs::create_dir_all(&directory)?;
        #[cfg(unix)]
        fs::set_permissions(&directory, fs::Permissions::from_mode(0o700))?;

        let mut lock_opts = OpenOptions::new();
        lock_opts
            .create(true)
            .truncate(false)
            .read(true)
            .write(true);
        #[cfg(unix)]
        lock_opts.mode(0o600);
        let lock = lock_opts.open(directory.join("lock"))?;
        lock.try_lock_exclusive()
            .context("pairing directory is already in use by another center process")?;

        let hosts_path = directory.join("hosts.json");
        let records = match fs::read(&hosts_path) {
            Ok(bytes) => serde_json::from_slice::<Vec<Record>>(&bytes)?,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(err) => return Err(err.into()),
        };
        ensure!(records.len() <= MAX_HOSTS, "pairing registry is too large");

        Ok(Self {
            directory,
            records: Mutex::new(records),
            tunnels: Mutex::new(HashMap::new()),
            _lock: lock,
        })
    }

    pub fn recognizes(path: &str) -> bool {
        matches!(
            path,
            "/redlander/register" | "/redlander/status" | "/redlander/pair" | "/redlander/tunnel"
        ) || path
            .strip_prefix("/redlander/host/")
            .is_some_and(is_valid_host_id)
    }

    fn persist(&self, records: &[Record]) -> Result<()> {
        let tmp = self.directory.join("hosts.new");
        let mut opts = OpenOptions::new();
        opts.create(true).truncate(true).write(true);
        #[cfg(unix)]
        opts.mode(0o600);
        let mut file = opts.open(&tmp)?;
        std::io::Write::write_all(&mut file, &serde_json::to_vec_pretty(records)?)?;
        file.sync_all()?;
        let dst = self.directory.join("hosts.json");
        #[cfg(windows)]
        let _ = fs::remove_file(&dst);
        fs::rename(&tmp, &dst)?;
        #[cfg(unix)]
        File::open(&self.directory)?.sync_all()?;
        Ok(())
    }

    async fn find_by_token(&self, token: &str) -> Result<Record> {
        ensure!(pairing::valid_secret(token), "invalid agent credential");
        let digest = pairing::hash_secret(token);
        self.records
            .lock()
            .await
            .iter()
            .find(|r| r.token_hash == digest)
            .cloned()
            .context("unknown agent token")
    }

    fn prune_expired(records: &mut Vec<Record>, now: u64) {
        records.retain(|r| r.device.is_some() || now.saturating_sub(r.created) <= PAIR_TTL_SECS);
    }

    fn prune_dead_tunnels(queue: &mut VecDeque<StandbyTunnel>) {
        queue.retain(|t| t.is_alive());
    }

    async fn handle_control(&self, route: &str, device: &str, req: Request) -> Result<Reply> {
        match (route, req) {
            ("/redlander/register", Request::Register { token, code, host }) => {
                ensure!(pairing::valid_secret(&token), "invalid registration token");
                ensure!(pairing::valid_secret(&code), "invalid pairing code");
                host.validate()?;

                let mut records = self.records.lock().await;
                let now = pairing::now_secs();
                Self::prune_expired(&mut records, now);
                ensure!(records.len() < MAX_HOSTS, "host registry limit reached");

                let token_hash = pairing::hash_secret(&token);
                let code_hash = pairing::hash_secret(&code);
                ensure!(
                    !records
                        .iter()
                        .any(|r| r.token_hash == token_hash || r.code_hash == code_hash),
                    "duplicate registration token or code"
                );

                let id = pairing::random_secret_hex()[..32].to_owned();
                records.push(Record {
                    id: id.clone(),
                    token_hash,
                    code_hash,
                    created: now,
                    host,
                    device: None,
                    phone_key: None,
                });
                self.persist(&records)?;
                Ok(Reply {
                    id,
                    ..Reply::default()
                })
            }

            ("/redlander/status", Request::Status { token }) => {
                ensure!(pairing::valid_secret(&token), "invalid status token");
                let digest = pairing::hash_secret(&token);
                let mut records = self.records.lock().await;
                let now = pairing::now_secs();
                Self::prune_expired(&mut records, now);
                let rec = records
                    .iter()
                    .find(|r| r.token_hash == digest)
                    .context("pairing session expired or unknown")?;
                let approved = rec.device.is_some() && rec.phone_key.is_some();
                Ok(Reply {
                    id: rec.id.clone(),
                    approved,
                    phone_key: rec.phone_key.clone(),
                    ..Reply::default()
                })
            }

            (
                "/redlander/pair",
                Request::Approve {
                    code,
                    pin,
                    phone_key,
                },
            ) => {
                ensure!(!device.is_empty(), "missing authenticated device identity");
                ensure!(pairing::valid_secret(&code), "invalid pairing code");
                let normalized_key = pairing::normalize_phone_key(&phone_key)?;

                let code_hash = pairing::hash_secret(&code);
                let mut records = self.records.lock().await;
                let now = pairing::now_secs();
                Self::prune_expired(&mut records, now);

                let rec = records
                    .iter_mut()
                    .find(|r| r.code_hash == code_hash)
                    .context("pairing code expired or not found")?;
                ensure!(rec.device.is_none(), "pairing code already consumed");
                ensure!(
                    rec.host.pin == pin,
                    "host fingerprint does not match registration"
                );

                rec.device = Some(device.to_owned());
                rec.phone_key = Some(normalized_key);
                let id = rec.id.clone();
                self.persist(&records)?;

                Ok(Reply {
                    id,
                    approved: true,
                    ..Reply::default()
                })
            }

            ("/redlander/pair", Request::Ready { id }) => {
                ensure!(!device.is_empty(), "missing authenticated device identity");
                let authorized = self
                    .records
                    .lock()
                    .await
                    .iter()
                    .any(|r| r.id == id && r.device.as_deref() == Some(device));
                ensure!(authorized, "device is not authorized for this host");
                let mut tunnels = self.tunnels.lock().await;
                let ready = tunnels.get_mut(&id).is_some_and(|q| {
                    Self::prune_dead_tunnels(q);
                    !q.is_empty()
                });
                Ok(Reply {
                    id,
                    approved: true,
                    ready,
                    ..Reply::default()
                })
            }

            _ => bail!("invalid pairing action for route {route}"),
        }
    }

    pub async fn handle(
        &self,
        route: &str,
        device: &str,
        mut stream: DuplexStream,
        alive: Arc<AtomicBool>,
    ) -> Result<()> {
        if let Some(host_id) = route.strip_prefix("/redlander/host/") {
            ensure!(is_valid_host_id(host_id), "invalid host id");
            ensure!(!device.is_empty(), "missing authenticated device identity");

            let authorized = self
                .records
                .lock()
                .await
                .iter()
                .any(|r| r.id == host_id && r.device.as_deref() == Some(device));
            ensure!(authorized, "device is not authorized for this host");

            // Pop the freshest live standby tunnel, pruning any stale/closed tunnels first.
            let mut host_tunnel = {
                let mut tunnels = self.tunnels.lock().await;
                let queue = tunnels.get_mut(host_id);
                let mut picked = None;
                if let Some(q) = queue {
                    Self::prune_dead_tunnels(q);
                    while let Some(candidate) = q.pop_back() {
                        if candidate.is_alive() {
                            picked = Some(candidate.stream);
                            break;
                        }
                    }
                }
                picked
            }
            .context("host is currently offline (no live standby outbound tunnel available)")?;

            // Forward raw E2E encrypted bytes without inspecting or modifying them.
            let _ = copy_bidirectional(&mut stream, &mut host_tunnel).await;
            let _ = stream.shutdown().await;
            let _ = host_tunnel.shutdown().await;
            return Ok(());
        }

        if route == "/redlander/tunnel" {
            let req: Request = timeout(Duration::from_secs(10), pairing::read_control(&mut stream))
                .await
                .context("timed out waiting for tunnel registration")??;
            let Request::Tunnel { token } = req else {
                let _ = pairing::write_control(
                    &mut stream,
                    &Reply {
                        error: Some("expected tunnel action".into()),
                        ..Reply::default()
                    },
                )
                .await;
                bail!("expected tunnel action");
            };

            let rec = match self.find_by_token(&token).await {
                Ok(rec) if rec.device.is_some() => rec,
                Ok(_) => {
                    let _ = pairing::write_control(
                        &mut stream,
                        &Reply {
                            error: Some("host pairing has not been approved yet".into()),
                            ..Reply::default()
                        },
                    )
                    .await;
                    bail!("unapproved host tried to register tunnel");
                }
                Err(err) => {
                    let _ = pairing::write_control(
                        &mut stream,
                        &Reply {
                            error: Some(err.to_string()),
                            ..Reply::default()
                        },
                    )
                    .await;
                    return Err(err);
                }
            };

            pairing::write_control(
                &mut stream,
                &Reply {
                    id: rec.id.clone(),
                    approved: true,
                    ready: true,
                    ..Reply::default()
                },
            )
            .await?;

            if !alive.load(Ordering::Acquire) {
                return Ok(());
            }

            let mut tunnels = self.tunnels.lock().await;
            let queue = tunnels.entry(rec.id).or_default();
            Self::prune_dead_tunnels(queue);
            while queue.len() >= MAX_TUNNELS_PER_HOST {
                if let Some(mut stale) = queue.pop_front() {
                    let _ = stale.stream.shutdown().await;
                }
            }
            queue.push_back(StandbyTunnel { stream, alive });
            return Ok(());
        }

        // Control request routes: register, status, pair
        let req: Request = timeout(Duration::from_secs(10), pairing::read_control(&mut stream))
            .await
            .context("timed out waiting for control request")??;
        let reply = match self.handle_control(route, device, req).await {
            Ok(reply) => reply,
            Err(err) => Reply {
                error: Some(err.to_string()),
                ..Reply::default()
            },
        };
        pairing::write_control(&mut stream, &reply).await?;
        let _ = stream.shutdown().await;
        Ok(())
    }
}

fn is_valid_host_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

#[cfg(test)]
mod tests {
    use super::*;
    use redlander_core::crypto::{IdentityKey, handshake_client, handshake_host};

    fn live_flag() -> Arc<AtomicBool> {
        Arc::new(AtomicBool::new(true))
    }

    #[tokio::test]
    async fn full_pairing_and_e2e_relay_through_broker() -> Result<()> {
        let dir = std::env::temp_dir().join(format!(
            "redlander-broker-test-{}",
            pairing::random_secret_hex()
        ));
        let broker = Arc::new(Broker::open(dir.clone())?);

        let host_id_key = IdentityKey::generate();
        let phone_id_key = IdentityKey::generate();
        let token = pairing::random_secret_hex();
        let code = pairing::random_secret_hex();
        let host_info = HostInfo {
            name: "Mac-Studio".into(),
            user: "marco".into(),
            pin: host_id_key.fingerprint(),
        };

        // 1. Register
        let (mut c, s) = tokio::io::duplex(8192);
        let b = broker.clone();
        let t =
            tokio::spawn(async move { b.handle("/redlander/register", "", s, live_flag()).await });
        pairing::write_control(
            &mut c,
            &Request::Register {
                token: token.clone(),
                code: code.clone(),
                host: host_info.clone(),
            },
        )
        .await?;
        let reg_reply = pairing::checked_reply(pairing::read_control(&mut c).await?)?;
        t.await??;
        assert_eq!(reg_reply.id.len(), 32);

        // 2. Approve from phone (device = aabbcc)
        let (mut c, s) = tokio::io::duplex(8192);
        let b = broker.clone();
        let t = tokio::spawn(
            async move { b.handle("/redlander/pair", "aabbcc", s, live_flag()).await },
        );
        pairing::write_control(
            &mut c,
            &Request::Approve {
                code: code.clone(),
                pin: host_info.pin.clone(),
                phone_key: phone_id_key.public_line(),
            },
        )
        .await?;
        let app_reply = pairing::checked_reply(pairing::read_control(&mut c).await?)?;
        t.await??;
        assert!(app_reply.approved);
        assert_eq!(app_reply.id, reg_reply.id);

        // 3. Register 4 standby tunnels that subsequently die (simulating host restart/sleep)
        for _ in 0..4 {
            let (mut dead_host, broker_side) = tokio::io::duplex(8192);
            let dead_flag = live_flag();
            let b = broker.clone();
            let flag_clone = dead_flag.clone();
            let t = tokio::spawn(async move {
                b.handle("/redlander/tunnel", "", broker_side, flag_clone)
                    .await
            });
            pairing::write_control(
                &mut dead_host,
                &Request::Tunnel {
                    token: token.clone(),
                },
            )
            .await?;
            let _ = pairing::checked_reply(pairing::read_control(&mut dead_host).await?)?;
            t.await??;
            dead_flag.store(false, Ordering::Release);
            drop(dead_host);
        }

        // 4. Host opens a fresh live standby tunnel
        let (mut host_side, broker_host_side) = tokio::io::duplex(65536);
        let b = broker.clone();
        let t = tokio::spawn(async move {
            b.handle("/redlander/tunnel", "", broker_host_side, live_flag())
                .await
        });
        pairing::write_control(
            &mut host_side,
            &Request::Tunnel {
                token: token.clone(),
            },
        )
        .await?;
        let tun_reply = pairing::checked_reply(pairing::read_control(&mut host_side).await?)?;
        t.await??;
        assert!(tun_reply.ready);

        // 5. Unauthorized device is rejected
        let (_bad_phone, broker_bad) = tokio::io::duplex(8192);
        let route = format!("/redlander/host/{}", reg_reply.id);
        assert!(
            broker
                .handle(&route, "deadbeef", broker_bad, live_flag())
                .await
                .is_err()
        );

        // 6. Authorized phone connects on FIRST attempt (broker skips the 4 dead tunnels!)
        let (phone_side, broker_phone_side) = tokio::io::duplex(65536);
        let b = broker.clone();
        let route_clone = route.clone();
        let splice_task = tokio::spawn(async move {
            b.handle(&route_clone, "aabbcc", broker_phone_side, live_flag())
                .await
        });

        let expected_phone_pub = phone_id_key.public_bytes();
        let host_e2e = tokio::spawn(async move {
            let mut sess =
                handshake_host(host_side, &host_id_key, |k| *k == expected_phone_pub).await?;
            let frame = sess.reader.read_frame().await?;
            assert_eq!(frame, b"ping-through-center");
            sess.writer.write_frame(b"pong-from-host").await?;
            Ok::<_, anyhow::Error>(())
        });

        let mut phone_sess = handshake_client(phone_side, &phone_id_key, &host_info.pin).await?;
        phone_sess
            .writer
            .write_frame(b"ping-through-center")
            .await?;
        let resp = phone_sess.reader.read_frame().await?;
        assert_eq!(resp, b"pong-from-host");

        host_e2e.await??;
        drop(phone_sess);
        let _ = splice_task.await;
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
