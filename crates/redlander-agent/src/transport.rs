//! Outbound WSS pairing + standby tunnel pool (tmux-link pattern) and direct LAN WSS mode.

use crate::{
    adapters::AgentManager,
    config::{
        PairedHostConfig, add_authorized_phone, current_user, default_host_name,
        is_phone_authorized, load_or_create_host_identity, save_paired_config,
    },
    rpc,
};
use anyhow::{Context, Result, bail, ensure};
use redlander_core::{
    crypto::{IdentityKey, handshake_client, handshake_host},
    pairing::{self, HostInfo, Reply, Request},
    protocol::WireEnvelope,
    websocket,
};
use std::{net::UdpSocket, sync::Arc, time::Duration};
use tokio::{
    net::TcpListener,
    sync::Mutex,
    time::{sleep, timeout},
};
use tokio_tungstenite::tungstenite::{handshake::server::Request as WsRequest, http::Response};

const STANDBY_TUNNELS: usize = 4;

/// Run interactive pairing against a redlander-center, save config, and optionally start serving.
pub async fn pair_with_center(
    center: &str,
    port: u16,
    name: Option<String>,
    insecure_ws: bool,
    serve_after: bool,
) -> Result<()> {
    let identity = load_or_create_host_identity()?;
    let scheme = if insecure_ws { "ws" } else { "wss" };
    let host_info = HostInfo {
        name: name.unwrap_or_else(default_host_name),
        user: current_user(),
        pin: identity.fingerprint(),
    };
    host_info.validate()?;

    let token = pairing::random_secret_hex();
    let code = pairing::random_secret_hex();

    let register_url = format!("{scheme}://{center}:{port}/redlander/register");
    let reg = pairing::request(
        &register_url,
        &Request::Register {
            token: token.clone(),
            code: code.clone(),
            host: host_info.clone(),
        },
    )
    .await
    .context("failed to register pairing session with center")?;

    let link = pairing::pair_link(center, port, &code, &host_info);
    println!("\n=== Redlander Pairing ===");
    println!("Host Name:   {}", host_info.name);
    println!("Fingerprint: {}", host_info.pin);
    println!("Host ID:     {}", reg.id);
    println!("Expires in:  10 minutes\n");
    println!("Open or paste this link in the Redlander iOS app:");
    println!("  {link}\n");
    println!("Waiting for approval from iPhone...");

    let status_url = format!("{scheme}://{center}:{port}/redlander/status");
    let deadline = tokio::time::Instant::now() + Duration::from_secs(pairing::PAIR_TTL_SECS);
    let phone_key = loop {
        ensure!(
            tokio::time::Instant::now() < deadline,
            "pairing timed out waiting for iPhone approval"
        );
        sleep(Duration::from_secs(2)).await;
        match pairing::request(
            &status_url,
            &Request::Status {
                token: token.clone(),
            },
        )
        .await
        {
            Ok(reply) if reply.approved => {
                let key = reply
                    .phone_key
                    .context("center approved pairing without returning phone public key")?;
                break key;
            }
            Ok(_) => continue,
            Err(err) => {
                eprintln!("status poll retry: {err}");
                continue;
            }
        }
    };

    let added = add_authorized_phone(&phone_key, "Paired iPhone")?;
    let paired = PairedHostConfig {
        center: center.to_owned(),
        port,
        scheme: scheme.to_owned(),
        host_id: reg.id,
        token,
        name: host_info.name,
        user: host_info.user,
        pin: host_info.pin,
    };
    let saved_path = save_paired_config(&paired)?;

    println!("Approved! Authorized phone key ({}).", added.fingerprint);
    println!("Saved paired host config to: {}", saved_path.display());
    println!(
        "Tip: Run `redlander-agent install-launchagent {}` to keep this Mac online in the background.",
        saved_path.display()
    );

    if serve_after {
        serve_paired(paired, Some(7890)).await?;
    }
    Ok(())
}

