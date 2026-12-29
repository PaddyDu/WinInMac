#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
DEPS_PREFIX="$BUILD_DIR/deps/prefix"
DEPS_LIB="$DEPS_PREFIX/lib"
APP_OUT="$BUILD_DIR/WinInMac.app"
DMG_OUT="$BUILD_DIR/WinInMac-arm64.dmg"
DEPLOYMENT_TARGET="14.0"

cd "$ROOT_DIR"

echo "==> Ensuring self-contained macOS ${DEPLOYMENT_TARGET}+ dependencies..."
bash "$ROOT_DIR/scripts/build-deps.sh"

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
PROXY_PATH="$APP_OUT/Contents/Helpers/WinInMacAppProxy"

echo "==> Bundling self-contained dylibs from $DEPS_LIB into Contents/Frameworks..."
resolve_dep_path() {
  local dep="$1"
  local base
  base="$(basename "$dep")"
  if [[ "$dep" == /opt/homebrew/* || "$dep" == /usr/local/* ]]; then
    echo "Error: forbidden external dependency '$dep' (must come from $DEPS_LIB)" >&2
    exit 1
  elif [[ "$dep" == @rpath/* ]]; then
    if [[ -f "$DEPS_LIB/$base" ]]; then
      echo "$DEPS_LIB/$base"
    else
      echo "Error: could not resolve '$dep' in $DEPS_LIB" >&2
      exit 1
    fi
  elif [[ "$dep" == "$DEPS_LIB"/* ]]; then
    if [[ -f "$dep" ]]; then
      echo "$dep"
    else
      echo "Error: missing dependency '$dep'" >&2
      exit 1
    fi
  else
    echo "Error: unexpected non-system dependency '$dep'" >&2
    exit 1
  fi
}

resolve_and_copy_deps() {
  local target="$1"
  local dep
  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    case "$dep" in
      /System/*|/usr/lib/*) continue ;;
    esac
    local base
    base="$(basename "$dep")"
    local dest="$FRAMEWORKS_DIR/$base"
    if [[ ! -f "$dest" ]]; then
      local src
      src="$(resolve_dep_path "$dep")"
      cp -L "$src" "$dest"
      chmod 755 "$dest"
      install_name_tool -id "@rpath/$base" "$dest"
      resolve_and_copy_deps "$dest"
    fi
  done < <(otool -L "$target" | tail -n +2 | sed -E 's/^[[:space:]]+//; s/ \(compatibility version.*$//')
}

resolve_and_copy_deps "$BIN_PATH"

rewrite_refs() {
  local target="$1"
  local dep
  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    case "$dep" in
      /System/*|/usr/lib/*) continue ;;
    esac
    local base
    base="$(basename "$dep")"
    local desired="@rpath/$base"
    if [[ "$dep" != "$desired" ]]; then
      install_name_tool -change "$dep" "$desired" "$target"
    fi
  done < <(otool -L "$target" | tail -n +2 | sed -E 's/^[[:space:]]+//; s/ \(compatibility version.*$//')
}

rewrite_refs "$BIN_PATH"
install_name_tool -delete_rpath "$DEPS_LIB" "$BIN_PATH" 2>/dev/null || true
install_name_tool -delete_rpath "/opt/homebrew/opt/freerdp/lib" "$BIN_PATH" 2>/dev/null || true

for lib in "$FRAMEWORKS_DIR"/*.dylib; do
  [[ -e "$lib" ]] || continue
  rewrite_refs "$lib"
  install_name_tool -delete_rpath "@loader_path/../lib" "$lib" 2>/dev/null || true
  install_name_tool -delete_rpath "$DEPS_LIB" "$lib" 2>/dev/null || true
  install_name_tool -delete_rpath "/opt/homebrew/opt/freerdp/lib" "$lib" 2>/dev/null || true
done

echo "==> Ad-hoc code signing bundled app (inside-out)..."
for lib in "$FRAMEWORKS_DIR"/*.dylib; do
  [[ -e "$lib" ]] || continue
  codesign --force --sign - "$lib"
done
codesign --force --sign - -i io.github.wininmac.app-proxy "$PROXY_PATH"
codesign --force --sign - "$APP_OUT"
codesign --verify --deep --strict "$APP_OUT"

echo "==> Running release compatibility audit..."
TARGETS=("$BIN_PATH" "$PROXY_PATH")
for lib in "$FRAMEWORKS_DIR"/*.dylib; do
  [[ -e "$lib" ]] || continue
  TARGETS+=("$lib")
done

target_major="${DEPLOYMENT_TARGET%%.*}"
if [[ "$DEPLOYMENT_TARGET" == *.* ]]; then
  target_minor="${DEPLOYMENT_TARGET#*.}"
  target_minor="${target_minor%%.*}"
else
  target_minor="0"
fi

for target in "${TARGETS[@]}"; do
  name="$(basename "$target")"

  minos="$(vtool -show-build "$target" | awk '/minos/{print $2; exit}')"
  if [[ -z "$minos" ]]; then
    echo "Error: failed to read minos for $name" >&2
    exit 1
  fi
  major="${minos%%.*}"
  if [[ "$minos" == *.* ]]; then
    minor="${minos#*.}"
    minor="${minor%%.*}"
  else
    minor="0"
  fi
  if (( major > target_major || (major == target_major && minor > target_minor) )); then
    echo "Error: $name has minos $minos (> $DEPLOYMENT_TARGET)" >&2
    exit 1
  fi

  if otool -L "$target" | tail -n +2 | sed -E 's/^[[:space:]]+//; s/ \(compatibility version.*$//' | grep -qE '(/opt/homebrew/|/usr/local/)' || \
     otool -L "$target" | tail -n +2 | sed -E 's/^[[:space:]]+//; s/ \(compatibility version.*$//' | grep -qF "$ROOT_DIR"; then
    echo "Error: $name contains forbidden library reference:" >&2
    otool -L "$target" >&2
    exit 1
  fi

  while IFS= read -r dep; do
    [[ -z "$dep" ]] && continue
    case "$dep" in
      /System/*|/usr/lib/*) ;;
      @rpath/*)
        dep_base="${dep#@rpath/}"
        if [[ ! -f "$FRAMEWORKS_DIR/$dep_base" ]]; then
          echo "Error: $name references missing bundled dylib '$dep'" >&2
          exit 1
        fi
        ;;
      *)
        echo "Error: $name has unexpected non-system dependency '$dep'" >&2
        exit 1
        ;;
    esac
  done < <(otool -L "$target" | tail -n +2 | sed -E 's/^[[:space:]]+//; s/ \(compatibility version.*$//')

  if otool -l "$target" | grep -A2 'cmd LC_RPATH' | grep -qE '(/opt/homebrew/|/usr/local/)' || \
     otool -l "$target" | grep -A2 'cmd LC_RPATH' | grep -qF "$ROOT_DIR"; then
    echo "Error: $name retains build-time LC_RPATH:" >&2
    otool -l "$target" | grep -A2 'cmd LC_RPATH' >&2
    exit 1
  fi

  if nm -u -m "$target" | grep -E '\b_(pipe2|dup3)\b' >/dev/null; then
    echo "Error: $name references forbidden macOS 27+ symbol (_pipe2/_dup3)" >&2
    exit 1
  fi
done

if ! otool -l "$BIN_PATH" | grep -A2 'cmd LC_RPATH' | grep -q '@executable_path/../Frameworks'; then
  echo "Error: $BIN_PATH is missing @executable_path/../Frameworks rpath" >&2
  exit 1
fi

SEEN_UUID_FILE="$(mktemp)"
trap 'rm -f "$SEEN_UUID_FILE"' EXIT
for lib in "$FRAMEWORKS_DIR"/*.dylib; do
  [[ -e "$lib" ]] || continue
  lib_name="$(basename "$lib")"
  lib_uuid="$(otool -l "$lib" | awk '/cmd LC_UUID/{found=1; next} found && /uuid/{print $2; exit}')"
  if [[ -n "$lib_uuid" ]]; then
    if existing="$(awk -v u="$lib_uuid" '$1 == u {print $2; exit}' "$SEEN_UUID_FILE")" && [[ -n "$existing" ]]; then
      echo "Error: duplicate bundled dylib UUID $lib_uuid ($existing and $lib_name)" >&2
      exit 1
    fi
    printf '%s %s\n' "$lib_uuid" "$lib_name" >> "$SEEN_UUID_FILE"
  fi
done
rm -f "$SEEN_UUID_FILE"
trap - EXIT

while IFS= read -r res_file; do
  if file -b "$res_file" | grep -q "Mach-O"; then
    echo "Error: unexpected Mach-O binary in Contents/Resources: $res_file" >&2
    exit 1
  fi
done < <(find "$APP_OUT/Contents/Resources" -type f)

echo "==> Creating DMG..."
DMG_STAGING="$BUILD_DIR/dmg-staging"
rm -rf "$DMG_STAGING"
mkdir -p "$DMG_STAGING"
cp -R "$APP_OUT" "$DMG_STAGING/WinInMac.app"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create -volname "WinInMac" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_OUT"
rm -rf "$DMG_STAGING"

echo "==> Bundled Frameworks:"
ls -lh "$FRAMEWORKS_DIR"
echo "==> Done:"
echo "  App: $APP_OUT"
echo "  DMG: $DMG_OUT ($(du -h "$DMG_OUT" | awk '{print $1}'))"
