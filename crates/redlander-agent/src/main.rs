//! Redlander host daemon & CLI for remotely controlling Codex, Antigravity (AGV), and CodeBuddy.

mod adapters;
mod config;
mod rpc;
mod transport;

use adapters::AgentManager;
use anyhow::{Context, Result};
use clap::{Parser, Subcommand, ValueEnum};
use redlander_core::{crypto::IdentityKey, protocol::AgentKind};
use std::path::PathBuf;

#[derive(Parser, Debug)]
#[command(
    name = "redlander-agent",
    version,
    about = "Host daemon for Redlander — end-to-end encrypted remote control of local Codex, Antigravity (AGV), and CodeBuddy agents"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum AgentArg {
    Codex,
    Agv,
    Codebuddy,
}

impl From<AgentArg> for AgentKind {
    fn from(value: AgentArg) -> Self {
        match value {
            AgentArg::Codex => AgentKind::Codex,
            AgentArg::Agv => AgentKind::Agv,
            AgentArg::Codebuddy => AgentKind::Codebuddy,
        }
    }
}

#[derive(Subcommand, Debug)]
enum Command {
    /// Pair this Mac/Linux host with a public redlander-center (generates a one-tap iOS pairing link)
    Pair {
        /// Public center hostname (e.g. center.example.com)
        #[arg(long)]
        center: String,
        /// Center port
        #[arg(long, default_value_t = 443)]
        port: u16,
        /// Human-readable host name shown on iPhone
        #[arg(long)]
        name: Option<String>,
        /// Use ws:// instead of wss:// (for local development only)
        #[arg(long, default_value_t = false)]
        insecure_ws: bool,
        /// Exit after pairing instead of immediately entering serve-paired mode
        #[arg(long, default_value_t = false)]
        no_serve: bool,
    },

    /// Maintain outbound WSS standby tunnels to a paired redlander-center
    ServePaired {
        /// Path to paired host.json (under ~/.config/redlander/paired/<center>-<port>/host.json)
        config_path: PathBuf,
        /// Local LAN E2E direct port for low-latency same-Wi-Fi acceleration (0 to disable)
        #[arg(long, default_value_t = 7890)]
        lan_port: u16,
    },

    /// Serve direct LAN E2E connections (great for local Wi-Fi testing without a public center)
    ServeLan {
        /// Bind address
        #[arg(long, default_value = "0.0.0.0:7890")]
        listen: String,
        /// Human-readable host name shown on iPhone
        #[arg(long)]
        name: Option<String>,
        /// Disable one-time LAN pairing endpoint (require pre-authorized phone keys only)
        #[arg(long, default_value_t = false)]
        no_pair: bool,
    },

    /// Show host identity fingerprint and detected local agent runtimes (Codex, Antigravity, CodeBuddy)
    Status {
        #[arg(long, default_value_t = false)]
        json: bool,
    },

    /// List discovered local sessions across Codex, Antigravity, and CodeBuddy
    Sessions {
        #[arg(long, value_enum)]
        agent: Option<AgentArg>,
        #[arg(long, default_value_t = 20)]
        limit: usize,
        /// Hide inactive sessions older than this many days (0 to include all)
        #[arg(long, default_value_t = 30)]
        max_age_days: u32,
        #[arg(long, default_value_t = false)]
        json: bool,
    },

    /// Print this host's Ed25519 SHA256 fingerprint
    Fingerprint,

    /// Manually authorize an iPhone's Ed25519 public key (`redlander-ed25519 ...`)
    AuthorizePhone {
        /// Phone public key line copied from the Redlander iOS app
        public_key: String,
        #[arg(long, default_value = "iPhone")]
        label: String,
    },

    /// Install & load a macOS LaunchAgent to keep serve-paired running automatically
    InstallLaunchagent {
        /// Absolute path to paired host.json
        config_path: PathBuf,
    },

