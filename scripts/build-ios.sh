#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-device}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
IOS_DIR="$ROOT_DIR/ios"

if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

cd "$IOS_DIR"

if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate
fi

case "$MODE" in
  device)
    xcodebuild \
      -project Redlander.xcodeproj \
      -scheme Redlander \
      -configuration Release \
      -destination 'generic/platform=iOS' \
      -derivedDataPath "$IOS_DIR/DerivedData" \
      CODE_SIGNING_ALLOWED=NO \
      build
    echo "Built unsigned device app at: $IOS_DIR/DerivedData/Build/Products/Release-iphoneos/Redlander.app"
    ;;
  simulator)
    xcodebuild \
      -project Redlander.xcodeproj \
      -scheme Redlander \
      -configuration Debug \
      -destination 'generic/platform=iOS Simulator' \
      -derivedDataPath "$IOS_DIR/DerivedData" \
      CODE_SIGNING_ALLOWED=NO \
      build
    echo "Built simulator app at: $IOS_DIR/DerivedData/Build/Products/Debug-iphonesimulator/Redlander.app"
    ;;
  install)
    UDID="${2:-}"
    if [ -z "$UDID" ]; then
      echo "Usage: $0 install <DEVICE_UDID>" >&2
      echo "Available devices:"
      xcrun devicectl list devices
      exit 1
    fi
    xcodebuild \
      -project Redlander.xcodeproj \
      -scheme Redlander \
      -configuration Debug \
      -destination "platform=iOS,id=$UDID" \
      -derivedDataPath "$IOS_DIR/DerivedData" \
      -allowProvisioningUpdates \
      build
    APP_PATH="$IOS_DIR/DerivedData/Build/Products/Debug-iphoneos/Redlander.app"
    xcrun devicectl device install app --device "$UDID" "$APP_PATH"
    echo "Installed Redlander.app to device $UDID"
    ;;
  *)
    echo "Usage: $0 [device|simulator|install <UDID>]" >&2
    exit 1
    ;;
esac
