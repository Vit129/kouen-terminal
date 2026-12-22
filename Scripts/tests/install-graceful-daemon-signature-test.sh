#!/usr/bin/env bash
# Regression: installing over a running daemon must keep that daemon's signature checkable.
# The sleep helper compares the running code with its file on disk, so replacing the file made
# it refuse the daemon's leases and closed-lid awake stopped working until a daemon restart.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KOUEN_INSTALL_LIB_ONLY=1 source "$ROOT/Scripts/install-graceful.sh"

tmp="$(mktemp -d)"
pids=()
trap 'kill "${pids[@]}" 2>/dev/null || true; rm -rf "$tmp"' EXIT

# Two different (linker-signed) builds of a stand-in daemon.
for v in 1 2 3; do
  printf 'int version = %s; unsigned sleep(unsigned); int main(void) { sleep(60); return version; }' "$v" |
    cc -x c - -o "$tmp/build$v"
done

start_daemon() {
  mkdir -p "$1"
  ditto "$tmp/build1" "$1/KouenDaemon"
  "$1/KouenDaemon" &
  daemon=$!
  pids+=("$daemon")
  sleep 0.3
  codesign -v "$daemon" || { echo "FAIL: stand-in daemon is not valid before the install"; exit 1; }
}

# Control: a plain replacement must break the check, or this test proves nothing.
start_daemon "$tmp/control"
ditto "$tmp/build2" "$tmp/control/KouenDaemon"
if codesign -v "$daemon" 2>/dev/null; then
  echo "FAIL: control did not reproduce the signature mismatch"
  exit 1
fi

start_daemon "$tmp/bin dir"
for v in 2 3; do
  # Run it the way the detached installer does: function text passed to a fresh bash.
  bash -c "set -e; $(declare -f replace_daemon_binary); replace_daemon_binary '$tmp/build$v' '$tmp/bin dir/KouenDaemon'"
  cmp -s "$tmp/build$v" "$tmp/bin dir/KouenDaemon" || { echo "FAIL: build $v was not installed"; exit 1; }
  codesign -v "$daemon" || { echo "FAIL: running daemon rejected after installing build $v"; exit 1; }
done
echo "PASS: running daemon keeps a valid signature across installs"
