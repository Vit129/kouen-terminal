#!/usr/bin/env bash
# Create and preflight-check isolated parallel git worktrees (1 worktree per 1 agent)
# under <primary-repo>/.kouen-worktrees/ (macOS bash 3.2 compatible).
# Usage:
#   Scripts/kouen-parallel-team.sh <slug> [--repo <path>] [--roles "feat bugfix"] [--base <ref>] [--port-base <N>] [--env KEY=VAL]... [--dry-run] [--check]
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  Scripts/kouen-parallel-team.sh <slug> [options]

Options:
  --repo <path>      Target repository path (default: current directory; resolves to primary repo root)
  --roles "<list>"   Space-separated role names (default: "feat bugfix")
  --base <ref>       Base commit/branch ref for new worktrees or --check diff base (default: HEAD)
  --port-base <N>    Starting port 1024..60000 (default: deterministic hash in 14000..29990)
  --env KEY=VAL      Extra env var written into each .env-<role>-<slug> file (repeatable)
  --dry-run          Print planned commands without modifying git or filesystem
  --check            Preflight check existing role worktrees (clean status, disjoint diffs, dry-run merge)
  -h, --help         Show this help
EOF
}

short_hash8() {
  local input="$1"
  if command -v md5 >/dev/null 2>&1; then
    printf '%s' "$input" | md5 -q | cut -c1-8
  elif command -v md5sum >/dev/null 2>&1; then
    printf '%s' "$input" | md5sum | cut -c1-8
  elif command -v shasum >/dev/null 2>&1; then
    printf '%s' "$input" | shasum -a 256 | cut -c1-8
  else
    printf '%08x' "$(printf '%s' "$input" | cksum | awk '{print $1}')"
  fi
}

sq_escape() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

