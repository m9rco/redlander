#!/usr/bin/env bash
# Build unsigned Release IPAs for Redlander (and optionally TmuxLink) and
# publish them to a private self-hosted SideStore source via SSH/SCP.
#
# Configuration is read from ~/.config/redlander/sidestore-source.json:
# {
#   "base_url": "https://bj.lander.work",
#   "token": "<random-secret-token>",
#   "ssh_host": "ubuntu@bj.lander.work",
#   "ssh_key": "/path/to/key.pem",
#   "remote_dir": "/var/www/sidestore/<token>",
#   "source_name": "Redlander Private Source",
#   "source_identifier": "dev.redlander.sidestore.source"
# }
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG_FILE="${SIDESTORE_CONFIG:-$HOME/.config/redlander/sidestore-source.json}"

BUILD_REDLANDER=0
BUILD_TMUXLINK=0
SKIP_BUILD=0
STAGE_DIR=""
REDLANDER_NOTES=""
TMUXLINK_NOTES=""
TMUXLINK_XCODEPROJ=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]
  --redlander              Build & publish Redlander only
  --tmuxlink               Build & publish TmuxLink only
  --all                    Build & publish both Redlander and TmuxLink (default)
  --skip-build             Reuse pre-built IPAs inside --stage-dir
  --stage-dir <dir>        Working directory for build artifacts (default: temp dir)
  --notes <text>           Release notes for Redlander
  --tmuxlink-notes <text>  Release notes for TmuxLink
  --tmuxlink-xcodeproj <p> Explicit TmuxLink.xcodeproj path
  -h, --help               Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --redlander) BUILD_REDLANDER=1; shift ;;
    --tmuxlink) BUILD_TMUXLINK=1; shift ;;
    --all) BUILD_REDLANDER=1; BUILD_TMUXLINK=1; shift ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --stage-dir) STAGE_DIR="$2"; shift 2 ;;
    --notes) REDLANDER_NOTES="$2"; shift 2 ;;
    --tmuxlink-notes) TMUXLINK_NOTES="$2"; shift 2 ;;
    --tmuxlink-xcodeproj) TMUXLINK_XCODEPROJ="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ $BUILD_REDLANDER -eq 0 && $BUILD_TMUXLINK -eq 0 ]]; then
  BUILD_REDLANDER=1
  BUILD_TMUXLINK=1
fi

if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "Missing SideStore source config: $CONFIG_FILE" >&2
  exit 1
fi

read_cfg() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get(sys.argv[2], ""))' "$CONFIG_FILE" "$1"
}

BASE_URL="$(read_cfg base_url)"
TOKEN="$(read_cfg token)"
SSH_HOST="$(read_cfg ssh_host)"
SSH_KEY="$(read_cfg ssh_key)"
REMOTE_DIR="$(read_cfg remote_dir)"
SOURCE_NAME="$(read_cfg source_name)"
SOURCE_ID="$(read_cfg source_identifier)"
SOURCE_URL="${BASE_URL%/}/sidestore/${TOKEN}"

if [[ -z "$BASE_URL" || -z "$TOKEN" || -z "$SSH_HOST" || -z "$REMOTE_DIR" ]]; then
  echo "Incomplete config in $CONFIG_FILE" >&2
  exit 1
fi

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
if [[ -n "$SSH_KEY" ]]; then
  SSH_OPTS+=(-i "$SSH_KEY")
fi

CLEANUP_STAGE=0
if [[ -z "$STAGE_DIR" ]]; then
  STAGE_DIR="$(mktemp -d /tmp/redlander-sidestore.XXXXXX)"
  CLEANUP_STAGE=1
fi
trap 'if [[ $CLEANUP_STAGE -eq 1 ]]; then rm -rf "$STAGE_DIR"; fi' EXIT
mkdir -p "$STAGE_DIR/out"

DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR

