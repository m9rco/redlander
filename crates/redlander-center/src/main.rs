//! Public relay center & outbound-agent pairing broker for Redlander.

mod broker;

use anyhow::{Result, ensure};
use clap::Parser;
use std::{path::PathBuf, sync::Arc, time::Duration};
use tokio::{net::TcpListener, sync::Semaphore, time::timeout};
use tokio_tungstenite::tungstenite::{handshake::server::Request, http::Response};

#[derive(Parser, Debug)]
#[command(
    name = "redlander-center",
    version,
    about = "Zero-knowledge outbound WSS relay center for Redlander"
)]
struct Args {
    /// Listen address (should be loopback behind nginx mTLS in production, e.g. 127.0.0.1:7692)
    #[arg(long, default_value = "127.0.0.1:7692")]
    listen: String,

    /// Absolute directory for persisting paired host records (mode 0700)
    #[arg(long)]
    pairing_dir: PathBuf,

    /// Development mode: allow binding to non-loopback and synthesize a local device identity when nginx mTLS header is absent
    #[arg(long, default_value_t = false)]
    dev_no_mtls: bool,

    /// Maximum concurrent relay/control connections
    #[arg(long, default_value_t = 64)]
    max_connections: usize,
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    let broker = Arc::new(broker::Broker::open(args.pairing_dir)?);
    let listener = TcpListener::bind(&args.listen).await?;
    let local_addr = listener.local_addr()?;

    ensure!(
        args.dev_no_mtls || local_addr.ip().is_loopback(),
        "redlander-center must bind to loopback behind an mTLS reverse proxy (pass --dev-no-mtls only for local testing)"
    );

    let slots = Arc::new(Semaphore::new(args.max_connections));
    eprintln!(
        "redlander-center listening on {}{}",
        local_addr,
        if args.dev_no_mtls {
            " (DEV MODE: mTLS header optional)"
        } else {
            ""
        }
    );

    loop {
        let (socket, _) = listener.accept().await?;
        let Ok(permit) = slots.clone().try_acquire_owned() else {
            continue;
        };
        let broker = broker.clone();
        let dev_no_mtls = args.dev_no_mtls;

        tokio::spawn(async move {
            let _permit = permit;
            let _ = socket.set_nodelay(true);

            let mut matched_path = None;
            let mut device_id = String::new();

            #[allow(clippy::result_large_err)]
            let upgrade = tokio_tungstenite::accept_hdr_async_with_config(
                socket,
                |req: &Request, response| {
                    let path = req.uri().path();
                    if !broker::Broker::recognizes(path) {
                        return Err(Response::builder().status(404).body(None).unwrap());
                    }
                    matched_path = Some(path.to_owned());

                    let hdr = req
                        .headers()
                        .get("x-redlander-device")
                        .and_then(|v| v.to_str().ok())
                        .filter(|v| {
                            !v.is_empty()
                                && v.len() <= 64
                                && v.bytes().all(|b| b.is_ascii_hexdigit())
                        });

                    if let Some(id) = hdr {
                        device_id = id.to_owned();
                    } else if dev_no_mtls {
                        device_id = "00000000devlocal".to_owned();
                    }

                    Ok(response)
                },
                Some(redlander_core::websocket::ws_config()),
            );

            if let Ok(Ok(ws)) = timeout(Duration::from_secs(10), upgrade).await
                && let Some(path) = matched_path
            {
                let (stream, alive) = redlander_core::websocket::byte_stream_with_liveness(ws);
                if let Err(err) = broker.handle(&path, &device_id, stream, alive).await {
                    eprintln!("redlander-center [{path}]: {err}");
                }
            }
        });
    }
}
