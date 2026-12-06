#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-1.1.1}"
ARCH="$(uname -m)"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
STAGING_DIR="$(mktemp -d /tmp/kazemac-dmg.XXXXXX)"
trap 'rm -rf "$STAGING_DIR"' EXIT

cd "$ROOT_DIR"
./scripts/build-app.sh "$VERSION"

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

ZIP_NAME="KazeMac-v${VERSION}-${ARCH}.zip"
DMG_NAME="KazeMac-v${VERSION}-${ARCH}.dmg"

echo "Creating $ZIP_NAME..."
ditto -c -k --sequesterRsrc --keepParent "$ROOT_DIR/KazeMac.app" "$DIST_DIR/$ZIP_NAME"

echo "Creating $DMG_NAME..."
cp -R "$ROOT_DIR/KazeMac.app" "$STAGING_DIR/KazeMac.app"
ln -s /Applications "$STAGING_DIR/Applications"
hdiutil create \
  -volname "KazeMac v${VERSION}" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DIST_DIR/$DMG_NAME" >/dev/null

(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt)

echo "Release artifacts ready in $DIST_DIR:"
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS.txt"