resolve_tmuxlink_xcodeproj() {
  if [[ -n "$TMUXLINK_XCODEPROJ" && -d "$TMUXLINK_XCODEPROJ" ]]; then
    echo "$TMUXLINK_XCODEPROJ"
    return
  fi
  local plist="$HOME/Library/LaunchAgents/dev.tmuxlink.renew.plist"
  if [[ -f "$plist" ]]; then
    local helper
    helper="$(plutil -extract ProgramArguments.1 raw "$plist" 2>/dev/null || true)"
    if [[ -n "$helper" ]]; then
      local cand
      cand="$(dirname "$helper")/ios/TmuxLink.xcodeproj"
      if [[ -d "$cand" ]]; then
        echo "$cand"
        return
      fi
    fi
  fi
  local latest
  latest="$(ls -td "$HOME/Library/Application Support/TmuxLink/Renewal"/snapshot-*/ios/TmuxLink.xcodeproj 2>/dev/null | head -n 1 || true)"
  echo "$latest"
}

package_app() {
  local name="$1"
  local app_path="$2"
  local ver
  ver="$(plutil -extract CFBundleShortVersionString raw "$app_path/Info.plist")"
  local work="$STAGE_DIR/pkg-$name"
  rm -rf "$work"
  mkdir -p "$work/Payload"
  ditto "$app_path" "$work/Payload/$(basename "$app_path")"
  # Strip signing artifacts and PlugIns/*.appex (SideStore 0.7.0 has a continuation
  # leak in selectAppExtensionsToRemove when an IPA contains app extensions).
  rm -rf "$work/Payload/$(basename "$app_path")/_CodeSignature" \
         "$work/Payload/$(basename "$app_path")/embedded.mobileprovision" \
         "$work/Payload/$(basename "$app_path")/PlugIns"
  local out_ipa="$STAGE_DIR/out/${name}-${ver}.ipa"
  rm -f "$out_ipa"
  (cd "$work" && zip -qry "$out_ipa" Payload)
  echo "$out_ipa"
}

REDLANDER_IPA=""
TMUXLINK_IPA=""
REDLANDER_ICON="$REPO_ROOT/ios/Redlander/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
TMUXLINK_ICON=""

if [[ $BUILD_REDLANDER -eq 1 ]]; then
  if [[ $SKIP_BUILD -eq 0 ]]; then
    if [[ ! -d "$REPO_ROOT/ios/Redlander.xcodeproj" ]]; then
      (cd "$REPO_ROOT/ios" && xcodegen generate)
    fi
    echo "==> Building Redlander (Release, unsigned for SideStore)..."
    xcodebuild \
      -project "$REPO_ROOT/ios/Redlander.xcodeproj" \
      -scheme Redlander \
      -configuration Release \
      -destination 'generic/platform=iOS' \
      -derivedDataPath "$STAGE_DIR/derived-redlander" \
      CODE_SIGNING_ALLOWED=NO \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY="" \
      build | tail -n 10
    REDLANDER_IPA="$(package_app Redlander "$STAGE_DIR/derived-redlander/Build/Products/Release-iphoneos/Redlander.app")"
  else
    REDLANDER_IPA="$(ls -t "$STAGE_DIR/out"/Redlander-*.ipa 2>/dev/null | head -n 1 || true)"
  fi
  if [[ -z "$REDLANDER_IPA" || ! -f "$REDLANDER_IPA" ]]; then
    echo "Redlander IPA not found" >&2
    exit 1
  fi
  echo "    Built: $REDLANDER_IPA ($(stat -f%z "$REDLANDER_IPA") bytes)"
fi

if [[ $BUILD_TMUXLINK -eq 1 ]]; then
  TMUX_PROJ="$(resolve_tmuxlink_xcodeproj)"
  if [[ -n "$TMUX_PROJ" ]]; then
    TMUX_ICON_CAND="$(dirname "$TMUX_PROJ")/Terminal/Assets.xcassets/AppIcon.appiconset/Icon.png"
    [[ -f "$TMUX_ICON_CAND" ]] && TMUXLINK_ICON="$TMUX_ICON_CAND"
  fi
  if [[ $SKIP_BUILD -eq 0 ]]; then
    if [[ -z "$TMUX_PROJ" || ! -d "$TMUX_PROJ" ]]; then
      echo "TmuxLink.xcodeproj not found; pass --tmuxlink-xcodeproj or --redlander" >&2
      exit 1
    fi
    echo "==> Building TmuxLink (Release, unsigned for SideStore)..."
    xcodebuild \
      -project "$TMUX_PROJ" \
      -scheme TmuxLink \
      -configuration Release \
      -destination 'generic/platform=iOS' \
      -derivedDataPath "$STAGE_DIR/derived-tmuxlink" \
      CODE_SIGNING_ALLOWED=NO \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY="" \
      build | tail -n 10
    TMUXLINK_IPA="$(package_app TmuxLink "$STAGE_DIR/derived-tmuxlink/Build/Products/Release-iphoneos/TmuxLink.app")"
  else
    TMUXLINK_IPA="$(ls -t "$STAGE_DIR/out"/TmuxLink-*.ipa 2>/dev/null | head -n 1 || true)"
  fi
  if [[ -z "$TMUXLINK_IPA" || ! -f "$TMUXLINK_IPA" ]]; then
    echo "TmuxLink IPA not found" >&2
    exit 1
  fi
  echo "    Built: $TMUXLINK_IPA ($(stat -f%z "$TMUXLINK_IPA") bytes)"
