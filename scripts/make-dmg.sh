#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-1.0.0}"
APP_PATH="$ROOT_DIR/Bitrate Bouncer.app"
DMG_NAME="BitrateBouncer-v${VERSION}-arm64.dmg"
DMG_PATH="$ROOT_DIR/$DMG_NAME"
STAGING_DIR="/tmp/BitrateBouncer-dmg-staging"

if [[ ! -d "$APP_PATH" ]]; then
  "$ROOT_DIR/scripts/bundle-app.sh"
fi

rm -rf "$STAGING_DIR" "$DMG_PATH"
mkdir -p "$STAGING_DIR"

cp -R "$APP_PATH" "$STAGING_DIR/Bitrate Bouncer.app"
ln -s /Applications "$STAGING_DIR/Applications"

hdiutil create \
  -volname "Bitrate Bouncer" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

rm -rf "$STAGING_DIR"
echo "Created $DMG_PATH"
