#!/usr/bin/env bash
# Self-check for Scripts/worktree-clean.sh: one merged-clean, one dirty-merged, one unmerged,
# one fresh worktree; only the merged-clean one is listed and removed.
set -euo pipefail
script="$(cd "$(dirname "$0")/.." && pwd)/worktree-clean.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
git init -q --bare "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/repo" 2>/dev/null
cd "$tmp/repo"
git config user.email t@t; git config user.name t
git commit -q --allow-empty -m init; git branch -M main; git push -q origin main
mk() { git worktree add -q ".kouen-worktrees/$1" -b "$1" origin/main; git -C ".kouen-worktrees/$1" commit -q --allow-empty -m "$1"; }
mk merged; mk dirty; mk unmerged
git worktree add -q .kouen-worktrees/fresh -b fresh origin/main
git merge -q --no-ff merged dirty -m merge; git push -q origin main
echo x > .kouen-worktrees/dirty/f
git fetch -q

out="$("$script" --no-fetch)"; echo "$out"
fail=0
check() { if ! grep -q "$1" <<<"$out"; then echo "FAIL: missing '$1'"; fail=1; fi; }
check "^clean merged"; check "skip  dirty (uncommitted"; check "skip  unmerged (not merged"; check "skip  fresh (no commits"
[ "$(grep -c '^clean' <<<"$out")" = 1 ] || { echo "FAIL: more than one candidate"; fail=1; }
[ -d .kouen-worktrees/merged ] || { echo "FAIL: dry run removed a worktree"; fail=1; }

"$script" --no-fetch --yes >/dev/null
[ ! -d .kouen-worktrees/merged ] || { echo "FAIL: merged worktree not removed"; fail=1; }
git show-ref -q refs/heads/merged && { echo "FAIL: merged branch not deleted"; fail=1; }
for k in dirty unmerged fresh; do [ -d ".kouen-worktrees/$k" ] || { echo "FAIL: $k removed"; fail=1; }; done
[ "$fail" = 0 ] && echo "PASS"
exit "$fail"