fi

EXISTING_JSON="$STAGE_DIR/existing-apps.json"
ssh "${SSH_OPTS[@]}" "$SSH_HOST" "cat '$REMOTE_DIR/apps.json' 2>/dev/null || true" > "$EXISTING_JSON" || true

OUT_JSON="$STAGE_DIR/out/apps.json"
python3 - \
  "$OUT_JSON" "$EXISTING_JSON" "$SOURCE_URL" "${SOURCE_NAME:-Marco Private Source}" "${SOURCE_ID:-dev.redlander.sidestore.source}" \
  "$REDLANDER_IPA" "$REDLANDER_NOTES" "$TMUXLINK_IPA" "$TMUXLINK_NOTES" <<'PY'
import datetime as dt
import hashlib
import json
import os
import plistlib
import sys
import zipfile

(
    out_json, existing_json, source_url, source_name, source_id,
    redlander_ipa, redlander_notes, tmuxlink_ipa, tmuxlink_notes,
) = sys.argv[1:]

existing = {}
if os.path.exists(existing_json) and os.path.getsize(existing_json) > 0:
    try:
        parsed = json.loads(open(existing_json).read())
        for app in parsed.get("apps", []):
            existing[app["bundleIdentifier"]] = app
    except Exception:
        pass

def inspect_ipa(ipa_path):
    size = os.path.getsize(ipa_path)
    sha256 = hashlib.sha256(open(ipa_path, "rb").read()).hexdigest()
    with zipfile.ZipFile(ipa_path, "r") as zf:
        info_candidates = [
            n for n in zf.namelist()
            if n.startswith("Payload/") and n.endswith(".app/Info.plist") and n.count("/") == 2
        ]
        if not info_candidates:
            raise RuntimeError(f"No app Info.plist in {ipa_path}")
        info = plistlib.loads(zf.read(info_candidates[0]))
    return {
        "bundle_id": info["CFBundleIdentifier"],
        "version": str(info.get("CFBundleShortVersionString", "1.0.0")),
        "build": str(info.get("CFBundleVersion", "1")),
        "min_os": str(info.get("MinimumOSVersion", "16.0")),
        "local_net": str(info.get("NSLocalNetworkUsageDescription", "")),
        "filename": os.path.basename(ipa_path),
        "size": size,
        "sha256": sha256,
    }

today = dt.date.today().isoformat()

def build_app_entry(meta, app_cfg, notes):
    dl_url = f"{source_url}/{meta['filename']}"
    ver_desc = notes or app_cfg["default_notes"]
    new_ver = {
        "version": meta["version"],
        "buildVersion": meta["build"],
        "date": today,
        "localizedDescription": ver_desc,
        "downloadURL": dl_url,
        "size": meta["size"],
        "minOSVersion": meta["min_os"],
        "sha256": meta["sha256"],
    }
    prev_versions = []
    if meta["bundle_id"] in existing:
        for v in existing[meta["bundle_id"]].get("versions", []):
            if not (v.get("version") == meta["version"] and str(v.get("buildVersion", "")) == meta["build"]):
                prev_versions.append(v)
    versions = [new_ver] + prev_versions[:4]
    privacy = {}
    if meta["local_net"]:
        privacy["NSLocalNetworkUsageDescription"] = meta["local_net"]
    return {
        "name": app_cfg["name"],
        "bundleIdentifier": meta["bundle_id"],
        "developerName": "Marco",
        "subtitle": app_cfg["subtitle"],
        "localizedDescription": app_cfg["description"],
        "iconURL": f"{source_url}/{app_cfg['icon_filename']}",
        "tintColor": app_cfg["tint"],
        "beta": False,
        "version": meta["version"],
        "versionDate": today,
        "versionDescription": ver_desc,
        "downloadURL": dl_url,
        "size": meta["size"],
        "versions": versions,
        "appPermissions": {
            "entitlements": [],
            "privacy": privacy,
        },
    }

