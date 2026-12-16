#!/usr/bin/env bash
# Regression: the background installer must survive its launching shell's whole process
# group being killed — what happens when the daemon restarts and tears down the Kouen pane
# that ran the install. `nohup … &` stayed in that group and died before copying the app.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KOUEN_INSTALL_LIB_ONLY=1 source "$ROOT/Scripts/install-graceful.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
marker="$tmp/installed"

# A stand-in "pane shell" in its own process group launches the installer, then the whole
# group is SIGKILLed like a torn-down PTY.
set -m
KOUEN_INSTALL_LIB_ONLY=1 bash -c "source '$ROOT/Scripts/install-graceful.sh'; detach_run 'sleep 1; touch \"$marker\"' /dev/null; sleep 30" &
pane=$!
set +m
sleep 0.3
kill -KILL -- "-$pane" 2>/dev/null || true

for _ in $(seq 1 30); do [[ -e "$marker" ]] && break; sleep 0.1; done
if [[ -e "$marker" ]]; then
  echo "PASS: detached installer survived its pane's process group being killed"
else
  echo "FAIL: detached installer died with its pane's process group"
  exit 1
fi
