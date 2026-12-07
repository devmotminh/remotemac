#!/usr/bin/env bash
# Runs every E2E subcommand in sequence. The GUI steps need an unlocked Mac that nobody else is
# using; each step writes its own report even when an earlier one failed.
# Every step that connects asks the operator to type "idle" first (see the step scripts).
# Usage: scripts/e2e-all.sh
set -uo pipefail
DIR="$(dirname "$0")"
status=0
run() {
  echo "== e2e $*" >&2
  "$DIR/e2e-$1.sh" "${@:2}" || status=1
}
run selftest
run hidden
run telex
run clipboard
run latency
run load --app
exit $status
