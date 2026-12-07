#!/usr/bin/env bash
# Unit checks of the harness's pure logic (no network, no GUI).
# Usage: scripts/e2e-selftest.sh
source "$(dirname "$0")/e2e-common.sh"
e2e_run selftest "$@"