apps_by_id = dict(existing)

if redlander_ipa:
    meta = inspect_ipa(redlander_ipa)
    apps_by_id[meta["bundle_id"]] = build_app_entry(
        meta,
        {
            "name": "Redlander",
            "subtitle": "Remote AI coding agents (Codex, AGV, CodeBuddy)",
            "description": "End-to-end encrypted remote control for local Codex, Antigravity, and CodeBuddy agents over LAN and mTLS relay.",
            "icon_filename": "redlander-icon.png",
            "tint": "E14B32",
            "default_notes": f"Redlander {meta['version']} (Build {meta['build']}) for SideStore.",
        },
        redlander_notes,
    )

if tmuxlink_ipa:
    meta = inspect_ipa(tmuxlink_ipa)
    apps_by_id[meta["bundle_id"]] = build_app_entry(
        meta,
        {
            "name": "Tmux Link",
            "subtitle": "Remote tmux terminal over LAN and mTLS relay",
            "description": "Encrypted mobile tmux client connecting directly over LAN or through your private mTLS relay.",
            "icon_filename": "tmuxlink-icon.png",
            "tint": "2563EB",
            "default_notes": f"Tmux Link {meta['version']} (Build {meta['build']}) for SideStore.",
        },
        tmuxlink_notes,
    )

ordered = []
for bid in ("dev.redlander.mobile", "dev.tmuxlink.mobile"):
    if bid in apps_by_id:
        ordered.append(apps_by_id.pop(bid))
ordered.extend(apps_by_id.values())

source_doc = {
    "name": source_name,
    "identifier": source_id,
    "subtitle": "Self-hosted private builds for Redlander & Tmux Link",
    "sourceURL": f"{source_url}/apps.json",
    "iconURL": f"{source_url}/redlander-icon.png",
    "tintColor": "E14B32",
    "apps": ordered,
    "news": [],
}

with open(out_json, "w") as f:
    json.dump(source_doc, f, indent=2, ensure_ascii=False)
    f.write("\n")
PY

echo "==> Uploading artifacts to $SSH_HOST:$REMOTE_DIR ..."
UPLOAD_FILES=("$OUT_JSON")
[[ -n "$REDLANDER_IPA" ]] && UPLOAD_FILES+=("$REDLANDER_IPA")
[[ -n "$TMUXLINK_IPA" ]] && UPLOAD_FILES+=("$TMUXLINK_IPA")

if [[ -f "$REDLANDER_ICON" ]]; then
  cp "$REDLANDER_ICON" "$STAGE_DIR/out/redlander-icon.png"
  UPLOAD_FILES+=("$STAGE_DIR/out/redlander-icon.png")
fi
if [[ -n "$TMUXLINK_ICON" && -f "$TMUXLINK_ICON" ]]; then
  cp "$TMUXLINK_ICON" "$STAGE_DIR/out/tmuxlink-icon.png"
  UPLOAD_FILES+=("$STAGE_DIR/out/tmuxlink-icon.png")
fi

ssh "${SSH_OPTS[@]}" "$SSH_HOST" "sudo mkdir -p '$REMOTE_DIR' && sudo chown -R \$(id -un):\$(id -gn) '$REMOTE_DIR'"
scp "${SSH_OPTS[@]}" "${UPLOAD_FILES[@]}" "$SSH_HOST:$REMOTE_DIR/"
ssh "${SSH_OPTS[@]}" "$SSH_HOST" "chmod 0644 '$REMOTE_DIR'/*"

echo "==> Published SideStore Source:"
echo "    Source URL: ${SOURCE_URL}/apps.json"
