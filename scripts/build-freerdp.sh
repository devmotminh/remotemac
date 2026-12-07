#!/usr/bin/env bash
# Builds OpenSSL and FreeRDP as static arm64 libraries for macOS 14+ for the RemoteMac app.
#
# Output (consumed by Package.swift):
#   third_party/openssl   OpenSSL headers + static libssl.a/libcrypto.a, built from source with
#                         -mmacosx-version-min=14.0 (Homebrew's OpenSSL targets the build host's macOS)
#   third_party/freerdp   FreeRDP headers + static libs, linked against that OpenSSL
#
# Environment (all optional):
#   OPENSSL_VERSION       OpenSSL release to build (default 3.5.10; OPENSSL_SHA256 must match it)
#   OPENSSL_SHA256        SHA-256 of openssl-$OPENSSL_VERSION.tar.gz
#   OPENSSL_PREFIX        OpenSSL install prefix (default third_party/openssl)
#   OPENSSL_REBUILD=1     rebuild OpenSSL even when OPENSSL_PREFIX already holds the static libs
#   FREERDP_TAG           FreeRDP tag to clone when FREERDP_SRC does not exist (default 3.34.1)
#   FREERDP_SRC           FreeRDP source tree (default third_party/FreeRDP-src)
#   FREERDP_BUILD         CMake build directory (default third_party/freerdp-cmake)
#   FREERDP_INSTALL_PREFIX FreeRDP install prefix (default third_party/freerdp)
set -euo pipefail

DEPLOYMENT_TARGET=14.0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

OPENSSL_VERSION="${OPENSSL_VERSION:-3.5.10}"
OPENSSL_SHA256="${OPENSSL_SHA256:-809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03}"
OPENSSL_PREFIX="${OPENSSL_PREFIX:-$ROOT/third_party/openssl}"

FREERDP_TAG="${FREERDP_TAG:-3.34.1}"
SRC="${FREERDP_SRC:-$ROOT/third_party/FreeRDP-src}"
BUILD="${FREERDP_BUILD:-$ROOT/third_party/freerdp-cmake}"
PREFIX="${FREERDP_INSTALL_PREFIX:-$ROOT/third_party/freerdp}"

die() { echo "error: $*" >&2; exit 1; }

# --- OpenSSL ------------------------------------------------------------------------------------

build_openssl() {
  local work tarball url
  work="$(mktemp -d "${TMPDIR:-/tmp}/remotemac-openssl.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" RETURN
  tarball="$work/openssl-$OPENSSL_VERSION.tar.gz"
  url="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"

  echo "==> downloading OpenSSL $OPENSSL_VERSION"
  curl -fsSL --retry 3 -o "$tarball" "$url"
  echo "$OPENSSL_SHA256  $tarball" | shasum -a 256 -c - >/dev/null || die "OpenSSL tarball checksum mismatch"
  tar -xzf "$tarball" -C "$work"

  echo "==> building OpenSSL $OPENSSL_VERSION (static, arm64, macOS $DEPLOYMENT_TARGET)"
  (
    cd "$work/openssl-$OPENSSL_VERSION"
    export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
    ./Configure darwin64-arm64-cc no-shared no-module no-tests no-docs no-apps \
      --prefix="$OPENSSL_PREFIX" --libdir=lib --openssldir=/var/empty/remotemac-openssl \
      "-mmacosx-version-min=$DEPLOYMENT_TARGET"
    make -j"$(sysctl -n hw.ncpu)" build_sw
    make install_sw
    cp LICENSE.txt "$OPENSSL_PREFIX/LICENSE.txt"
  )
}

# Every object in the static libraries must target macOS 14 or older, or the app would not load there.
check_minos() {
  local lib="$1" versions
  versions="$(otool -l "$lib" | awk '/LC_BUILD_VERSION/{b=1} b&&/minos/{print $2; b=0} /LC_VERSION_MIN_MACOSX/{v=1} v&&/version/{print $2; v=0}' | sort -u)"
  [[ -n "$versions" ]] || die "$lib has no deployment target"
  for v in $versions; do
    [[ "$(printf '%s\n%s\n' "$v" "$DEPLOYMENT_TARGET" | sort -V | tail -n 1)" == "$DEPLOYMENT_TARGET" ]] \
      || die "$lib contains objects for macOS $v (newer than $DEPLOYMENT_TARGET)"
  done
}

