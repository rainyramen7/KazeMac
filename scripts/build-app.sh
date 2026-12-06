#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-1.1.1}"
APP_DIR="$ROOT_DIR/KazeMac.app"
BUILD_TMP="$(mktemp -d /tmp/kazemac-build.XXXXXX)"
trap 'rm -rf "$BUILD_TMP"' EXIT

echo "Building KazeMac (release)..."
cd "$ROOT_DIR"

VFS_ARGS=()
CLT_SWIFT_INC="/Library/Developer/CommandLineTools/usr/include/swift"
if [[ -f "$CLT_SWIFT_INC/module.modulemap" && -f "$CLT_SWIFT_INC/bridging.modulemap" ]]; then
  : > "$BUILD_TMP/empty.modulemap"
  cat > "$BUILD_TMP/vfs.yaml" <<YAML
version: 0
roots:
  - name: "$CLT_SWIFT_INC"
    type: directory
    contents:
      - name: "module.modulemap"
        type: file
        external-contents: "$BUILD_TMP/empty.modulemap"
YAML
  VFS_ARGS=(-vfsoverlay "$BUILD_TMP/vfs.yaml")
fi

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"

# Compile KazeCore static object + module
TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="/tmp/kaze-clang-cache" swiftc \
  "${VFS_ARGS[@]}" \
  -target "$TARGET" \
  -O \
  -whole-module-optimization \
  -parse-as-library \
  -module-name KazeCore \
  -emit-module \
  -emit-module-path "$BUILD_TMP/KazeCore.swiftmodule" \
  -emit-object \
  -o "$BUILD_TMP/KazeCore.o" \
  Sources/KazeCore/*.swift

# Compile & link self-contained KazeMac binary
TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="/tmp/kaze-clang-cache" swiftc \
  "${VFS_ARGS[@]}" \
  -target "$TARGET" \
  -O \
  -whole-module-optimization \
  -parse-as-library \
  -I "$BUILD_TMP" \
  "$BUILD_TMP/KazeCore.o" \
  Sources/KazeMac/*.swift \
  -framework Carbon \
  -framework Network \
  -framework AppKit \
  -framework CoreImage \
  -framework SwiftUI \
  -framework SystemConfiguration \
  -framework ServiceManagement \
  -o "$BUILD_TMP/KazeMac"

strip -x "$BUILD_TMP/KazeMac" || true

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BUILD_TMP/KazeMac" "$APP_DIR/Contents/MacOS/KazeMac"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>KazeMac</string>
  <key>CFBundleIdentifier</key>
  <string>com.kaze.mac</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Kaze</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSSupportsAutomaticTermination</key>
  <false/>
  <key>NSSupportsSuddenTermination</key>
  <false/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Kaze uses your local Wi-Fi network to exchange encrypted clipboard snippets and files directly with your paired Android phone.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_kaze._tcp</string>
  </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true

echo "Built $APP_DIR"
echo "Run with: open \"$APP_DIR\""