SLUG=""
TARGET_DIR="$(pwd)"
ROLES="feat bugfix"
BASE_REF="HEAD"
BASE_EXPLICIT=0
PORT_BASE=""
DRY_RUN=0
CHECK_MODE=0
EXTRA_ENVS=()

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
    --base)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "Error: --base requires a non-empty git ref" >&2
        exit 2
      fi
      BASE_REF="$2"
      BASE_EXPLICIT=1
      shift 2
      ;;
    --port-base)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "Error: --port-base requires an integer in 1024..60000" >&2
        exit 2
      fi
      PORT_BASE="$2"
      shift 2
      ;;
    --env)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "Error: --env requires KEY=VAL" >&2
        exit 2
      fi
      if [[ ! "$2" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
        echo "Error: invalid --env '$2' (expected KEY=VAL)" >&2
        exit 2
      fi
      EXTRA_ENVS+=("$2")
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --check)
      CHECK_MODE=1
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

if [[ -n "$PORT_BASE" ]]; then
  if [[ ! "$PORT_BASE" =~ ^[0-9]+$ ]] || [[ "$PORT_BASE" -lt 1024 || "$PORT_BASE" -gt 60000 ]]; then
    echo "Invalid --port-base '$PORT_BASE' (expected 1024..60000)" >&2
    exit 2
  fi
fi

if ! git -C "$TARGET_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Not a git repository: $TARGET_DIR" >&2
  exit 2
fi

GIT_COMMON_DIR="$(git -C "$TARGET_DIR" rev-parse --path-format=absolute --git-common-dir)"
if [[ "$(basename "$GIT_COMMON_DIR")" == ".git" ]]; then
  REPO_ROOT="$(dirname "$GIT_COMMON_DIR")"
else
  REPO_ROOT="$(git -C "$TARGET_DIR" rev-parse --show-toplevel)"
fi
REPO_ROOT="${REPO_ROOT%/}"

if ! git -C "$REPO_ROOT" rev-parse --verify "${BASE_REF}^{commit}" >/dev/null 2>&1; then
  echo "Base ref does not resolve to a commit (or unborn HEAD): $BASE_REF" >&2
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

if [[ -z "$PORT_BASE" ]]; then
  CKSUM_VAL="$(printf '%s:%s' "$REPO_ROOT" "$SLUG" | cksum | awk '{print $1}')"
  PORT_BASE=$((14000 + (CKSUM_VAL % 1600) * 10))
fi

BASE_SHA="$(git -C "$REPO_ROOT" rev-parse --short "${BASE_REF}^{commit}")"
echo "Primary repo: $REPO_ROOT (base $BASE_REF @ $BASE_SHA)"

if [[ "$CHECK_MODE" -eq 1 ]]; then
  FAIL=0
  TMP_CHECK="$(mktemp -d)"
  trap 'rm -rf "$TMP_CHECK"' EXIT
  CHECK_ROLES=()
  CHECK_BRANCHES=()
  CHECK_DIFFS=()

  idx=0
  for role in "${ROLE_LIST[@]}"; do
    BRANCH="${role}/${SLUG}"
    WT_PATH="${REPO_ROOT}/.kouen-worktrees/${role}-${SLUG}"
    if [[ ! -d "$WT_PATH" ]]; then
      echo "MISSING: worktree not found: $WT_PATH" >&2
      FAIL=1
      idx=$((idx + 1))
      continue
    fi
    if [[ -n "$(git -C "$WT_PATH" status --porcelain)" ]]; then
      echo "DIRTY: uncommitted changes in $WT_PATH (commit or stash before preflight/merge)" >&2
      FAIL=1
    fi
    if ! git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
      echo "MISSING_BRANCH: refs/heads/$BRANCH not found" >&2
      FAIL=1
      idx=$((idx + 1))
      continue
    fi
    ROLE_BASE="$BASE_REF"
    if [[ "$BASE_EXPLICIT" -eq 0 ]]; then
      CFG_BASE="$(git -C "$REPO_ROOT" config --get "branch.${BRANCH}.base" || true)"
      if [[ -n "$CFG_BASE" ]]; then
        ROLE_BASE="$CFG_BASE"
      fi
    fi
    DIFF_FILE="$TMP_CHECK/diff-${idx}.txt"
    git -C "$REPO_ROOT" diff --name-only "${ROLE_BASE}...${BRANCH}" | LC_ALL=C sort -u > "$DIFF_FILE"
    CHECK_ROLES+=("$role")
    CHECK_BRANCHES+=("$BRANCH")
    CHECK_DIFFS+=("$DIFF_FILE")
    idx=$((idx + 1))
  done

  n=${#CHECK_ROLES[@]}
  i=0
  while [[ $i -lt $n ]]; do
    j=$((i + 1))
    while [[ $j -lt $n ]]; do
      OVERLAPS="$(comm -12 "${CHECK_DIFFS[$i]}" "${CHECK_DIFFS[$j]}")"
      if [[ -n "$OVERLAPS" ]]; then
        while IFS= read -r p; do
          [[ -z "$p" ]] && continue
          echo "OVERLAP: $p (${CHECK_ROLES[$i]} vs ${CHECK_ROLES[$j]})" >&2
        done <<< "$OVERLAPS"
        FAIL=1
      fi
      j=$((j + 1))
    done
    i=$((i + 1))
  done

  if [[ $n -ge 2 ]]; then
    if git -C "$REPO_ROOT" merge-tree --help 2>&1 | grep -q -- '--write-tree'; then
      ACCUM_TREE="$(git -C "$REPO_ROOT" rev-parse "${BASE_REF}^{tree}")"
      k=0
      while [[ $k -lt $n ]]; do
        BR="${CHECK_BRANCHES[$k]}"
        set +e
        MT_OUT="$(git -C "$REPO_ROOT" merge-tree --write-tree --name-only --merge-base="$BASE_REF" "$ACCUM_TREE" "$BR" 2>&1)"
        MT_RC=$?
        set -e
        if [[ $MT_RC -ne 0 ]]; then
          echo "MERGE_CONFLICT: dry-run merge failed folding $BR:" >&2
          printf '%s\n' "$MT_OUT" >&2
          FAIL=1
          break
        fi
        ACCUM_TREE="$(printf '%s\n' "$MT_OUT" | head -n 1)"
        k=$((k + 1))
      done
    else
      echo "WARN: git merge-tree --write-tree unavailable (<2.38); ran dirty + overlap checks only." >&2
    fi
  fi

  if [[ "$FAIL" -ne 0 ]]; then
    exit 1
  fi
  echo "PREFLIGHT_OK: clean worktrees, disjoint diffs, and conflict-free dry-run merge."
  exit 0
fi

idx=0
for role in "${ROLE_LIST[@]}"; do
  BRANCH="${role}/${SLUG}"
  WT_PATH="${REPO_ROOT}/.kouen-worktrees/${role}-${SLUG}"
  ENV_FILE="${REPO_ROOT}/.kouen-worktrees/.env-${role}-${SLUG}"
  WT_HASH="$(short_hash8 "$WT_PATH")"
  K_HOME="/tmp/kouen-wt-${WT_HASH}"
  WT_TMP="/tmp/wt-tmp-${WT_HASH}"
  ROLE_PORT=$((PORT_BASE + idx * 10))
  ROLE_TEST_PORT=$((ROLE_PORT + 1))

  if [[ -e "$WT_PATH" || -L "$WT_PATH" ]]; then
    echo "[skip] path already exists: $WT_PATH"
  elif git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
    echo "[skip] branch already exists: $BRANCH"
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] git -C \"$REPO_ROOT\" worktree add -b \"$BRANCH\" \"$WT_PATH\" \"$BASE_REF\""
    echo "[dry-run] write $ENV_FILE (PORT=$ROLE_PORT TEST_PORT=$ROLE_TEST_PORT KOUEN_HOME=$K_HOME TMPDIR=$WT_TMP)"
  else
    mkdir -p "${REPO_ROOT}/.kouen-worktrees" "$K_HOME" "$WT_TMP"
    chmod 700 "$K_HOME"
    git -C "$REPO_ROOT" worktree add -b "$BRANCH" "$WT_PATH" "$BASE_REF"
    git -C "$REPO_ROOT" config "branch.${BRANCH}.base" "$BASE_REF"
    {
      printf 'KOUEN_WORKTREE_ROLE=%s\n' "$(sq_escape "$role")"
      printf 'KOUEN_WORKTREE_SLUG=%s\n' "$(sq_escape "$SLUG")"
      printf 'KOUEN_PRIMARY_REPO=%s\n' "$(sq_escape "$REPO_ROOT")"
      printf 'KOUEN_WORKTREE_PATH=%s\n' "$(sq_escape "$WT_PATH")"
      printf 'PORT=%s\n' "$ROLE_PORT"
      printf 'TEST_PORT=%s\n' "$ROLE_TEST_PORT"
      printf 'KOUEN_HOME=%s\n' "$(sq_escape "$K_HOME")"
      printf 'TMPDIR=%s\n' "$(sq_escape "$WT_TMP")"
      for kv in ${EXTRA_ENVS[@]+"${EXTRA_ENVS[@]}"}; do
        k="${kv%%=*}"
        v="${kv#*=}"
        printf '%s=%s\n' "$k" "$(sq_escape "$v")"
      done
    } > "$ENV_FILE"
    echo "[ok] $role -> $WT_PATH (branch $BRANCH, PORT=$ROLE_PORT, env=$ENV_FILE)"
  fi
  idx=$((idx + 1))
done

cat <<EOF

Next (via kouen-mcp):
  1. Source per-worktree isolation env inside each worker command/prompt:
       set -a && source "$REPO_ROOT/.kouen-worktrees/.env-<role>-$SLUG" && set +a
  2. Interactive pane per worktree (pass both cwd and worktreePath):
       kouenSpawnWorker(agent="claude", cwd="<wt_path>", worktreePath="<wt_path>", parentRepoPath="$REPO_ROOT", prompt="...")
  3. Or headless swarm workers:
       kouenSpawnWorker(agent="claude", headless=true, cwd="<wt_path>", prompt="...")
  4. Preflight before merging branches:
       Scripts/kouen-parallel-team.sh $SLUG --repo "$REPO_ROOT" --check
  5. Resume later from any terminal:
       cd <wt_path> && claude --resume <session_id>
       agy --conversation <conversation_id>
EOF
