#!/usr/bin/env bash
# Non-destructive syntax, --help, and --dry-run smoke checks for Scripts/.
# Safe to run locally and on headless CI (never modifies repo files, git state, or running apps).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

fail=0
checks=0

pass() {
  checks=$((checks + 1))
}

record_fail() {
  echo "FAIL: $1" >&2
  fail=1
}

assert_contains() {
  local haystack="$1" needle="$2" label="$3"
  if grep -qF "$needle" <<<"$haystack"; then
    pass
  else
    record_fail "$label — expected '$needle'"
  fi
}

# 1. Shell syntax checks (bash -n)
sh_count=0
while IFS= read -r script; do
  if bash -n "$script"; then
    sh_count=$((sh_count + 1))
    pass
  else
    record_fail "bash -n $script"
  fi
done < <(find Scripts -maxdepth 2 -type f -name '*.sh' | sort)
echo "OK: bash -n passed for $sh_count shell scripts"

# 2. Node.js syntax checks (node --check)
if command -v node >/dev/null 2>&1; then
  js_count=0
  while IFS= read -r script; do
    if node --check "$script"; then
      js_count=$((js_count + 1))
      pass
    else
      record_fail "node --check $script"
    fi
  done < <(find Scripts -maxdepth 2 -type f \( -name '*.mjs' -o -name '*.js' \) | sort)
  echo "OK: node --check passed for $js_count JS/MJS scripts"
else
  echo "SKIP: node not found — skipping JS/MJS syntax checks"
fi

# 3. Python syntax checks (AST parse without writing __pycache__)
if command -v python3 >/dev/null 2>&1; then
  py_count=0
  while IFS= read -r script; do
    if python3 -B -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read(), filename=sys.argv[1])' "$script"; then
      py_count=$((py_count + 1))
      pass
    else
      record_fail "python3 ast.parse $script"
    fi
  done < <(find Scripts -maxdepth 3 -type f -name '*.py' | sort)
  echo "OK: python3 ast.parse passed for $py_count Python scripts"
else
  echo "SKIP: python3 not found — skipping Python syntax checks"
fi

# 4. Swift script syntax checks (swiftc -parse, one file at a time for top-level scripts)
if command -v swiftc >/dev/null 2>&1; then
  swift_count=0
  while IFS= read -r script; do
    if swiftc -parse "$script"; then
      swift_count=$((swift_count + 1))
      pass
    else
      record_fail "swiftc -parse $script"
    fi
  done < <(find Scripts -maxdepth 2 -type f -name '*.swift' | sort)
  echo "OK: swiftc -parse passed for $swift_count Swift scripts"
else
  echo "SKIP: swiftc not found — skipping Swift script syntax checks"
fi

# 5. Non-destructive --help checks
check_help() {
  local script="$1" expected="$2"
  local out
  if out="$("$script" --help < /dev/null 2>&1)"; then
    assert_contains "$out" "$expected" "$script --help"
  else
    record_fail "$script --help exited non-zero"
  fi
}

check_help Scripts/run.sh "Usage: Scripts/run.sh"
check_help Scripts/prepare-release.sh "Scripts/prepare-release.sh"
check_help Scripts/full-cycle.sh "Scripts/full-cycle.sh"
check_help Scripts/commit-push-merge.sh "Usage: Scripts/commit-push-merge.sh"
check_help Scripts/install-graceful.sh "Usage: Scripts/install-graceful.sh"
check_help Scripts/cheat.sh "Usage: cheat.sh"
check_help Scripts/kouen-parallel-team.sh "Usage:"

if command -v node >/dev/null 2>&1; then
  check_help Scripts/start.sh "Kouen Build & Release"
fi

# 6. Unknown subcommand rejection (non-destructive exit code check)
set +e
bad_out="$(Scripts/run.sh __unknown_smoke_cmd__ < /dev/null 2>&1)"
bad_rc=$?
set -e
if [[ "$bad_rc" -eq 2 ]]; then
  assert_contains "$bad_out" "Unknown command" "Scripts/run.sh unknown command"
else
  record_fail "Scripts/run.sh unknown command exited $bad_rc (expected 2)"
fi

# 7. Non-destructive --dry-run checks
if [[ "$(uname -s)" == "Darwin" ]]; then
  if out="$(COMMIT_MESSAGE="fix: smoke dry-run" Scripts/prepare-release.sh patch --dry-run < /dev/null 2>&1)"; then
    assert_contains "$out" "Release metadata plan:" "Scripts/prepare-release.sh patch --dry-run"
  else
    record_fail "Scripts/prepare-release.sh patch --dry-run failed: $out"
  fi
fi

if out="$(Scripts/kouen-parallel-team.sh smoke-test --dry-run < /dev/null 2>&1)"; then
  assert_contains "$out" "[dry-run] git -C" "Scripts/kouen-parallel-team.sh --dry-run"
else
  record_fail "Scripts/kouen-parallel-team.sh --dry-run failed: $out"
fi

if [[ "$fail" -eq 0 ]]; then
  echo "PASS: scripts-smoke-test ($checks checks passed)"
fi
exit "$fail"
