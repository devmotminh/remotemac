#!/usr/bin/env bash
# Builds RemoteMac in release mode and assembles an ad-hoc signed out/RemoteMac.app.
#
#   scripts/build-app.sh
#
# Environment:
#   FREERDP_PREFIX  static FreeRDP install (default: <repo>/third_party/freerdp, built by scripts/build-freerdp.sh)
#   OPENSSL_ROOT    OpenSSL 3 prefix used by Package.swift (default: third_party/openssl, built by scripts/build-freerdp.sh)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export FREERDP_PREFIX="${FREERDP_PREFIX:-$ROOT/third_party/freerdp}"
OPENSSL_ROOT="${OPENSSL_ROOT:-$ROOT/third_party/openssl}"
APP="$ROOT/out/RemoteMac.app"
CONTENTS="$APP/Contents"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/remotemac-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

die() { echo "error: $*" >&2; exit 1; }

[[ -d "$FREERDP_PREFIX/lib" ]] || die "FreeRDP not found at $FREERDP_PREFIX (run scripts/build-freerdp.sh or set FREERDP_PREFIX)"
for tool in swift codesign iconutil install_name_tool otool plutil; do
  command -v "$tool" >/dev/null || die "missing tool: $tool"
done

echo "==> swift build -c release"
cd "$ROOT"
swift build -c release --product RemoteMac
BIN_DIR="$(swift build -c release --show-bin-path)"
[[ -x "$BIN_DIR/RemoteMac" ]] || die "release binary not found in $BIN_DIR"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$BIN_DIR/RemoteMac" "$CONTENTS/MacOS/RemoteMac"

BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
sed "s/__BUILD_NUMBER__/$BUILD_NUMBER/" "$ROOT/Resources/Info.plist" > "$CONTENTS/Info.plist"
plutil -lint "$CONTENTS/Info.plist" >/dev/null
printf 'APPL????' > "$CONTENTS/PkgInfo"

echo "==> app icon"
swift "$ROOT/Resources/make-icon.swift" "$WORK/AppIcon.iconset"
iconutil -c icns -o "$CONTENTS/Resources/AppIcon.icns" "$WORK/AppIcon.iconset"

# OpenSSL and FreeRDP are linked statically, so the binary must link only system libraries.
echo "==> checking linked libraries"
if otool -L "$CONTENTS/MacOS/RemoteMac" | tail -n +2 | awk '{print $1}' | grep -v -E '^(/System/|/usr/lib/)'; then
  die "the binary links a non-system library; rebuild FreeRDP/OpenSSL with scripts/build-freerdp.sh"
fi

echo "==> licences"
mkdir -p "$CONTENTS/Resources/Licenses"
copy_licence() {
  local src="$1" dest="$2"
  if [[ -f "$src" ]]; then cp "$src" "$CONTENTS/Resources/Licenses/$dest"; else echo "warning: licence not found: $src" >&2; fi
}
copy_licence "$(dirname "$FREERDP_PREFIX")/FreeRDP-src/LICENSE" "FreeRDP-LICENSE.txt"
copy_licence "$OPENSSL_ROOT/LICENSE.txt" "OpenSSL-LICENSE.txt"

# Keychain items are bound to the signing team: with a team ID (an Apple Development or
# Developer ID certificate) every build reads the saved passwords without asking. Without one,
# macOS binds them to the build's hash and asks again after each rebuild. The first Apple
# Development identity is used unless CODESIGN_IDENTITY names another.
DEFAULT_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)"
IDENTITY="${CODESIGN_IDENTITY:-${DEFAULT_IDENTITY:-RemoteMac Local Signing}}"
if security find-identity -p codesigning 2>/dev/null | grep -qF "\"$IDENTITY\""; then
  echo "==> signing with \"$IDENTITY\""
  codesign --force --deep --sign "$IDENTITY" "$APP"
else
  echo "==> ad-hoc signing (no \"$IDENTITY\" identity; see docs/architecture.md)"
  codesign --force --deep --sign - "$APP"
fi
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> done: $APP"
