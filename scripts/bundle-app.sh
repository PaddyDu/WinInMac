#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
APP_OUT="$BUILD_DIR/WinInMac.app"
DMG_OUT="$BUILD_DIR/WinInMac-arm64.dmg"

cd "$ROOT_DIR"

echo "==> Generating Xcode project..."
xcodegen generate

echo "==> Building Release (arm64)..."
rm -rf "$APP_OUT" "$DMG_OUT"
xcodebuild \
  -project WinInMac.xcodeproj \
  -scheme WinInMac \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$DERIVED_DATA" \
  build

BUILT_APP="$DERIVED_DATA/Build/Products/Release/WinInMac.app"
if [[ ! -d "$BUILT_APP" ]]; then
  echo "Error: Built app not found at $BUILT_APP" >&2
  exit 1
fi

mkdir -p "$BUILD_DIR"
cp -R "$BUILT_APP" "$APP_OUT"

FRAMEWORKS_DIR="$APP_OUT/Contents/Frameworks"
mkdir -p "$FRAMEWORKS_DIR"
BIN_PATH="$APP_OUT/Contents/MacOS/WinInMac"

echo "==> Bundling Homebrew dylibs into Contents/Frameworks..."
resolve_and_copy_deps() {
  local target="$1"
  local deps
  deps=$(otool -L "$target" | tail -n +2 | awk '{print $1}' | grep -E '^/opt/homebrew/' || true)
  for dep in $deps; do
    local base
    base="$(basename "$dep")"
    local dest="$FRAMEWORKS_DIR/$base"
    if [[ ! -f "$dest" ]]; then
      cp -L "$dep" "$dest"
      chmod 755 "$dest"
      install_name_tool -id "@rpath/$base" "$dest"
      resolve_and_copy_deps "$dest"
    fi
  done
}

resolve_and_copy_deps "$BIN_PATH"

rewrite_refs() {
  local target="$1"
  local deps
  deps=$(otool -L "$target" | tail -n +2 | awk '{print $1}' | grep -E '^/opt/homebrew/' || true)
  for dep in $deps; do
    local base
    base="$(basename "$dep")"
    install_name_tool -change "$dep" "@rpath/$base" "$target"
  done
}

rewrite_refs "$BIN_PATH"
install_name_tool -delete_rpath "/opt/homebrew/opt/freerdp/lib" "$BIN_PATH" 2>/dev/null || true
for lib in "$FRAMEWORKS_DIR"/*.dylib; do
  [[ -e "$lib" ]] || continue
  rewrite_refs "$lib"
done

echo "==> Ad-hoc code signing bundled app..."
codesign --force --deep --sign - "$APP_OUT"
codesign --verify --deep --strict "$APP_OUT"

echo "==> Creating DMG..."
DMG_STAGING="$BUILD_DIR/dmg-staging"
rm -rf "$DMG_STAGING"
mkdir -p "$DMG_STAGING"
cp -R "$APP_OUT" "$DMG_STAGING/WinInMac.app"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create -volname "WinInMac" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_OUT"
rm -rf "$DMG_STAGING"

echo "==> Done:"
echo "  App: $APP_OUT"
echo "  DMG: $DMG_OUT"