/// Maintain 4 standby outbound WSS tunnels to redlander-center (exact tmux-link resilience model)
/// AND optionally listen on a local LAN E2E port (`0.0.0.0:<lan_port>`) so phones on the same Wi-Fi
/// get sub-10ms LAN-first connections with automatic fallback to the public center.
pub async fn serve_paired(config: PairedHostConfig, lan_port: Option<u16>) -> Result<()> {
    let identity = Arc::new(load_or_create_host_identity()?);
    let mut lan_listener: Option<TcpListener> = None;
    let mut lan_endpoints: Vec<String> = Vec::new();

    if let Some(port) = lan_port
        && port > 0
    {
        match TcpListener::bind(("0.0.0.0", port)).await {
            Ok(listener) => {
                if let Some(lan_ip) = detect_lan_ip() {
                    let url = format!("ws://{lan_ip}:{port}");
                    eprintln!(
                        "redlander-agent: LAN-first E2E listener active at {url}/redlander/direct"
                    );
                    lan_endpoints.push(url);
                }
                lan_listener = Some(listener);
            }
            Err(err) => {
                eprintln!("redlander-agent: optional LAN listener on :{port} skipped ({err})");
            }
        }
    }

    let manager = AgentManager::with_lan_endpoints(identity.fingerprint(), lan_endpoints);
    let tunnel_url = config.ws_url("/redlander/tunnel");

    eprintln!(
        "redlander-agent: serving paired host '{}' ({}) via {} ({STANDBY_TUNNELS} standby tunnels)",
        config.name, config.host_id, tunnel_url
    );

    let mut handles = Vec::new();

    // Optional co-hosted LAN E2E direct listener (pre-authorized phones only, full Redlander E2E v1).
    if let Some(listener) = lan_listener {
        let id_lan = identity.clone();
        let mgr_lan = manager.clone();
        handles.push(tokio::spawn(async move {
            loop {
                let Ok((socket, peer_addr)) = listener.accept().await else {
                    sleep(Duration::from_millis(200)).await;
                    continue;
                };
                let _ = socket.set_nodelay(true);
                let id_key = id_lan.clone();
                let mgr = mgr_lan.clone();
                tokio::spawn(async move {
                    #[allow(clippy::result_large_err)]
                    let upgrade = tokio_tungstenite::accept_hdr_async_with_config(
                        socket,
                        |req: &WsRequest, response| {
                            if req.uri().path() == "/redlander/direct" {
                                Ok(response)
                            } else {
                                Err(Response::builder().status(404).body(None).unwrap())
                            }
                        },
                        Some(websocket::ws_config()),
                    );
                    if let Ok(Ok(ws)) = timeout(Duration::from_secs(10), upgrade).await {
                        let stream = websocket::byte_stream(ws);
                        match handshake_host(stream, &id_key, is_phone_authorized).await {
                            Ok(e2e_session) => {
                                if let Err(err) =
                                    rpc::serve_connection(e2e_session, mgr, "lan").await
                                {
                                    eprintln!("redlander-agent [lan-fast {peer_addr}]: {err}");
                                }
                            }
                            Err(err) => {
                                eprintln!(
                                    "redlander-agent [lan-fast {peer_addr}]: handshake rejected: {err}"
                                );
                            }
                        }
                    }
                });
            }
        }));
    }
    for slot in 0..STANDBY_TUNNELS {
        let url = tunnel_url.clone();
        let token = config.token.clone();
        let id_key = identity.clone();
        let mgr = manager.clone();
        handles.push(tokio::spawn(async move {
            let mut backoff = Duration::from_secs(1);
            loop {
                match open_standby_tunnel(&url, &token).await {
                    Ok(stream) => {
                        backoff = Duration::from_secs(1);
                        let id_key_conn = id_key.clone();
                        let mgr_conn = mgr.clone();
                        // As soon as a phone attaches and sends ClientHello, handle it in its own task
                        // and immediately loop around to replenish this standby tunnel slot.
                        match handshake_host(stream, &id_key_conn, is_phone_authorized).await {
                            Ok(e2e_session) => {
                                tokio::spawn(async move {
                                    if let Err(err) =
                                        rpc::serve_connection(e2e_session, mgr_conn, "center").await
                                    {
                                        eprintln!("redlander-agent [slot {slot}]: session error: {err}");
                                    }
                                });
                            }
                            Err(err) => {
                                // Idle timeout or unauthorized probe: replenish slot cleanly.
                                eprintln!("redlander-agent [slot {slot}]: standby reset ({err})");
                                sleep(Duration::from_millis(200)).await;
                            }
                        }
                    }
                    Err(err) => {
                        eprintln!(
                            "redlander-agent [slot {slot}]: outbound tunnel failed ({err}); retrying in {}s",
                            backoff.as_secs()
                        );
                        sleep(backoff).await;
                        backoff = (backoff * 2).min(Duration::from_secs(30));
                    }
                }
            }
        }));
    }

    for h in handles {
        let _ = h.await;
    }
    Ok(())
}

async fn open_standby_tunnel(url: &str, token: &str) -> Result<tokio::io::DuplexStream> {
    let mut stream = websocket::connect(url).await?;
    pairing::write_control(
        &mut stream,
        &Request::Tunnel {
            token: token.to_owned(),
        },
    )
    .await?;
    let reply = pairing::checked_reply(pairing::read_control(&mut stream).await?)?;
    ensure!(reply.ready, "center did not mark standby tunnel ready");
    Ok(stream)
}

