#!/usr/bin/env bash
# End-to-end iPhone installer & mTLS + host pairing script for Redlander (bundle: dev.redlander.mobile).
# Automates:
#   1. Building & signing Redlander.app (new bundle dev.redlander.mobile) via Xcode
#   2. Installing & launching on the paired iPhone via devicectl
#   3. Pulling iPhone's generated P-256 mTLS public key & Ed25519 identity public key
#   4. Signing the iPhone mTLS client certificate with ~/.config/redlander/mtls/device-ca.key
#   5. Publishing the device serial grant to bj.lander.work nginx and reloading nginx
#   6. Pushing redlander-enrollment.json to iPhone Documents
#   7. Authorizing the iPhone Ed25519 key on this Mac, pairing with bj.lander.work, and installing LaunchAgent
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="dev.redlander.mobile"
DEVICE_UDID="${1:-00008150-001275942247801C}"
CENTER_HOST="${REDLANDER_CENTER_HOST:-bj.lander.work}"
CENTER_SSH_USER="${REDLANDER_CENTER_SSH_USER:-ubuntu}"
CENTER_SSH_KEY="${REDLANDER_CENTER_SSH_KEY:-$HOME/lab/pem/bj.pem}"
CA_DIR="${REDLANDER_CA_DIR:-$HOME/.config/redlander/mtls}"
AGENT_BIN="${REDLANDER_AGENT_BIN:-$HOME/.local/bin/redlander-agent}"

export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"

echo "==> [1/7] Generating Xcode project & building signed $BUNDLE_ID..."
(cd "$ROOT_DIR/ios" && xcodegen generate)
xcodebuild \
  -project "$ROOT_DIR/ios/Redlander.xcodeproj" \
  -scheme Redlander \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$ROOT_DIR/ios/DerivedData" \
  -allowProvisioningUpdates \
  build

APP_PATH="$ROOT_DIR/ios/DerivedData/Build/Products/Release-iphoneos/Redlander.app"
test -d "$APP_PATH"

echo "==> [2/7] Installing Redlander.app onto iPhone ($DEVICE_UDID)..."
xcrun devicectl device install app --device "$DEVICE_UDID" "$APP_PATH"

echo "==> [3/7] Launching Redlander once to generate Keychain Ed25519 & P-256 keys..."
xcrun devicectl device process launch --device "$DEVICE_UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
sleep 3

TMP_DIR="$(mktemp -d /tmp/redlander-enroll.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> [4/7] Pulling device public keys (no private keys leave iPhone)..."
xcrun devicectl device copy from \
  --device "$DEVICE_UDID" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE_ID" \
  --source Documents/redlander-device-public.pem \
  --destination "$TMP_DIR/device.pub"

xcrun devicectl device copy from \
  --device "$DEVICE_UDID" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE_ID" \
  --source Documents/redlander-phone-public-key.pub \
  --destination "$TMP_DIR/phone.pub"

PHONE_KEY="$(tr -d '\r\n' < "$TMP_DIR/phone.pub")"

echo "==> [5/7] Issuing P-256 mTLS client certificate & authorizing on $CENTER_HOST..."
if [ ! -d "$CA_DIR" ]; then
  python3 "$ROOT_DIR/deploy/device-cert.py" init "$CA_DIR"
fi
CERT_OUT="$CA_DIR/phone-${DEVICE_UDID}.cer"
python3 "$ROOT_DIR/deploy/device-cert.py" issue "$CA_DIR" "iphone" "$TMP_DIR/device.pub" "$CERT_OUT"
GRANT_LINE="$(python3 "$ROOT_DIR/deploy/device-cert.py" grant "$CERT_OUT")"
SERIAL="$(python3 "$ROOT_DIR/deploy/device-cert.py" serial "$CERT_OUT")"

printf '%s\n' "$GRANT_LINE" | ssh -o BatchMode=yes -i "$CENTER_SSH_KEY" "${CENTER_SSH_USER}@${CENTER_HOST}" '
  set -euo pipefail
  LINE="$(cat)"
  grep -qxF "$LINE" /etc/nginx/redlander/authorized-devices.map 2>/dev/null || printf "%s\n" "$LINE" | sudo tee -a /etc/nginx/redlander/authorized-devices.map >/dev/null
  sudo nginx -t
  sudo systemctl reload nginx
'

echo "==> [6/7] Pushing mTLS enrollment manifest to iPhone..."
python3 - "$CENTER_HOST" "$CERT_OUT" "$TMP_DIR/enrollment.json" <<'PY'
import base64, json, sys
host, cert_path, out_path = sys.argv[1:4]
with open(cert_path, "rb") as f:
    b64 = base64.b64encode(f.read()).decode()
with open(out_path, "w") as f:
    json.dump({"host": host, "certificate": b64}, f)
PY

xcrun devicectl device copy to \
  --device "$DEVICE_UDID" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE_ID" \
  --source "$TMP_DIR/enrollment.json" \
  --destination Documents/redlander-enrollment.json

echo "==> [7/7] Authorizing iPhone Ed25519 key on this Mac..."
"$AGENT_BIN" authorize-phone "$PHONE_KEY" --label "Marco-iPhone"

echo ""
echo "============================================================"
echo " iPhone enrolled successfully!"
echo "   Bundle ID:     $BUNDLE_ID"
echo "   mTLS Serial:   $SERIAL"
echo "   Center:        https://$CENTER_HOST"
echo ""
echo " Next: Open Redlander on your iPhone once so it imports the mTLS cert,"
echo " then run on this Mac:"
echo "   $AGENT_BIN pair --center $CENTER_HOST"
echo "============================================================"
