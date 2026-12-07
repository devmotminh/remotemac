#!/usr/bin/env bash
# SAFETY: before any RDP connection the harness asks on the terminal for the word "idle", confirming
# that no unattended automation runs on the target machines and nobody uses them; anything else aborts.
# Connecting takes over the logged-in session of that account and disconnecting leaves it disconnected.
# Text, image and file clipboard round trips with the test VPS (GUI). Files: 1 KB, 50 MB,
# a folder and a Vietnamese file name, compared by SHA-256, in a temp folder on the VPS desktop
# that is deleted afterwards.
# Usage: scripts/e2e-clipboard.sh [--skip-files]
source "$(dirname "$0")/e2e-common.sh"
e2e_run clipboard "$@"
