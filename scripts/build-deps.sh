#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEPS_DIR="$ROOT_DIR/build/deps"
SRC_DIR="$DEPS_DIR/src"
WORK_DIR="$DEPS_DIR/work"
PREFIX="$DEPS_DIR/prefix"
STAMP_FILE="$PREFIX/.build-stamp"

DEPLOYMENT_TARGET="14.0"
ARCH="arm64"

OPENSSL_VERSION="3.5.10"
OPENSSL_SHA256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"

FREERDP_VERSION="3.34.1"
FREERDP_SHA256="05a471d343984f5d0d0d6f7b568976100b63eb2b3ae23b9ff377f01a779e75be"
FREERDP_URL="https://github.com/FreeRDP/FreeRDP/archive/refs/tags/${FREERDP_VERSION}.tar.gz"

CLEAN=0
for arg in "$@"; do
  case "$arg" in
    --clean) CLEAN=1 ;;
    *)
      echo "Unknown argument: $arg" >&2
      echo "Usage: $0 [--clean]" >&2
      exit 1
      ;;
  esac
done

if [[ "$CLEAN" -eq 1 ]]; then
  echo "==> Cleaning $WORK_DIR and $PREFIX..."
  rm -rf "$WORK_DIR" "$PREFIX"
fi

# Bump CONFIG_REV whenever build flags or enabled features change.
CONFIG_REV="r4-videotoolbox-macaudio-no-ffmpeg-internal-md4-rc4-sysssl"
EXPECTED_STAMP="openssl=${OPENSSL_VERSION};freerdp=${FREERDP_VERSION};arch=${ARCH};minos=${DEPLOYMENT_TARGET};cfg=${CONFIG_REV}"

if [[ -f "$STAMP_FILE" ]] && [[ "$(cat "$STAMP_FILE")" == "$EXPECTED_STAMP" ]]; then
  echo "==> Self-contained dependencies already up to date ($PREFIX)"
  exit 0
fi

for tool in curl shasum tar make perl cmake ninja xcrun; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Error: required tool '$tool' not found in PATH." >&2
    exit 1
  fi
done

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
if [[ ! -d "$SDKROOT" ]]; then
  echo "Error: macOS SDK not found at '$SDKROOT'" >&2
  exit 1
fi

export SDKROOT
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
export PKG_CONFIG_PATH=""
unset CMAKE_PREFIX_PATH || true

JOBS="$(sysctl -n hw.ncpu)"

mkdir -p "$SRC_DIR" "$WORK_DIR" "$PREFIX"

download_and_verify() {
  local name="$1"
  local url="$2"
  local expected_sha="$3"
  local dest="$4"

  if [[ -f "$dest" ]]; then
    local actual_sha
    actual_sha="$(shasum -a 256 "$dest" | awk '{print $1}')"
    if [[ "$actual_sha" == "$expected_sha" ]]; then
      echo "==> Using cached $name tarball"
      return 0
    fi
    echo "==> Cached $name tarball checksum mismatch; re-downloading..."
    rm -f "$dest"
  fi

  echo "==> Downloading $name from $url..."
  curl -fL --retry 3 --retry-delay 2 -o "${dest}.tmp" "$url"
  local actual_sha
  actual_sha="$(shasum -a 256 "${dest}.tmp" | awk '{print $1}')"
  if [[ "$actual_sha" != "$expected_sha" ]]; then
    rm -f "${dest}.tmp"
    echo "Error: SHA256 mismatch for $name (expected $expected_sha, got $actual_sha)" >&2
    exit 1
  fi
  mv "${dest}.tmp" "$dest"
}

OPENSSL_TARBALL="$SRC_DIR/openssl-${OPENSSL_VERSION}.tar.gz"
FREERDP_TARBALL="$SRC_DIR/freerdp-${FREERDP_VERSION}.tar.gz"

download_and_verify "OpenSSL ${OPENSSL_VERSION}" "$OPENSSL_URL" "$OPENSSL_SHA256" "$OPENSSL_TARBALL"
download_and_verify "FreeRDP ${FREERDP_VERSION}" "$FREERDP_URL" "$FREERDP_SHA256" "$FREERDP_TARBALL"

# Reset prefix and work dirs for a clean deterministic build
rm -rf "$WORK_DIR" "$PREFIX"
mkdir -p "$WORK_DIR" "$PREFIX"