    /// End-to-end encrypted RPC probe client (for testing and diagnostics)
    Probe {
        /// Target WebSocket URL (e.g. ws://127.0.0.1:7890/redlander/direct)
        #[arg(long)]
        url: String,
        /// Expected host SHA256 fingerprint
        #[arg(long)]
        pin: String,
        /// RPC method to invoke
        #[arg(long, default_value = "host.info")]
        method: String,
        /// Optional JSON params
        #[arg(long, default_value = "{}")]
        params: String,
        /// Optional base64 32-byte client seed (otherwise uses ephemeral key)
        #[arg(long)]
        client_seed_b64: Option<String>,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();

    match cli.command {
        Command::Pair {
            center,
            port,
            name,
            insecure_ws,
            no_serve,
        } => {
            transport::pair_with_center(&center, port, name, insecure_ws, !no_serve).await?;
        }

        Command::ServePaired {
            config_path,
            lan_port,
        } => {
            let cfg = config::load_paired_config(&config_path)?;
            let port_opt = if lan_port == 0 { None } else { Some(lan_port) };
            transport::serve_paired(cfg, port_opt).await?;
        }

        Command::ServeLan {
            listen,
            name,
            no_pair,
        } => {
            transport::serve_lan(&listen, name, !no_pair).await?;
        }

        Command::Status { json } => {
            let identity = config::load_or_create_host_identity()?;
            let mgr = AgentManager::new(identity.fingerprint());
            let overview = mgr.host_overview();
            if json {
                println!("{}", serde_json::to_string_pretty(&overview)?);
            } else {
                println!("Host:        {} ({})", overview.host_name, overview.user);
                println!("Platform:    {}/{}", overview.os, overview.arch);
                println!("Version:     {}", overview.agent_version);
                println!("Fingerprint: {}", overview.fingerprint);
                println!("\nLocal Agents:");
                for a in overview.agents {
                    let state = if a.controllable {
                        "ready (read + control)"
                    } else if a.installed {
                        "read-only (bridge/CLI needed for send)"
                    } else {
                        "not detected"
                    };
                    println!(
                        "  - {:12} [{}] {}",
                        a.display_name,
                        state,
                        a.version.or(a.detail).unwrap_or_default()
                    );
                }
            }
        }

        Command::Sessions {
            agent,
            limit,
            max_age_days,
            json,
        } => {
            let identity = config::load_or_create_host_identity()?;
            let mgr = AgentManager::new(identity.fingerprint());
            let age_opt = if max_age_days == 0 {
                None
            } else {
                Some(max_age_days)
            };
            let list = mgr
                .list_sessions(agent.map(Into::into), limit, false, age_opt)
                .await?;
            if json {
                println!("{}", serde_json::to_string_pretty(&list)?);
            } else if list.is_empty() {
                println!("No local agent sessions found.");
            } else {
                for s in list {
                    println!(
                        "[{:9}] {:7?} | {} | {} | {}",
                        s.agent.as_str(),
                        s.status,
                        s.id,
                        s.title,
                        s.cwd
                    );
                }
            }
        }

        Command::Fingerprint => {
            let identity = config::load_or_create_host_identity()?;
            println!("{}", identity.fingerprint());
        }

        Command::AuthorizePhone { public_key, label } => {
            let entry = config::add_authorized_phone(&public_key, &label)?;
            println!("Authorized phone '{}' ({})", entry.label, entry.fingerprint);
        }

        Command::InstallLaunchagent { config_path } => {
            install_macos_launchagent(&config_path)?;
        }

        Command::Probe {
            url,
            pin,
            method,
            params,
            client_seed_b64,
        } => {
            let client_key = if let Some(b64) = client_seed_b64 {
                use base64::{Engine, engine::general_purpose};
                let bytes = general_purpose::STANDARD.decode(b64.trim())?;
                anyhow::ensure!(bytes.len() == 32, "client_seed_b64 must decode to 32 bytes");
                let mut seed = [0u8; 32];
                seed.copy_from_slice(&bytes);
                IdentityKey::from_seed(seed)
            } else {
                IdentityKey::generate()
            };
            let params_val: serde_json::Value = serde_json::from_str(&params)?;
            let out =
                transport::probe_endpoint(&url, &pin, &client_key, &method, params_val).await?;
            println!("{}", serde_json::to_string_pretty(&out)?);
        }
    }

    Ok(())
}

fn install_macos_launchagent(config_path: &PathBuf) -> Result<()> {
    anyhow::ensure!(
        cfg!(target_os = "macos"),
        "install-launchagent is only supported on macOS (use deploy/redlander-agent.service on Linux)"
    );
    let abs_cfg = std::fs::canonicalize(config_path)
        .with_context(|| format!("cannot resolve {}", config_path.display()))?;
    let exe = std::env::current_exe().context("cannot determine redlander-agent binary path")?;
    let home = std::env::var("HOME").context("HOME not set")?;
    let launch_agents = PathBuf::from(&home).join("Library").join("LaunchAgents");
    std::fs::create_dir_all(&launch_agents)?;
    let plist_path = launch_agents.join("dev.redlander.agent.plist");
    let log_path = config::config_root()?.join("agent.log");

    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>dev.redlander.agent</string>
  <key>ProgramArguments</key>
  <array>
    <string>{}</string>
    <string>serve-paired</string>
    <string>{}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>{}</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>StandardOutPath</key>
  <string>{}</string>
  <key>StandardErrorPath</key>
  <string>{}</string>
</dict>
</plist>
"#,
        exe.display(),
        abs_cfg.display(),
        config::augmented_path(),
        log_path.display(),
        log_path.display()
    );
    std::fs::write(&plist_path, plist)?;
    println!("Wrote LaunchAgent plist: {}", plist_path.display());
    println!(
        "Load with:\n  launchctl bootstrap gui/$(id -u) {}",
        plist_path.display()
    );
    Ok(())
}
