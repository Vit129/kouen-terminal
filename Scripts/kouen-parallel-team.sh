#!/usr/bin/env bash
# Create isolated parallel git worktrees (1 worktree per 1 agent) under .kouen-worktrees/.
# Usage:
#   Scripts/kouen-parallel-team.sh <slug> [--repo <path>] [--roles "feat bugfix"] [--dry-run]
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: Scripts/kouen-parallel-team.sh <slug> [--repo <path>] [--roles "feat bugfix"] [--dry-run]

Creates one isolated git worktree + branch per role under <primary-repo>/.kouen-worktrees/<role>-<slug>
so parallel agents (e.g., Worktree 1 = new feature, Worktree 2 = find bug & fix) never collide.
Note: raw `git worktree add` skips `kouen.json` setupScript; use `kouenWorktreeCreate` via kouen-mcp if needed.
EOF
}

SLUG=""
TARGET_DIR="$(pwd)"
ROLES="feat bugfix"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --repo)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "Error: --repo requires a non-empty path" >&2
        exit 2
      fi
      TARGET_DIR="$2"
      shift 2
      ;;
    --roles)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "Error: --roles requires a non-empty space-separated list" >&2
        exit 2
      fi
      ROLES="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -n "$SLUG" ]]; then
        echo "Unexpected extra argument: $1" >&2
        usage >&2
        exit 2
      fi
      SLUG="$1"
      shift
      ;;
  esac
done

if [[ -z "$SLUG" ]]; then
  usage >&2
  exit 2
fi

if [[ ! "$SLUG" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || [[ "$SLUG" == *".."* ]]; then
  echo "Invalid slug '$SLUG' (start with alphanumeric; use alphanumeric, ., _, -; no '..')" >&2
  exit 2
fi

if ! git -C "$TARGET_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Not a git repository: $TARGET_DIR" >&2
  exit 2
fi

# Always resolve to the primary repository root so running inside a linked worktree
# or subdirectory never creates nested .kouen-worktrees/ checkouts.
GIT_COMMON_DIR="$(git -C "$TARGET_DIR" rev-parse --path-format=absolute --git-common-dir)"
if [[ "$(basename "$GIT_COMMON_DIR")" == ".git" ]]; then
  REPO_ROOT="$(dirname "$GIT_COMMON_DIR")"
else
  REPO_ROOT="$(git -C "$TARGET_DIR" rev-parse --show-toplevel)"
fi
REPO_ROOT="${REPO_ROOT%/}"

if ! git -C "$REPO_ROOT" rev-parse --verify HEAD >/dev/null 2>&1; then
  echo "Repository has no commits yet (unborn HEAD): $REPO_ROOT" >&2
  exit 2
fi

set -f
read -ra ROLE_LIST <<< "$ROLES"
set +f
if [[ ${#ROLE_LIST[@]} -eq 0 ]]; then
  echo "Error: --roles resolved to an empty list" >&2
  exit 2
fi

for role in "${ROLE_LIST[@]}"; do
  if [[ ! "$role" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || [[ "$role" == *".."* ]]; then
    echo "Invalid role '$role'" >&2
    exit 2
  fi
  BRANCH="${role}/${SLUG}"
  if ! git check-ref-format "refs/heads/$BRANCH" >/dev/null 2>&1; then
    echo "Invalid git branch name: $BRANCH" >&2
    exit 2
  fi
done

BASE_SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
echo "Primary repo: $REPO_ROOT (base HEAD: $BASE_SHA)"

for role in "${ROLE_LIST[@]}"; do
  BRANCH="${role}/${SLUG}"
  WT_PATH="${REPO_ROOT}/.kouen-worktrees/${role}-${SLUG}"

  if [[ -e "$WT_PATH" || -L "$WT_PATH" ]]; then
    echo "[skip] path already exists: $WT_PATH"
    continue
  fi
  if git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
    echo "[skip] branch already exists: $BRANCH"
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

Next (via kouen-mcp):
  1. Interactive pane per worktree (pass both cwd and worktreePath):
       kouenSpawnWorker(agent="claude", cwd="<wt_path>", worktreePath="<wt_path>", parentRepoPath="$REPO_ROOT", prompt="...")
  2. Or headless swarm workers:
       kouenSpawnWorker(agent="claude", headless=true, cwd="<wt_path>", prompt="...")
  3. Resume later from any terminal:
       cd <wt_path> && claude --resume <session_id>
       agy --conversation <conversation_id>
EOF
