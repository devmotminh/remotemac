#!/usr/bin/env bash
# SAFETY: before any RDP connection the harness asks on the terminal for the word "idle", confirming
# that no unattended automation runs on the target machines and nobody uses them; anything else aborts.
# Connecting takes over the logged-in session of that account and disconnecting leaves it disconnected.
# Inbound bytes with the session visible vs hidden (headless RDPSession, test VPS only).
# Usage: scripts/e2e-hidden.sh [--visible-seconds 20] [--hidden-seconds 30]
source "$(dirname "$0")/e2e-common.sh"
e2e_run hidden "$@"
