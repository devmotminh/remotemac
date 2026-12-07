#!/usr/bin/env bash
# SAFETY: before any RDP connection the harness asks on the terminal for the word "idle", confirming
# that no unattended automation runs on the target machines and nobody uses them; anything else aborts.
# Connecting takes over the logged-in session of that account and disconnecting leaves it disconnected.
# Keystroke/scroll-to-photon latency, RemoteMac vs Windows App, ABBA on the test VPS.
# GUI: needs an unlocked Mac with nobody else using the screen and keyboard.
#
# If Windows App cannot be automated (the report says PENDING-USER), run the other half by hand
# in about two minutes:
#   1. Quit RemoteMac, open Windows App and connect to the test VPS (Notepad is already set up).
#   2. scripts/e2e-latency.sh --client windowsapp --attach --compare plans/reports/e2e/<the-latency-report>.json
#
# Usage: scripts/e2e-latency.sh [--client both|remotemac|windowsapp] [--test typing|scroll|both]
#                               [--attach] [--compare <json>] [--threshold 1500]
source "$(dirname "$0")/e2e-common.sh"
e2e_run latency "$@"