installed_openssl_version() {
  sed -n 's/^# *define OPENSSL_VERSION_STR "\(.*\)"/\1/p' "$OPENSSL_PREFIX/include/openssl/opensslv.h" 2>/dev/null
}
if [[ "${OPENSSL_REBUILD:-0}" == 1 || ! -f "$OPENSSL_PREFIX/lib/libssl.a" || ! -f "$OPENSSL_PREFIX/lib/libcrypto.a" ]]; then
  build_openssl
elif [[ "$(installed_openssl_version)" != "$OPENSSL_VERSION" ]]; then
  echo "==> $OPENSSL_PREFIX holds OpenSSL '$(installed_openssl_version)', expected $OPENSSL_VERSION: rebuilding"
  build_openssl
fi
[[ "$(installed_openssl_version)" == "$OPENSSL_VERSION" ]] || die "OpenSSL in $OPENSSL_PREFIX is not $OPENSSL_VERSION"
check_minos "$OPENSSL_PREFIX/lib/libssl.a"
check_minos "$OPENSSL_PREFIX/lib/libcrypto.a"
# Package.swift links -lssl -lcrypto from this prefix: a dylib there would win over the static library.
if compgen -G "$OPENSSL_PREFIX/lib/*.dylib" >/dev/null; then die "$OPENSSL_PREFIX/lib must hold static libraries only"; fi
echo "OpenSSL $OPENSSL_VERSION ready in $OPENSSL_PREFIX"

# --- FreeRDP ------------------------------------------------------------------------------------

if [[ ! -d "$SRC" ]]; then
  git clone --depth 1 --branch "$FREERDP_TAG" https://github.com/FreeRDP/FreeRDP.git "$SRC"
fi

cmake -S "$SRC" -B "$BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
  -DBUILD_SHARED_LIBS=OFF \
  -DBUILTIN_CHANNELS=ON \
  -DWITH_CLIENT_COMMON=ON \
  -DWITH_CLIENT=ON \
  -DWITH_CLIENT_SDL=OFF \
  -DWITH_CLIENT_MAC=OFF \
  -DWITH_SAMPLE=ON \
  -DWITH_SERVER=OFF \
  -DWITH_SERVER_CHANNELS=OFF \
  -DWITH_SHADOW=OFF \
  -DWITH_PROXY=OFF \
  -DWITH_X11=OFF \
  -DWITH_WAYLAND=OFF \
  -DWITH_MANPAGES=OFF \
  -DWITH_FFMPEG=OFF \
  -DWITH_SWSCALE=OFF \
  -DWITH_APPLE_VIDEOTOOLBOX=ON \
  -DWITH_MACAUDIO=ON \
  -DWITH_RDPEUDP=ON \
  -DWITH_CUPS=OFF \
  -DWITH_FUSE=OFF \
  -DWITH_PCSC=OFF \
  -DWITH_KRB5=OFF \
  -DWITH_AAD=OFF \
  -DWITH_WEBVIEW=OFF \
  -DWITH_OPUS=OFF \
  -DWITH_JSON_DISABLED=ON \
  -DWITH_CCACHE=OFF \
  -DWITH_CLANG_FORMAT=OFF \
  -DCHANNEL_URBDRC=OFF \
  -DOPENSSL_ROOT_DIR="$OPENSSL_PREFIX" \
  -DOPENSSL_USE_STATIC_LIBS=ON \
  -DOPENSSL_INCLUDE_DIR="$OPENSSL_PREFIX/include" \
  -DOPENSSL_SSL_LIBRARY="$OPENSSL_PREFIX/lib/libssl.a" \
  -DOPENSSL_CRYPTO_LIBRARY="$OPENSSL_PREFIX/lib/libcrypto.a"
# The OPENSSL_* paths are given explicitly: FindOpenSSL caches what it found, so an existing build
# directory would otherwise keep using a previously found OpenSSL (e.g. Homebrew's).

cmake --build "$BUILD"
cmake --install "$BUILD"
# FreeRDP's Release objects are LLVM bitcode (LTO) and carry no deployment target to check here:
# verify the linked app binary instead (vtool -show-build).
echo "FreeRDP $FREERDP_TAG installed to $PREFIX"