echo "==> Building OpenSSL ${OPENSSL_VERSION} (${ARCH}, macOS ${DEPLOYMENT_TARGET}+)..."
tar -xzf "$OPENSSL_TARBALL" -C "$WORK_DIR"
OPENSSL_SRC="$WORK_DIR/openssl-${OPENSSL_VERSION}"
(
  cd "$OPENSSL_SRC"
  ./Configure darwin64-arm64-cc \
    shared \
    no-tests \
    no-docs \
    no-apps \
    no-module \
    no-engine \
    --prefix="$PREFIX" \
    --openssldir=/etc/ssl \
    --libdir=lib \
    CFLAGS="-mmacosx-version-min=${DEPLOYMENT_TARGET} -isysroot ${SDKROOT} -Werror=unguarded-availability-new" \
    LDFLAGS="-mmacosx-version-min=${DEPLOYMENT_TARGET} -isysroot ${SDKROOT} -Wl,-no_weak_imports"
  make -j"$JOBS" ENGINESDIR=/etc/ssl/engines-3 MODULESDIR=/etc/ssl/ossl-modules
  make install_dev ENGINESDIR=/etc/ssl/engines-3 MODULESDIR=/etc/ssl/ossl-modules
)

echo "==> Building FreeRDP ${FREERDP_VERSION} (${ARCH}, macOS ${DEPLOYMENT_TARGET}+)..."
tar -xzf "$FREERDP_TARBALL" -C "$WORK_DIR"
FREERDP_SRC="$WORK_DIR/FreeRDP-${FREERDP_VERSION}"
FREERDP_BUILD="$WORK_DIR/freerdp-build"

cmake -S "$FREERDP_SRC" -B "$FREERDP_BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=ON \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_INSTALL_LIBDIR=lib \
  -DCMAKE_INSTALL_NAME_DIR="@rpath" \
  -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
  -DCMAKE_OSX_SYSROOT="$SDKROOT" \
  -DCMAKE_PREFIX_PATH="$PREFIX" \
  -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
  -DOPENSSL_ROOT_DIR="$PREFIX" \
  -DCMAKE_C_FLAGS="-Werror=unguarded-availability-new" \
  -DCMAKE_CXX_FLAGS="-Werror=unguarded-availability-new" \
  -DCMAKE_REQUIRED_FLAGS="-Werror=unguarded-availability-new" \
  -DCMAKE_REQUIRED_LINK_OPTIONS="-Wl,-no_weak_imports" \
  -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-no_weak_imports" \
  -DWINPR_HAVE_PIPE2=OFF \
  -DWITH_CLIENT=ON \
  -DWITH_CLIENT_COMMON=ON \
  -DWITH_CLIENT_CHANNELS=ON \
  -DWITH_CHANNELS=ON \
  -DWITH_OPENSSL=ON \
  -DWITH_INTERNAL_MD4=ON \
  -DWITH_INTERNAL_RC4=ON \
  -DWITH_ZLIB=ON \
  -DWITH_NEON=ON \
  -DWITH_MACAUDIO=ON \
  -DWITH_GFX_H264=ON \
  -DWITH_APPLE_VIDEOTOOLBOX=ON \
  -DWITH_SERVER=OFF \
  -DWITH_SERVER_CHANNELS=OFF \
  -DWITH_SHADOW=OFF \
  -DWITH_PROXY=OFF \
  -DWITH_SAMPLE=OFF \
  -DWITH_CLIENT_SDL=OFF \
  -DWITH_CLIENT_MAC=OFF \
  -DWITH_X11=OFF \
  -DWITH_WAYLAND=OFF \
  -DWITH_FFMPEG=OFF \
  -DWITH_DSP_FFMPEG=OFF \
  -DWITH_VIDEO_FFMPEG=OFF \
  -DWITH_SWSCALE=OFF \
  -DWITH_CAIRO=OFF \
  -DWITH_CUPS=OFF \
  -DWITH_PCSC=OFF \
  -DWITH_PKCS11=OFF \
  -DWITH_FIDO2=OFF \
  -DWITH_WEBVIEW=OFF \
  -DWITH_AAD=OFF \
  -DWITH_WINPR_JSON=OFF \
  -DWITH_WINPR_TOOLS=OFF \
  -DWITH_URIPARSER=OFF \
  -DWITH_JPEG=OFF \
  -DWITH_LAME=OFF \
  -DWITH_FAAD2=OFF \
  -DWITH_FAAC=OFF \
  -DWITH_SOXR=OFF \
  -DWITH_GSM=OFF \
  -DWITH_OPUS=OFF \
  -DWITH_OPENH264=OFF \
  -DWITH_KRB5=OFF \
  -DWITH_KERBEROS_MIT=OFF \
  -DWITH_GSSAPI=OFF \
  -DWITH_LIBSYSTEMD=OFF \
  -DWITH_PULSE=OFF \
  -DWITH_ALSA=OFF \
  -DWITH_OSS=OFF \
  -DWITH_MANPAGES=OFF \
  -DWITH_VERBOSE_WINPR_ASSERT=OFF \
  -DCHANNEL_URBDRC=OFF \
  -DCHANNEL_PRINTER=OFF \
  -DCHANNEL_SMARTCARD=OFF \
  -DCHANNEL_TSMF=OFF \
  -DCHANNEL_RDPECAM=OFF \
  -DCHANNEL_RDPEWA=OFF

