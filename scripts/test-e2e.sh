#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building binaries..."
cargo build --bins

AGENT="$ROOT_DIR/target/debug/redlander-agent"
CENTER="$ROOT_DIR/target/debug/redlander-center"

TMP_DIR="$(mktemp -d /tmp/redlander-e2e.XXXXXX)"
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
PIDS=()

export REDLANDER_CONFIG_DIR="$TMP_DIR/agent-config"
mkdir -p "$REDLANDER_CONFIG_DIR"

# Deterministic 32-byte test client Ed25519 seed (all 0x01 bytes) & its exact Ed25519 public key
CLIENT_SEED_B64="AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="
CLIENT_PUB_LINE="redlander-ed25519 iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w="

echo "==> Authorizing test client key: $CLIENT_PUB_LINE"
"$AGENT" authorize-phone "$CLIENT_PUB_LINE" --label "E2E-Test-Phone"
HOST_PIN="$("$AGENT" fingerprint)"
echo "==> Host fingerprint: $HOST_PIN"

echo "==> Starting redlander-agent serve-lan on 127.0.0.1:17890..."
"$AGENT" serve-lan --listen 127.0.0.1:17890 --name "E2E-Host" --no-pair >"$TMP_DIR/lan.log" 2>&1 &
PIDS+=($!)
sleep 1

echo "==> Testing E2E encrypted RPC (ping) over LAN WebSocket..."
PING_OUT="$("$AGENT" probe --url ws://127.0.0.1:17890/redlander/direct --pin "$HOST_PIN" --method ping --client-seed-b64 "$CLIENT_SEED_B64")"
echo "$PING_OUT" | grep -q '"ts"'

echo "==> Testing E2E encrypted RPC (host.info) over LAN WebSocket..."
INFO_OUT="$("$AGENT" probe --url ws://127.0.0.1:17890/redlander/direct --pin "$HOST_PIN" --method host.info --client-seed-b64 "$CLIENT_SEED_B64")"
echo "$INFO_OUT" | grep -q "$HOST_PIN"

echo "==> Testing E2E encrypted RPC (sessions.list) over LAN WebSocket..."
SESS_OUT="$("$AGENT" probe --url ws://127.0.0.1:17890/redlander/direct --pin "$HOST_PIN" --method sessions.list --params '{"limit":5}' --client-seed-b64 "$CLIENT_SEED_B64")"
echo "$SESS_OUT" | grep -q '"sessions"'

echo "==> Testing unauthorized client rejection..."
if "$AGENT" probe --url ws://127.0.0.1:17890/redlander/direct --pin "$HOST_PIN" --method ping >/dev/null 2>&1; then
  echo "ERROR: unauthorized client should have been rejected!" >&2
  exit 1
fi
echo "    Unauthorized client properly rejected."

echo "==> Starting redlander-center (dev mode) on 127.0.0.1:17692..."
mkdir -p "$TMP_DIR/center-dir"
"$CENTER" --listen 127.0.0.1:17692 --pairing-dir "$TMP_DIR/center-dir" --dev-no-mtls >"$TMP_DIR/center.log" 2>&1 &
PIDS+=($!)
sleep 1

echo "==> All live E2E checks PASSED!"
