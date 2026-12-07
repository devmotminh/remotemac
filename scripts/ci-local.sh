#!/usr/bin/env bash
# Local CI gate: builds and tests a clean checkout of a commit, bundles the app,
# and scans the tree for values from the local test-host config.
# Usage: scripts/ci-local.sh [commit]   (default: HEAD)
# Never connects to a remote host: the live integration test is skipped.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHA="$(git -C "$ROOT" rev-parse "${1:-HEAD}")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/remotemac-ci.XXXXXX")"
trap 'git -C "$ROOT" worktree remove --force "$WORK/src" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

export FREERDP_PREFIX="${FREERDP_PREFIX:-$ROOT/third_party/freerdp}"
export OPENSSL_ROOT="${OPENSSL_ROOT:-$ROOT/third_party/openssl}"
[[ -d "$FREERDP_PREFIX/lib" && -d "$OPENSSL_ROOT/lib" ]] || { echo "Run scripts/build-freerdp.sh first." >&2; exit 1; }

step() { printf '\n== %s\n' "$1"; }

git -C "$ROOT" worktree add --detach "$WORK/src" "$SHA" >/dev/null
cd "$WORK/src"

step "build"
swift build

step "unit tests (live integration test skipped)"
swift test --skip LiveSessionIntegrationTests

step "E2E harness self-test (offline)"
"$(swift build --show-bin-path)/RemoteMacE2E" selftest

step "app bundle + signature"
scripts/build-app.sh >/dev/null
codesign --verify --deep --strict out/RemoteMac.app
vtool -show-build out/RemoteMac.app/Contents/MacOS/RemoteMac | grep -q "minos 14.0"
if otool -L out/RemoteMac.app/Contents/MacOS/RemoteMac | tail -n +2 | grep -v -E '^\s*(/System/|/usr/lib/)'; then
  echo "App links non-system libraries" >&2; exit 1
fi

step "secret scan"
# Compares tracked files against values from local machine configs, printing only counts.
python3 -I - "$WORK/src" <<'EOF'
import json, os, re, subprocess, sys
src = sys.argv[1]
values = set()
cfg = os.path.expanduser("~/.config/remotemac/test-host.json")
if os.path.exists(cfg):
    c = json.load(open(cfg))
    values |= {str(c.get("host", "")), str(c.get("username", ""))}
    xml = c.get("loadTestSource")
    if xml and os.path.exists(xml):
        t = open(xml, encoding="utf-8", errors="ignore").read()
        values |= set(re.findall(r'(?:Hostname|Username)="([^"]+)"', t))
# Built-in Windows account names are not private.
generic = {"administrator", "admin", "guest", "user", "defaultaccount"}
values = {v for v in values if len(v) >= 6 and v.lower() not in generic}
files = subprocess.run(["git", "-C", src, "ls-files"], capture_output=True, text=True, check=True).stdout.split()
hits = 0
for f in files:
    try:
        data = open(os.path.join(src, f), encoding="utf-8", errors="ignore").read()
    except (IsADirectoryError, FileNotFoundError):
        continue
    hits += sum(1 for v in values if v in data)
images = [f for f in files if f.lower().endswith((".png", ".jpg", ".jpeg"))]
print(f"checked {len(values)} private values across {len(files)} files: {hits} hits; {len(images)} committed images")
sys.exit(1 if hits else 0)
EOF

step "PASS $SHA"
