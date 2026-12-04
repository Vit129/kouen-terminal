#!/usr/bin/env bash
# List (and with --yes, remove) worktrees under .kouen-worktrees/ that are safe to drop:
# branch fully merged into origin/main, no uncommitted changes, and the branch had commits
# of its own (a tip on main's first-parent line means it was only branched, never merged
# as a PR; PRs land as merge commits here, so a merged PR tip is never first-parent).
# Never touches the main checkout, dirty worktrees or unmerged branches.
#
# Usage: Scripts/worktree-clean.sh [--yes] [--no-fetch]
set -euo pipefail

apply=0
fetch=1
for arg in "$@"; do
  case "$arg" in
    --yes|-y) apply=1 ;;
    --no-fetch) fetch=0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

root="$(git rev-parse --path-format=absolute --git-common-dir)"
root="$(dirname "$root")"
cd "$root"
[ "$fetch" = 1 ] && git fetch -q origin
main_tip="$(git rev-parse origin/main)"
first_parent="$(git rev-list --first-parent "$main_tip")"

candidates=()
path=""; branch=""
flush() {
  [ -n "$path" ] || return 0
  case "$path" in "$root"/.kouen-worktrees/*) ;; *) return 0 ;; esac
  if [ -z "$branch" ]; then echo "skip  $path (detached HEAD)"; return 0; fi
  local tip; tip="$(git rev-parse "refs/heads/$branch")"
  if grep -qx "$tip" <<<"$first_parent"; then echo "skip  $branch (no commits yet)"; return 0; fi
  if ! git merge-base --is-ancestor "$tip" "$main_tip"; then echo "skip  $branch (not merged)"; return 0; fi
  if [ -n "$(git -C "$path" status --porcelain)" ]; then echo "skip  $branch (uncommitted changes)"; return 0; fi
  candidates+=("$path|$branch")
}
while IFS= read -r line; do
  case "$line" in
    "worktree "*) flush; path="${line#worktree }"; branch="" ;;
    "branch refs/heads/"*) branch="${line#branch refs/heads/}" ;;
  esac
done < <(git worktree list --porcelain)
flush

if [ "${#candidates[@]}" -eq 0 ]; then echo "nothing to clean"; exit 0; fi
for c in "${candidates[@]}"; do echo "clean ${c#*|}  (${c%|*})"; done
if [ "$apply" = 0 ]; then echo "dry run: rerun with y=1 (--yes) to remove"; exit 0; fi
for c in "${candidates[@]}"; do
  git worktree remove "${c%|*}"
  # -D is safe here: the tip was verified to be an ancestor of origin/main above.
  git branch -D "${c#*|}"
done
