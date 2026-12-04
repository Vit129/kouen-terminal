#!/usr/bin/env bash
# Create isolated parallel git worktrees (1 worktree per 1 agent) under .kouen-worktrees/.
# Usage:
#   Scripts/kouen-parallel-team.sh <slug> [--repo <path>] [--roles "feat bugfix"] [--dry-run]
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: Scripts/kouen-parallel-team.sh <slug> [--repo <path>] [--roles "feat bugfix"] [--dry-run]

Creates one isolated git worktree + branch per role under <repo>/.kouen-worktrees/<role>-<slug>
so parallel agents (e.g., Worktree 1 = new feature, Worktree 2 = find bug & fix) never collide.
EOF
}

if [[ $# -lt 1 ]] || [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

SLUG="$1"
shift

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
ROLES="feat bugfix"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)
      REPO_ROOT="${2:-}"
      shift 2
      ;;
    --roles)
      ROLES="${2:-}"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ ! "$SLUG" =~ ^[a-zA-Z0-9._-]+$ ]]; then
  echo "Invalid slug '$SLUG' (use alphanumeric, ., _, -)" >&2
  exit 2
fi

if ! git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Not a git repository: $REPO_ROOT" >&2
  exit 2
fi

BASE_SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
echo "Repo: $REPO_ROOT (base HEAD: $BASE_SHA)"

for role in $ROLES; do
  if [[ ! "$role" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    echo "Invalid role '$role'" >&2
    exit 2
  fi
  BRANCH="${role}/${SLUG}"
  WT_PATH="${REPO_ROOT}/.kouen-worktrees/${role}-${SLUG}"

  if [[ -e "$WT_PATH" ]]; then
    echo "[skip] worktree already exists: $WT_PATH"
    continue
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] git -C \"$REPO_ROOT\" worktree add -b \"$BRANCH\" \"$WT_PATH\" HEAD"
  else
    mkdir -p "${REPO_ROOT}/.kouen-worktrees"
    git -C "$REPO_ROOT" worktree add -b "$BRANCH" "$WT_PATH" HEAD
    echo "[ok] $role -> $WT_PATH (branch $BRANCH)"
  fi
done

cat <<EOF

Next (via kouen-mcp or CLI):
  1. Spawn 1 agent per worktree with kouenSpawnWorker(worktreePath=..., parentRepoPath="$REPO_ROOT", ...).
  2. Or run headless swarm workers: kouenSpawnWorker(headless=true, cwd="<wt_path>", ...).
  3. Resume later from any terminal:
       claude --resume <session_id>
       agy --conversation <conversation_id>
EOF
