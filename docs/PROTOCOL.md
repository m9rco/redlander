# Redlander Wire Protocol Specification (v1)

This document defines the exact wire formats shared between `redlander-core` (Rust), `redlander-center` (Rust), and `Redlander` (iOS / Swift `CryptoKit`).

## 1. Frame Transport

Over any bidirectional byte stream (WebSocket binary stream adapter or raw TCP/Unix stream), messages are framed with a 4-byte big-endian unsigned length prefix:

```text
+-------------------+-----------------------------------+
| length (u32 BE)   | payload (length bytes)            |
+-------------------+-----------------------------------+
```

- Pairing control frames: `1 <= length <= 8192` bytes (UTF-8 JSON).
- E2E handshake frames: exact `136` bytes.
- Encrypted RPC frames: `16 <= length <= 4_194_320` bytes (plaintext up to 4 MiB + 16-byte Poly1305 tag).

## 2. Center Pairing & Relay Routes

When deployed behind nginx mTLS, `redlander-center` serves the following WebSocket paths (with nginx injecting verified `X-Redlander-Device: <hex-serial>`):

| Path | Caller | Purpose |
| --- | --- | --- |
| `/redlander/register` | Host (`pair`) | Register temporary pairing code (`TTL = 600s`) with `HostInfo { name, user, pin }`. |
| `/redlander/status` | Host (`pair`) | Poll whether phone approved pairing; returns `phone_key` on approval. |
| `/redlander/pair` | Phone (mTLS) | `Approve { code, pin, phone_key }` or `Ready { id }`. |
| `/redlander/tunnel` | Host (`serve-paired`) | Hold standby outbound WSS tunnel authenticated by `token`. |
| `/redlander/host/<id>` | Phone (mTLS) | Attach to paired host `<id>`; center splices phone stream with a standby host tunnel via `copy_bidirectional`. |

For direct local network development (`redlander-agent serve-lan`):

| Path | Caller | Purpose |
| --- | --- | --- |
| `/redlander/lan-pair` | Phone | Exchange one-time `code` + `pin` + `phone_key` to authorize the phone key locally. |
| `/redlander/direct` | Phone | Establish an `E2E v1` session directly with the local host daemon. |

### Deep Links

- Center pairing link:
  `redlander://pair?host=<domain>&port=<443>&code=<hex>&name=<urlenc>&user=<urlenc>&pin=SHA256:<b64>`
- Direct LAN link:
  `redlander://lan?url=ws://<ip>:<port>&code=<hex>&name=<urlenc>&user=<urlenc>&pin=SHA256:<b64>`

## 3. End-to-End Encryption (`Redlander E2E v1`)

### Key Formats
- Host identity key: Ed25519 (32-byte raw public key).
- Host fingerprint (`pin`): `"SHA256:" + base64_std_no_pad(SHA256(host_ed25519_pub_32))`.
- Phone identity key: Ed25519 (32-byte raw public key).
- Phone public key line: `"redlander-ed25519 " + base64_std(phone_ed25519_pub_32)`.

### Flight 1: ClientHello (Phone -> Host, 136 bytes)

```text
offset  len  field
0       4    magic = b"RDL1"
4       32   client_ephemeral_x25519_pub
36      32   client_identity_ed25519_pub
68      64   client_sig = Ed25519_Sign(client_id_priv,
               b"redlander-e2e-v1-client-hello" || client_ephemeral_x25519_pub)
132     4    flags = 0x00000000 (u32 BE)
```

Host verification:
1. Check `magic == b"RDL1"` and `flags == 0`.
2. Verify `client_identity_ed25519_pub` is authorized in `~/.config/redlander/authorized_phones.json`.
3. Verify `client_sig` using `client_identity_ed25519_pub`.

### Flight 2: ServerHello (Host -> Phone, 136 bytes)

```text
transcript = b"redlander-e2e-v1-transcript"
          || client_ephemeral_x25519_pub    (32 bytes)
          || client_identity_ed25519_pub    (32 bytes)
          || host_ephemeral_x25519_pub      (32 bytes)
          || host_identity_ed25519_pub      (32 bytes)

offset  len  field
0       4    magic = b"RDL1"
4       32   host_ephemeral_x25519_pub
36      32   host_identity_ed25519_pub
68      64   host_sig = Ed25519_Sign(host_id_priv, transcript)
132     4    flags = 0x00000000 (u32 BE)
```

Phone verification:
1. Check `magic == b"RDL1"` and `flags == 0`.
2. Compute host pin from `host_identity_ed25519_pub` and require exact constant-time match with pinned host fingerprint.
3. Recompute `transcript` and verify `host_sig` using `host_identity_ed25519_pub`.

### Session Key Derivation

```text
shared_secret = X25519(local_ephemeral_priv, peer_ephemeral_pub)  # reject all-zero
salt          = SHA256(transcript)                                # 32 bytes
okm           = HKDF-SHA256(ikm=shared_secret, salt=salt,
                            info=b"redlander-e2e-v1-session-keys", len=64)
c2h_key       = okm[0..32]
h2c_key       = okm[32..64]
```

### Encrypted Data Frames

Each direction maintains an independent `seq: u64` starting at `0`:

```text
nonce (12 bytes) = [0x00, 0x00, 0x00, 0x00] || seq.to_be_bytes()
aad   (14 bytes) = b"rdl1:" || [dir] || seq.to_be_bytes()
                   where dir = 0x01 (client -> host), 0x02 (host -> client)
payload          = ChaCha20Poly1305_Seal(key, nonce, plaintext, aad)
                   (ciphertext || 16-byte tag)
```

## 4. Encrypted JSON-RPC Messages

Inside the E2E tunnel, every plaintext frame is a UTF-8 JSON `WireEnvelope`:

- Request (Client -> Host):
  ```json
  {"kind":"request","id":"req-1","method":"sessions.list","params":{"agent":"codex","limit":40}}
  ```
- Response (Host -> Client):
  ```json
  {"kind":"response","id":"req-1","ok":true,"result":{...},"error":null}
  ```
- Event (Host -> Client):
  ```json
  {"kind":"event","event":"session.delta","payload":{"agent":"codex","session_id":"...","entry":{...}}}
  ```

### Supported RPC Methods

- `ping` -> `{"ts": <unix_ms>, "host": "<name>"}`
- `host.info` -> `HostOverview` (host name, OS, version, per-agent availability & versions)
- `workspaces.list` -> `{"workspaces": ["/path/a", ...]}`
- `sessions.list` (`{agent?, limit?, include_archived?}`) -> `{"sessions": [AgentSession, ...]}`
- `session.get` (`{agent, session_id, limit?}`) -> `SessionDetail` (`session`, `entries`)
- `session.subscribe` (`{agent, session_id}`) -> `{"subscribed": true}` (pushes `session.entry`, `session.status`, `session.completed`, `session.error`)
- `session.unsubscribe` (`{agent, session_id}`) -> `{"subscribed": false}`
- `session.create` (`{agent, cwd, prompt, model?}`) -> `{"session_id": "...", "run_id": "..."}` (streams events immediately)
- `session.send` (`{agent, session_id, prompt, cwd?, model?}`) -> `{"session_id": "...", "run_id": "..."}` (streams events immediately)
- `session.cancel` (`{agent, session_id}`) -> `{"cancelled": true}`
