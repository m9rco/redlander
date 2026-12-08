#!/usr/bin/env bash
# Documented helper to attach Antigravity's ConversationService bridge to redlander-agent.
# Run inside an Antigravity terminal / hook / sidecar where ANTIGRAVITY_LS_ADDRESS and
# ANTIGRAVITY_CSRF_TOKEN are exported.
set -euo pipefail

if [ -z "${ANTIGRAVITY_LS_ADDRESS:-}" ] || [ -z "${ANTIGRAVITY_CSRF_TOKEN:-}" ]; then
  echo "ANTIGRAVITY_LS_ADDRESS and ANTIGRAVITY_CSRF_TOKEN must be set (run from inside Antigravity)." >&2
  exit 1
fi

CONFIG_DIR="${REDLANDER_CONFIG_DIR:-$HOME/.config/redlander}"
mkdir -p "$CONFIG_DIR"
chmod 700 "$CONFIG_DIR"

TARGET="$CONFIG_DIR/agv-bridge.json"
umask 077
python3 - "$TARGET" <<'PY'
import json, os, sys
target = sys.argv[1]
data = {
    "ls_address": os.environ["ANTIGRAVITY_LS_ADDRESS"],
    "csrf_token": os.environ["ANTIGRAVITY_CSRF_TOKEN"],
}
with open(target, "w") as f:
    json.dump(data, f, indent=2)
PY
chmod 600 "$TARGET"
echo "Wrote Antigravity bridge config to $TARGET (mode 600)."
