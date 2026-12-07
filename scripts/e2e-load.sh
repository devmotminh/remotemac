#!/usr/bin/env bash
# SAFETY: before any RDP connection the harness asks on the terminal for the word "idle", confirming
# that no unattended automation runs on the target machines and nobody uses them; anything else aborts.
# Connecting takes over the logged-in session of that account and disconnecting leaves it disconnected.
# 10-session load test: the test VPS plus 9 view-only production hosts.
# The confirmation prompt lists every machine the run may connect, with the counts.
# Production machines stay connected at most 15 minutes in both modes; the soak is cut short if needed.
#   --dry-run   test VPS only, headless or with --app (production hosts are not contacted;
#               cannot be combined with --hosts)
#   --app       drive out/RemoteMac.app (GUI) instead of headless RDPSession
# Usage: scripts/e2e-load.sh [--dry-run] [--app [path]] [--hosts 10] [--soak-seconds 600] [--switches 30]
source "$(dirname "$0")/e2e-common.sh"
e2e_run load "$@"