cmake --build "$FREERDP_BUILD" --parallel "$JOBS"
cmake --install "$FREERDP_BUILD"

echo "==> Verifying built dependency headers and dylibs..."
WINPR_CFG="$PREFIX/include/winpr3/winpr/config.h"
FREERDP_CFG="$PREFIX/include/freerdp3/freerdp/config.h"

if grep -Eq '^[[:space:]]*#define[[:space:]]+WINPR_HAVE_PIPE2\b' "$WINPR_CFG"; then
  echo "Error: WINPR_HAVE_PIPE2 is unexpectedly defined in $WINPR_CFG" >&2
  exit 1
fi

for macro in WITH_INTERNAL_MD4 WITH_INTERNAL_RC4; do
  if ! grep -Eq "^[[:space:]]*#define[[:space:]]+${macro}\b" "$WINPR_CFG"; then
    echo "Error: expected $macro to be defined in $WINPR_CFG" >&2
    exit 1
  fi
done

for macro in WITH_APPLE_VIDEOTOOLBOX WITH_GFX_H264 WITH_MACAUDIO; do
  if ! grep -Eq "^[[:space:]]*#define[[:space:]]+${macro}\b" "$FREERDP_CFG"; then
    echo "Error: expected $macro to be defined in $FREERDP_CFG" >&2
    exit 1
  fi
done

target_major="${DEPLOYMENT_TARGET%%.*}"
if [[ "$DEPLOYMENT_TARGET" == *.* ]]; then
  target_minor="${DEPLOYMENT_TARGET#*.}"
  target_minor="${target_minor%%.*}"
else
  target_minor="0"
fi

for lib in "$PREFIX/lib/"*.dylib; do
  [[ -e "$lib" && ! -L "$lib" ]] || continue
  minos="$(vtool -show-build "$lib" | awk '/minos/{print $2; exit}')"
  if [[ -z "$minos" ]]; then
    echo "Error: could not read minos for $lib" >&2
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
    echo "Error: $lib targets macOS $minos (> $DEPLOYMENT_TARGET)" >&2
    exit 1
  fi
  if otool -L "$lib" | grep -qE '/opt/homebrew/|/usr/local/'; then
    echo "Error: $lib links against Homebrew/local path" >&2
    otool -L "$lib" >&2
    exit 1
  fi
  if nm -u -m "$lib" | grep -E '\b_(pipe2|dup3)\b' >/dev/null; then
    echo "Error: $lib references forbidden newer-macOS symbol (_pipe2/_dup3)" >&2
    exit 1
  fi
done

CRYPTO_STRINGS="$(strings "$PREFIX/lib/libcrypto.3.dylib")"
if ! grep -qF 'OPENSSLDIR: "/etc/ssl"' <<<"$CRYPTO_STRINGS"; then
  echo "Error: libcrypto.3.dylib does not use /etc/ssl as OPENSSLDIR" >&2
  exit 1
fi
if grep -qF "$ROOT_DIR" <<<"$CRYPTO_STRINGS"; then
  echo "Error: libcrypto.3.dylib contains hardcoded build host path $ROOT_DIR" >&2
  exit 1
fi

echo "$EXPECTED_STAMP" > "$STAMP_FILE"
echo "==> Dependencies built and verified in $PREFIX"
