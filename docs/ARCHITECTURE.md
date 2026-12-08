# Redlander Architecture

Redlander brings the `tmux-link` remote-access model — outbound WSS host tunnels, a zero-knowledge public relay center, mTLS device certificates, and host-key pinning — to **local AI coding agents** (`Codex`, `Antigravity / AGV`, and `CodeBuddy`).

Instead of streaming raw terminal escape sequences over SSH, Redlander streams structured agent sessions, real-time deltas, tool-call cards, file diffs, and control commands over a lightweight, mutually authenticated, end-to-end encrypted channel.

## Topology

```text
iPhone (Redlander.app)                   Public Center (redlander-center)          Mac / Linux (redlander-agent)
┌───────────────────────────┐           ┌────────────────────────────────┐        ┌──────────────────────────────┐
│ SwiftUI Agent Console     │  mTLS WSS │ Pairing Broker & Tunnel Pool   │  WSS   │ Outbound WSS Pool (x4)       │
│ CryptoKit E2E v1          │◄═════════►│ Relays opaque E2E ciphertext   │◄══════►│ E2E v1 Terminator            │
│ Keychain Ed25519 Identity │           │ Never sees prompts or outputs  │        │ Structured RPC Router        │
│ Pinned Host Fingerprints  │           │ Loopback behind nginx mTLS     │        │   ├── Codex Adapter          │
└───────────────────────────┘           └────────────────────────────────┘        │   ├── Antigravity (AGV)      │
                                                                                  │   └── CodeBuddy Adapter      │
              Direct LAN Mode (optional, same E2E v1 protocol):                   └──────────────────────────────┘
              iPhone ◄══════════ E2E v1 over ws://<lan-ip>:7890 ═════════════════► Mac / Linux (serve-lan)
```

## Trust & Security Model

1. **Zero-Knowledge Center**: `redlander-center` operates exclusively as a pairing broker and bidirectional opaque byte relay. It has no access to session content, prompts, source code, or model outputs.
2. **Mutual Device Authentication at the Edge**: Public deployments place `redlander-center` on loopback behind `nginx` configured with client-certificate (mTLS) verification and a per-device authorization map (matching `tmux-link`'s `device-cert.py` workflow).
3. **End-to-End Encryption (`Redlander E2E v1`)**:
   - Every iPhone generates a Keychain-bound Ed25519 identity keypair (`redlander-ed25519 ...`).
   - Every host generates a persistent Ed25519 host keypair (`~/.config/redlander/host_ed25519`, mode `0600`) with a `SHA256:<base64>` fingerprint.
   - Pairing binds the host's pinned fingerprint onto the iPhone and registers the iPhone's Ed25519 public key in the host's `~/.config/redlander/authorized_phones.json`.
   - Each connection runs a fresh 2-flight mutually signed ephemeral X25519 handshake, derives directional keys via HKDF-SHA256 bound to the handshake transcript, and protects all RPC frames with ChaCha20-Poly1305 AEAD and monotonic 64-bit nonces.
   - Because Rust (`ed25519-dalek` / `x25519-dalek` / `hkdf` / `chacha20poly1305`) and Apple `CryptoKit` implement identical RFC primitives, the iOS app requires **no Rust static library or C FFI bridge**.

## Local Agent Adapters

`redlander-agent` exposes a uniform session & transcript model across three local agents:

| Agent | Session Discovery & History | Live Streaming & Remote Control |
| --- | --- | --- |
| **Codex** (`codex`) | Read-only SQLite inspection of `~/.codex/state_5.sqlite` (`threads`) and `~/.codex/thread_history_1.sqlite` (`thread_turns`, `thread_items`), plus `~/.codex/session_index.jsonl` fallback. | Spawns `codex exec --json` (new session) and `codex exec resume --json <id>` (follow-up) with line-by-line JSONL event streaming; falls back to `codex queue` when needed; supports `SIGINT`/`SIGTERM` cancellation. |
| **Antigravity / AGV** (`agv`) | Read-only SQLite inspection of `~/.gemini/antigravity/conversation_summaries.db` and real-time JSONL parsing/tailing of `~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl`. | Dispatches via documented interfaces in priority order: (1) Antigravity `ConversationService` / `agentapi` when `ANTIGRAVITY_LS_ADDRESS` & `ANTIGRAVITY_CSRF_TOKEN` are provided (e.g. via sidecar bridge), (2) `agy` CLI (`REDLANDER_AGV_CMD`), or (3) `google-antigravity` Python SDK. Read/live-watch always works out-of-the-box. |
| **CodeBuddy** (`codebuddy`) | Scans `~/.codebuddy/projects/*/*.jsonl` (`message`, `function_call`, `function_call_result`, `reasoning`, `ai-title`) and merges live status from `codebuddy ps --json`. | Spawns `codebuddy -p --output-format stream-json --verbose` (new) and `--resume <id>` (follow-up) with real-time JSON event streaming; cancels via child signal or `codebuddy stop`. |

## Components

- `crates/redlander-core`: Wire framing, `Redlander E2E v1` handshake & AEAD cipher stream, pairing request/reply types, WebSocket byte-stream adapter, and structured RPC data models.
- `crates/redlander-center`: Lightweight async Rust broker (`tokio` + `tokio-tungstenite`) handling host registration, phone approval, standby outbound tunnel pools, and opaque relay forwarding.
- `crates/redlander-agent`: Host daemon and CLI (`pair`, `serve-paired`, `serve-lan`, `sessions`, `status`, `fingerprint`, `install-launchagent`) integrating all three local agent adapters.
- `ios/`: Native SwiftUI iOS 17+ client generated with XcodeGen, using Apple `CryptoKit`, `Security` Keychain, `URLSessionWebSocketTask`, deep-link pairing (`redlander://`), and a unified multi-agent conversation console.