/// Serve direct LAN E2E WebSocket connections + optional one-time LAN pairing endpoint.
pub async fn serve_lan(listen: &str, name: Option<String>, enable_pair: bool) -> Result<()> {
    let identity = Arc::new(load_or_create_host_identity()?);
    let manager = AgentManager::new(identity.fingerprint());
    let listener = TcpListener::bind(listen).await?;
    let local_addr = listener.local_addr()?;

    let lan_ip = detect_lan_ip().unwrap_or_else(|| "127.0.0.1".into());
    let host_info = HostInfo {
        name: name.unwrap_or_else(default_host_name),
        user: current_user(),
        pin: identity.fingerprint(),
    };

    let active_pair_code: Arc<Mutex<Option<(String, u64)>>> = if enable_pair {
        let code = pairing::random_secret_hex();
        let ws_base = format!("ws://{lan_ip}:{}", local_addr.port());
        let link = pairing::lan_link(&ws_base, &code, &host_info);
        println!("\n=== Redlander Direct LAN Mode ===");
        println!("Listening:   ws://{}", local_addr);
        println!("LAN URL:     {ws_base}/redlander/direct");
        println!("Host Name:   {}", host_info.name);
        println!("Fingerprint: {}", host_info.pin);
        println!("\nPaste or open this one-tap pairing link in Redlander iOS:");
        println!("  {link}\n");
        Arc::new(Mutex::new(Some((
            code,
            pairing::now_secs() + pairing::PAIR_TTL_SECS,
        ))))
    } else {
        println!(
            "redlander-agent: serving LAN E2E on ws://{}/redlander/direct (pin={})",
            local_addr, host_info.pin
        );
        Arc::new(Mutex::new(None))
    };

    loop {
        let (socket, peer_addr) = listener.accept().await?;
        let _ = socket.set_nodelay(true);
        let id_key = identity.clone();
        let mgr = manager.clone();
        let pair_state = active_pair_code.clone();
        let expected_pin = host_info.pin.clone();

        tokio::spawn(async move {
            let mut path = None;
            #[allow(clippy::result_large_err)]
            let upgrade = tokio_tungstenite::accept_hdr_async_with_config(
                socket,
                |req: &WsRequest, response| {
                    let p = req.uri().path();
                    if matches!(p, "/redlander/direct" | "/redlander/lan-pair") {
                        path = Some(p.to_owned());
                        Ok(response)
                    } else {
                        Err(Response::builder().status(404).body(None).unwrap())
                    }
                },
                Some(websocket::ws_config()),
            );

            let Ok(Ok(ws)) = timeout(Duration::from_secs(10), upgrade).await else {
                return;
            };
            let Some(route) = path else { return };
            let mut stream = websocket::byte_stream(ws);

            if route == "/redlander/lan-pair" {
                let reply = handle_lan_pair(&mut stream, &pair_state, &expected_pin).await;
                let msg = match reply {
                    Ok(r) => r,
                    Err(err) => Reply {
                        error: Some(err.to_string()),
                        ..Reply::default()
                    },
                };
                let _ = pairing::write_control(&mut stream, &msg).await;
                return;
            }

            // /redlander/direct -> Full Redlander E2E v1 handshake + encrypted RPC
            match handshake_host(stream, &id_key, is_phone_authorized).await {
                Ok(e2e_session) => {
                    if let Err(err) = rpc::serve_connection(e2e_session, mgr, "lan").await {
                        eprintln!("redlander-agent [lan {peer_addr}]: {err}");
                    }
                }
                Err(err) => {
                    eprintln!("redlander-agent [lan {peer_addr}]: handshake rejected: {err}");
                }
            }
        });
    }
}

async fn handle_lan_pair(
    stream: &mut tokio::io::DuplexStream,
    pair_state: &Arc<Mutex<Option<(String, u64)>>>,
    expected_pin: &str,
) -> Result<Reply> {
    let req: Request = timeout(Duration::from_secs(10), pairing::read_control(stream)).await??;
    let Request::Approve {
        code,
        pin,
        phone_key,
    } = req
    else {
        bail!("expected approve request on /redlander/lan-pair");
    };
    ensure!(pin == expected_pin, "host fingerprint mismatch");

    let mut guard = pair_state.lock().await;
    let Some((expected_code, expires_at)) = guard.as_ref() else {
        bail!("LAN pairing is not active or already consumed");
    };
    ensure!(
        pairing::now_secs() <= *expires_at,
        "LAN pairing code expired"
    );
    ensure!(code == *expected_code, "invalid LAN pairing code");

    let added = add_authorized_phone(&phone_key, "LAN iPhone")?;
    *guard = None;
    eprintln!(
        "redlander-agent: LAN pairing approved ({})",
        added.fingerprint
    );
    Ok(Reply {
        id: "direct".into(),
        approved: true,
        ready: true,
        ..Reply::default()
    })
}

/// Built-in E2E client probe (used for CLI verification and automated integration testing).
pub async fn probe_endpoint(
    url: &str,
    pin: &str,
    client_key: &IdentityKey,
    method: &str,
    params: serde_json::Value,
) -> Result<serde_json::Value> {
    let stream = websocket::connect(url).await?;
    let mut session = handshake_client(stream, client_key, pin).await?;
    let req = WireEnvelope::Request {
        id: "probe-1".into(),
        method: method.to_owned(),
        params,
    };
    session.writer.write_json(&req).await?;
    loop {
        let resp: WireEnvelope = session.reader.read_json().await?;
        if let WireEnvelope::Response {
            id,
            ok,
            result,
            error,
        } = resp
            && id == "probe-1"
        {
            if ok {
                return Ok(result.unwrap_or(serde_json::Value::Null));
            }
            bail!("{}", error.unwrap_or_else(|| "RPC error".into()));
        }
    }
}

fn detect_lan_ip() -> Option<String> {
    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("8.8.8.8:80").ok()?;
    Some(socket.local_addr().ok()?.ip().to_string())
}
