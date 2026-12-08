//! WebSocket byte-stream adapter with keepalive pings and optional mTLS client enforcement.

use anyhow::{Result, bail};
use futures_util::{SinkExt, StreamExt};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, DuplexStream};
use tokio_tungstenite::{
    WebSocketStream,
    tungstenite::{Message, protocol::WebSocketConfig},
};

pub fn ws_config() -> WebSocketConfig {
    WebSocketConfig::default()
        .max_message_size(Some(5 * 1024 * 1024))
        .max_frame_size(Some(5 * 1024 * 1024))
}

/// Convert a WebSocketStream into a backpressured AsyncRead + AsyncWrite DuplexStream.
pub fn byte_stream<S>(socket: WebSocketStream<S>) -> DuplexStream
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (client, pump) = tokio::io::duplex(256 * 1024);
    tokio::spawn(async move {
        let (mut tx, mut rx) = socket.split();
        let (mut input, mut output) = tokio::io::split(pump);

        let upload = async {
            let mut bytes = vec![0u8; 32768];
            let mut heartbeat = tokio::time::interval(std::time::Duration::from_secs(20));
            heartbeat.tick().await;
            loop {
                let count = tokio::select! {
                    count = input.read(&mut bytes) => count?,
                    _ = heartbeat.tick() => {
                        tx.send(Message::Ping(Vec::new().into())).await?;
                        continue;
                    }
                };
                if count == 0 {
                    let _ = tx.send(Message::Close(None)).await;
                    break;
                }
                tx.send(Message::Binary(bytes[..count].to_vec().into()))
                    .await?;
            }
            Ok::<_, anyhow::Error>(())
        };

        let download = async {
            while let Some(message) =
                tokio::time::timeout(std::time::Duration::from_secs(65), rx.next()).await?
            {
                match message? {
                    Message::Binary(bytes) => output.write_all(&bytes).await?,
                    Message::Close(_) => break,
                    Message::Ping(_) | Message::Pong(_) => {}
                    _ => bail!("only binary WebSocket messages are supported"),
                }
            }
            Ok::<_, anyhow::Error>(())
        };

        tokio::select! {
            _ = upload => {},
            _ = download => {},
        }
    });
    client
}

#[allow(deprecated)]
pub async fn connect(url: &str) -> Result<DuplexStream> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let (socket, _) =
        tokio_tungstenite::connect_async_with_config(url, Some(ws_config()), true).await?;
    Ok(byte_stream(socket))
}

#[derive(Debug)]
struct RequiredClientCert {
    identity: Arc<dyn rustls::client::ResolvesClientCert>,
    selected: AtomicBool,
}

impl rustls::client::ResolvesClientCert for RequiredClientCert {
    fn resolve(
        &self,
        subjects: &[&[u8]],
        schemes: &[rustls::SignatureScheme],
    ) -> Option<Arc<rustls::sign::CertifiedKey>> {
        let cert = self.identity.resolve(subjects, schemes)?;
        cert.key.choose_scheme(schemes)?;
        self.selected.store(true, Ordering::Relaxed);
        Some(cert)
    }

    fn has_certs(&self) -> bool {
        self.identity.has_certs()
    }
}

#[allow(deprecated)]
pub async fn connect_mtls(url: &str, cert_der: &[u8], key_pkcs8: &[u8]) -> Result<DuplexStream> {
    use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer};

    anyhow::ensure!(url.starts_with("wss://"), "device certificate requires WSS");
    let roots = rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let mut config = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()?
    .with_root_certificates(roots)
    .with_client_auth_cert(
        vec![CertificateDer::from(cert_der.to_owned())],
        PrivatePkcs8KeyDer::from(key_pkcs8.to_owned()).into(),
    )?;

    let resolver = Arc::new(RequiredClientCert {
        identity: config.client_auth_cert_resolver.clone(),
        selected: AtomicBool::new(false),
    });
    config.client_auth_cert_resolver = resolver.clone();
    config.resumption = rustls::client::Resumption::disabled();

    let connector = tokio_tungstenite::Connector::Rustls(Arc::new(config));
    let (socket, _) = tokio_tungstenite::connect_async_tls_with_config(
        url,
        Some(ws_config()),
        true,
        Some(connector),
    )
    .await?;
    anyhow::ensure!(
        resolver.selected.load(Ordering::Relaxed),
        "gateway did not request a compatible client certificate"
    );
    Ok(byte_stream(socket))
}
