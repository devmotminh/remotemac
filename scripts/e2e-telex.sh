#!/usr/bin/env bash
# SAFETY: before any RDP connection the harness asks on the terminal for the word "idle", confirming
# that no unattended automation runs on the target machines and nobody uses them; anything else aborts.
# Connecting takes over the logged-in session of that account and disconnecting leaves it disconnected.
# Vietnamese typing with the macOS Telex input method into Notepad, Edge and PowerShell
# on the test VPS, verified through the clipboard; ⌘C/⌘V/⌘Z without a mode switch (GUI).
# The input source and the pasteboard are restored on exit.
# Usage: scripts/e2e-telex.sh [--skip-remote]
source "$(dirname "$0")/e2e-common.sh"
e2e_run telex "$@"
