#!/usr/bin/env bash
# Shared by scripts/e2e-*.sh: builds the RemoteMacE2E harness (release) and runs one subcommand.
# Reports go to plans/reports/e2e/ (JSON + Markdown, no hosts, user names or passwords).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ -z "${FREERDP_PREFIX:-}" ]]; then
  if [[ -d "$ROOT/third_party/freerdp" ]]; then
    FREERDP_PREFIX="$ROOT/third_party/freerdp"
  else
    # Worktrees share the primary checkout's FreeRDP build.
    FREERDP_PREFIX="$(git -C "$ROOT" worktree list --porcelain | awk '/^worktree /{print $2; exit}')/third_party/freerdp"
  fi
fi
if [[ ! -d "$FREERDP_PREFIX/lib" ]]; then
  echo "FreeRDP is not built at $FREERDP_PREFIX; run scripts/build-freerdp.sh" >&2
  exit 1
fi
export FREERDP_PREFIX

gate() {
  if command -v ak >/dev/null 2>&1; then ak host gate -- "$@"; else "$@"; fi
}

e2e_run() {
  gate swift build -c release --product RemoteMacE2E >&2
  exec "$ROOT/.build/release/RemoteMacE2E" "$@"
}
