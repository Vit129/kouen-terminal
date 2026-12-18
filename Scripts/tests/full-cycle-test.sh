#!/usr/bin/env bash
# Self-check for Scripts/full-cycle.sh helper functions (4b restore summary).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KOUEN_FULL_CYCLE_LIB_ONLY=1 source "$ROOT/Scripts/full-cycle.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail=0
assert_contains() {
  local haystack="$1" needle="$2" label="$3"
  if ! grep -qF "$needle" <<<"$haystack"; then
    echo "FAIL ($label): expected '$needle' in '$haystack'"
    fail=1
  fi
}

# 1. Missing log file -> one-line note, exit 0
out="$(summarize_daemon_restore "$tmp/missing.log" 0)"
assert_contains "$out" "no daemon.log found" "missing log"

# 2. Log with only pre-restart lines -> one-line note, exit 0
log="$tmp/daemon.log"
cat <<'EOF' >"$log"
[2026-12-04T08:00:00Z pid=100] restore surface=OLD1 kind=claudeCode sid=11111111 state=recovered cmd="claude --resume 11111111…"
EOF
out="$(summarize_daemon_restore "$log" 1)"
assert_contains "$out" "no agent panes restored since restart" "no new lines"

# 3. Log with 2/2 recovered, 1 without session ID
cat <<'EOF' >>"$log"
[2026-12-04T08:01:00Z pid=200] KouenDaemon starting (KOUEN_HOME=/tmp)
[2026-12-04T08:01:01Z pid=200] restore surface=AAA kind=claudeCode sid=12345678 state=recovered cmd="claude --resume 12345678…"
[2026-12-04T08:01:01Z pid=200] restore surface=BBB kind=codex sid=no state=recovered cmd=none
EOF
out="$(summarize_daemon_restore "$log" 1)"
assert_contains "$out" "2/2 agent panes recovered; 1 without session ID" "2/2 with 1 no sid"

# 4. Log with 1/2 recovered, 1 retryable without session ID
cat <<'EOF' >"$log"
[2026-12-04T08:02:01Z pid=300] restore surface=CCC kind=claudeCode sid=abcdef12 state=recovered cmd="claude --resume abcdef12…"
[2026-12-04T08:02:01Z pid=300] restore surface=DDD kind=claudeCode sid=no state=retryable cmd=none
EOF
out="$(summarize_daemon_restore "$log" 0)"
assert_contains "$out" "1/2 agent panes recovered; 1 retryable; 1 without session ID" "1/2 retryable"

# 5. Rotated log (start_line > current lines) -> scans from line 1
cat <<'EOF' >"$log"
[2026-12-04T08:03:01Z pid=400] restore surface=EEE kind=claudeCode sid=99999999 state=recovered cmd="claude --resume 99999999…"
EOF
out="$(summarize_daemon_restore "$log" 50)"
assert_contains "$out" "1/1 agent panes recovered" "rotated log"

# 6. CHANGELOG heading check (R6)
changelog="$tmp/CHANGELOG.md"
cat <<'EOF' >"$changelog"
# Changelog
## [4.28.0] - 2026-12-04
- Initial
EOF
if ! check_changelog_heading "$changelog" "4.28.0"; then
  echo "FAIL (changelog match): expected 4.28.0 heading to pass"
  fail=1
fi
if err="$(check_changelog_heading "$changelog" "4.29.0" 2>&1)"; then
  echo "FAIL (changelog missing): expected 4.29.0 heading check to fail"
  fail=1
else
  assert_contains "$err" "CHANGELOG.md has no heading for v4.29.0" "changelog missing msg"
fi

# 7. Release commit subject version check (R6)
if ! check_commit_subject_version "chore(release): bump version (v4.28.0)" "4.28.0"; then
  echo "FAIL (subject match): expected v4.28.0 to pass"
  fail=1
fi
if ! check_commit_subject_version "fix: something without version" "4.28.0"; then
  echo "FAIL (subject no version): expected non-versioned subject to pass"
  fail=1
fi
if err="$(check_commit_subject_version "chore(release): bump version (v4.27.5)" "4.28.0" 2>&1)"; then
  echo "FAIL (subject mismatch): expected v4.27.5 vs 4.28.0 to fail"
  fail=1
else
  assert_contains "$err" "does not match tag (v4.28.0)" "subject mismatch msg"
fi

[ "$fail" = 0 ] && echo "PASS"
exit "$fail"
