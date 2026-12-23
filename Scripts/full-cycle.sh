#!/usr/bin/env bash
# Full cycle: build first (verify) -> (optionally bump version) -> commit+push -> open app.
# If build fails AFTER bump, version files are rolled back automatically.
#
# Usage:
#   Scripts/full-cycle.sh [patch|minor|major] [--version X.Y.Z] [--build N] [--no-bump]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

RELEASE_NOTES_SWIFT="Packages/KouenCore/Sources/KouenCore/ReleaseNotes/GeneratedReleaseNotes.swift"

# Print a one-line restore summary from daemon.log lines written after start_line.
# Never fails the release (always returns 0).
summarize_daemon_restore() {
  local log_path="${1:-$HOME/Library/Application Support/Kouen/logs/daemon.log}"
  local start_line="${2:-0}"

  if [[ ! -f "$log_path" ]]; then
    echo "   ℹ️  Restore summary: no daemon.log found at $log_path"
    return 0
  fi

  local total_lines
  total_lines="$(wc -l < "$log_path" | tr -d ' ')"
  if [[ "$total_lines" -lt "$start_line" ]]; then
    # Log rotated during restart; scan from line 1.
    start_line=0
  fi

  local summary
  summary="$(tail -n +"$((start_line + 1))" "$log_path" | awk '
    /\] restore surface=/ {
      total++
      if ($0 ~ / state=recovered( |$)/) recovered++
      else if ($0 ~ / state=resuming( |$)/) resuming++
      else if ($0 ~ / state=retryable( |$)/) retryable++
      else if ($0 ~ / state=expired( |$)/) expired++
      else if ($0 ~ / state=unresolved( |$)/) unresolved++
      if ($0 ~ / sid=no( |$)/) no_sid++
    }
    /restore-failed surface=/ {
      failed++
      if ($0 ~ / state=expired( |$)/) f_expired++
      else if ($0 ~ / state=retryable( |$)/) f_retryable++
    }
    END {
      # restore-failed lines supersede an earlier resuming line for the same pane.
      ex = (expired > f_expired ? expired : f_expired) + 0
      rt = (retryable > f_retryable ? retryable : f_retryable) + 0
      if (total == 0 && failed == 0) {
        print "none"
        exit
      }
      line = sprintf("%d/%d agent panes recovered", recovered + 0, total)
      if (resuming > 0) line = line sprintf("; %d still resuming", resuming)
      if (rt > 0) line = line sprintf("; %d retryable", rt)
      if (ex > 0) line = line sprintf("; %d expired", ex)
      if (unresolved > 0) line = line sprintf("; %d unresolved", unresolved)
      if (no_sid > 0) line = line sprintf("; %d without session ID", no_sid)
      if (failed > 0 && rt == 0 && ex == 0) line = line sprintf("; %d restore-failed", failed)
      print line
    }
  ')"

  if [[ "$summary" == "none" ]]; then
    echo "   ℹ️  Restore summary: no agent panes restored since restart."
  else
    echo "   ℹ️  Restore summary: $summary"
  fi
  return 0
}

# Fail if CHANGELOG.md is missing a heading for the release version.
check_changelog_heading() {
  local changelog_path="$1"
  local ver="${2#v}"
  local ver_re="${ver//./\\.}"

  if [[ ! -f "$changelog_path" ]] || ! grep -qE "^## \[v?${ver_re}\]" "$changelog_path"; then
    echo "❌ CHANGELOG.md has no heading for v${ver} (expected '## [${ver}]')." >&2
    return 1
  fi
}

# Fail if a release commit subject cites a semver that does not match the tag.
check_commit_subject_version() {
  local subject="$1"
  local ver="${2#v}"
  local found v

  found="$(printf '%s\n' "$subject" | grep -oE '(^|[^0-9A-Za-z._-])v?[0-9]+\.[0-9]+\.[0-9]+' | sed -E 's/^[^0-9v]*v?//' || true)"
  for v in $found; do
    if [[ "$v" != "$ver" ]]; then
      echo "❌ Release commit subject version (v${v}) does not match tag (v${ver}): $subject" >&2
      return 1
    fi
  done
}

# Write the final CHANGELOG.md for the release, then regenerate the in-app release notes from
# it. Runs before the production build, so the installed app and the tagged commit carry the
# same notes. Works on the checkout in the current directory, which in a worktree release is
# the main repo, not the worktree. Errors are chained: `set -e` is off inside `if !`.
finalize_release_notes() {
  local version="$1" major minor prev_minor

  if ! command -v git-cliff &>/dev/null; then
    echo "❌ git-cliff not found. Install with: brew install git-cliff" >&2
    return 1
  fi

  # Archive old minor/major versions before regenerating CHANGELOG.
  # Keep: current minor (X.Y.*) + previous minor (X.Y-1.*)
  # Archive: anything older than that into docs/CHANGELOG-archive.md
  mkdir -p docs || return 1
  major="${version%%.*}"
  minor="${version%.*}"; minor="${minor##*.}"
  prev_minor=$((minor - 1))

  python3 - <<PYEOF CHANGELOG.md docs/CHANGELOG-archive.md "$major" "$minor" "$prev_minor" || return 1
import sys, re

changelog_path, archive_path, major, minor_s, prev_s = sys.argv[1:]
major, minor, prev = int(major), int(minor_s), int(prev_s)

with open(changelog_path, 'r') as f:
    content = f.read()

# Split into header + version blocks
header_match = re.match(r'(.*?)(?=^## \[)', content, re.DOTALL | re.MULTILINE)
header = header_match.group(1) if header_match else ''
blocks = re.findall(r'^## \[.*?(?=^## \[|\Z)', content, re.DOTALL | re.MULTILINE)

keep, archive = [], []
for block in blocks:
    m = re.match(r'^## \[(\d+)\.(\d+)\.\d+\]', block)
    if m:
        v_major, v_minor = int(m.group(1)), int(m.group(2))
        if v_major == major and v_minor >= prev:
            keep.append(block)
        else:
            archive.append(block)
    else:
        keep.append(block)

if archive:
    archive_header = "# Changelog Archive\n\nOlder releases. See [CHANGELOG.md](../CHANGELOG.md) for recent versions.\n\n"
    existing_archive = ''
    try:
        with open(archive_path, 'r') as f:
            existing = f.read()
            # strip header
            existing_archive = re.sub(r'^.*?(?=^## \[)', '', existing, flags=re.DOTALL|re.MULTILINE)
    except FileNotFoundError:
        pass
    with open(archive_path, 'w') as f:
        f.write(archive_header + ''.join(archive) + existing_archive)
    print(f"Archived {len(archive)} version block(s) to docs/CHANGELOG-archive.md")

with open(changelog_path, 'w') as f:
    f.write(header + ''.join(keep))
PYEOF

  # Generate full CHANGELOG.md from all tags
  git-cliff --tag "v$version" --output CHANGELOG.md || return 1
  make release-notes || return 1
  check_changelog_heading CHANGELOG.md "$version"
}

# Commit what finalize_release_notes wrote; a no-op when a re-run changed nothing.
commit_release_changelog() {
  git add CHANGELOG.md "$RELEASE_NOTES_SWIFT" || return 1
  if [[ -f docs/CHANGELOG-archive.md ]]; then git add docs/CHANGELOG-archive.md || return 1; fi
  if ! git diff --cached --quiet; then
    git commit -m "chore(release): update CHANGELOG for $1"
  fi
}

if [[ "${KOUEN_FULL_CYCLE_LIB_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

usage() {
  cat <<'USAGE'
Usage:
  Scripts/full-cycle.sh [patch|minor|major|skip] [--version X.Y.Z] [--build N] [--no-bump] [-m <msg>] [-y|--yes]

Runs:
  1. Pre-build verification (swift build).
  2. Bump release metadata (skipped with --no-bump).
  3. Commit, push and merge into main.
  4. Generate the final CHANGELOG and in-app release notes.
  5. Build the production app and install to /Applications via install-graceful —
     preserves session state, and skips the daemon restart (keeping running tasks
     alive) when the IPC protocol didn't change. If it fails → roll back.
  6. Commit CHANGELOG + release notes, tag, push, GitHub release.
USAGE
}

NO_BUMP=0
BUMP_ARGS=()
COMMIT_MSG="${COMMIT_MESSAGE:-}"
AUTO_YES=0

while (($#)); do
  case "$1" in
    --no-bump|skip)
      NO_BUMP=1
      shift
      ;;
    patch|minor|major)
      BUMP_ARGS+=("$1")
      shift
      ;;
    --version)
      BUMP_ARGS+=("--version" "${2:?Missing value for --version}")
      shift 2
      ;;
    --build)
      BUMP_ARGS+=("--build" "${2:?Missing value for --build}")
      shift 2
      ;;
    --dry-run)
      BUMP_ARGS+=("--dry-run")
      shift
      ;;
    -m|--message)
      COMMIT_MSG="${2:?Missing value for -m/--message}"
      shift 2
      ;;
    --message=*)
      COMMIT_MSG="${1#*=}"
      shift
      ;;
    -y|--yes)
      AUTO_YES=1
      shift
      ;;
    -h|--help|help)
      usage
      exit 0
      ;;
    *)
      if [[ -z "$COMMIT_MSG" ]]; then
        COMMIT_MSG="$1"
      else
        echo "Unknown argument: $1" >&2
        usage >&2
        exit 2
      fi
      shift
      ;;
  esac
done

# A worktree release ends with `git pull` in the main checkout; check it is clean up front,
# before Step 3 merges to main, so a dirty checkout can't leave main merged but untagged.
if [[ "$(git rev-parse --git-dir)" == *"worktrees"* ]]; then
  main_repo="$(cd "$(dirname "$(git rev-parse --git-common-dir)")" && pwd)"
  # Refuse rather than discard any uncommitted edits in main, to synchronize main.
  if [[ -n "$(git -C "$main_repo" status --porcelain)" ]]; then
    echo "❌ Cannot release: main repo at $main_repo has uncommitted changes:" >&2
    git -C "$main_repo" status -s >&2
    echo "Commit or stash them there, then re-run." >&2
    exit 1
  fi
fi

rollback_version_bump() {
  git checkout -- \
    Apps/Kouen/Sources/KouenApp/Resources/Info.plist \
    Packages/KouenCore/Sources/KouenCore/KouenVersion.swift \
    "$RELEASE_NOTES_SWIFT" \
    CHANGELOG.md
  git checkout -- docs/CHANGELOG-archive.md 2>/dev/null || true
}

# Ask before build/version preparation: the release notes and release commit both use this
# message. Do not let an empty answer fall through to a later, confusing changelog failure.
if [[ -z "$COMMIT_MSG" && "$NO_BUMP" -eq 0 ]] \
  && [[ -n "$(git status --porcelain)" ]]; then
  if [[ "$AUTO_YES" -eq 1 || ! -t 0 ]]; then
    echo "❌ A commit message is required for uncommitted release work." >&2
    echo "Use: make start patch msg=\"fix: ...\"" >&2
    exit 2
  fi
  while [[ -z "$COMMIT_MSG" ]]; do
    read -erp "Commit message for uncommitted work (e.g. fix: ...): " COMMIT_MSG
    if [[ -z "$COMMIT_MSG" ]]; then
      echo "Commit message cannot be empty; it is needed for the release notes."
    fi
  done
fi

# Step 1: Pre-build verification — catch compile errors BEFORE bumping version.
echo ""
echo "▶ Step 1: Verifying build..."
if ! swift build 2>&1 | tail -3; then
  echo ""
  echo "❌ Build failed — fix errors before releasing."
  exit 1
fi
echo "✅ Build verified."

# Step 2: Bump version (skipped with --no-bump).
if [[ "$NO_BUMP" -eq 1 ]]; then
  echo ""
  echo "▶ Step 2: Skipping version bump (--no-bump)."
else
  echo ""
  echo "▶ Step 2: Bumping version..."
  if ! COMMIT_MESSAGE="$COMMIT_MSG" ./Scripts/prepare-release.sh "${BUMP_ARGS[@]}"; then
    echo ""
    echo "❌ Version bump failed — rolling back version files..."
    rollback_version_bump
    exit 1
  fi
fi

# Step 3: Commit, push, and merge into main — always via commit-push-merge.sh, whether
# run from a worktree or a plain checkout, on main or a feature branch. (Previously the
# plain-checkout path used commit-push.sh, whose "open a PR?" prompt only ever created
# the PR and never merged it — Step 5 below then tagged/pushed main regardless of the
# answer, so the prompt was a no-op either way. Unifying on the worktree path's
# always-actually-merge behavior fixes that.)
git_dir="$(git rev-parse --git-dir)"
prior_branch="$(git branch --show-current)"
cpm_args=()
ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Apps/Kouen/Sources/KouenApp/Resources/Info.plist 2>/dev/null || true)"
if [[ -z "$COMMIT_MSG" ]]; then
  COMMIT_MSG="chore(release): bump version (v${ver:-unknown})"
fi
if [[ -n "$ver" ]]; then
  # The bump already ran: a mismatch must undo it, not leave version files half-released.
  if ! check_commit_subject_version "$COMMIT_MSG" "$ver"; then
    rollback_version_bump
    exit 1
  fi
fi
cpm_args+=("-m" "$COMMIT_MSG")
if [[ "$AUTO_YES" -eq 1 ]]; then
  cpm_args+=("-y")
fi
./Scripts/commit-push-merge.sh "${cpm_args[@]}"

if [[ "$git_dir" == *"worktrees"* ]]; then
  common_dir="$(git rev-parse --git-common-dir)"
  main_repo="$(cd "$(dirname "$common_dir")" && pwd)"
  echo "Code merged to main."
  cd "$main_repo"
  git pull --ff-only origin main
elif [[ "$prior_branch" != "main" ]]; then
  echo "Code merged to main — syncing local checkout."
  git checkout main
  git pull --ff-only origin main
  git branch -d "$prior_branch" 2>/dev/null || true
fi


# Step 4: Final CHANGELOG + release notes, before the build so the app ships them.
# Every commit in the release exists by now, so git-cliff's output is final.
echo ""
echo "▶ Step 4: Generating CHANGELOG and release notes..."
NEW_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Apps/Kouen/Sources/KouenApp/Resources/Info.plist)"
TAG="v${NEW_VERSION}"
if ! finalize_release_notes "$NEW_VERSION"; then
  echo ""
  echo "❌ CHANGELOG / release notes generation failed — nothing was built or tagged."
  rollback_version_bump
  exit 1
fi

# Step 5: Build production app + install to /Applications.
# Build BEFORE tagging/releasing so a broken build never creates a public tag.
# Uses install-graceful (not `make install`): it builds before touching the running
# app/daemon, preserves workspace/session state instead of wiping it, and — when the
# IPC wire protocol didn't change (the common case) — skips restarting the daemon
# entirely, so PTYs and agent tasks running under it survive this release. It also
# safely hands off to a detached process when run from inside a Kouen pane, unlike
# `make install`'s unconditional `pkill -x Kouen` which would kill this very session.
echo ""
echo "▶ Step 5: Building production app and installing (graceful)..."
if ! Scripts/install-graceful.sh; then
  echo ""
  echo "❌ Production build failed — rolling back version bump..."
  rollback_version_bump
  echo "↩️  Version files restored. Fix the build and try again."
  exit 1
fi

# Step 6: Commit CHANGELOG + release notes, tag, GitHub release.
echo ""
echo "▶ Step 6: Creating GitHub release..."

# Generate release notes for this tag only (since previous tag).
# Range the previous tag against HEAD, not "$TAG": the tag is only created further
# down (git tag), so "${PREV_TAG}..${TAG}" resolves to a missing ref, git-cliff
# exits non-zero, and every release shipped the "Release vX.Y.Z" stub body instead
# of its real notes.
PREV_TAG="$(git tag --sort=-v:refname | grep -v "^${TAG}$" | head -1)"
if [[ -n "$PREV_TAG" ]]; then
  NOTES="$(git-cliff --tag "$TAG" "${PREV_TAG}..HEAD" --strip header 2>/dev/null)" || NOTES=""
else
  NOTES="$(git-cliff --tag "$TAG" --strip header 2>/dev/null)" || NOTES=""
fi
# git-cliff can also exit 0 with an empty body (e.g. only chore commits in range);
# an empty --notes would publish a blank release, so fall back to the stub.
[[ -n "$NOTES" ]] || NOTES="Release ${TAG}"
# GitHub release-notes body caps at 125000 chars — an empty/wrong PREV_TAG (e.g. a
# broken tag lookup) would silently dump full project history past that limit and
# 422 on every create/edit attempt below.
NOTES_LEN=$(echo -n "$NOTES" | wc -c | tr -d ' ')
if [[ $NOTES_LEN -gt 120000 ]]; then
  echo "⚠️  generated notes are ${NOTES_LEN} chars, over the safe limit — truncating"
  NOTES="$(echo "$NOTES" | head -c 119000)"$'\n\n'"...(truncated, see CHANGELOG.md for the rest)"
fi

commit_release_changelog "$TAG"

check_changelog_heading CHANGELOG.md "$NEW_VERSION"
check_commit_subject_version "$(git log -1 --pretty=%s)" "$NEW_VERSION"

if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  echo "❌ Tag $TAG already exists locally; refusing to move it." >&2
  exit 1
fi
remote_tag="$(git ls-remote --refs origin "refs/tags/$TAG")" || {
  echo "❌ Could not check whether tag $TAG exists on origin." >&2
  exit 1
}
if [[ -n "$remote_tag" ]]; then
  echo "❌ Tag $TAG already exists on origin; refusing to move it." >&2
  exit 1
fi
git tag "$TAG" -m "$TAG"
git push origin main
git push origin "refs/tags/$TAG"
# Errors are NOT swallowed here (previously 2>/dev/null on both attempts hid every
# failure — 20 releases went out with empty "Release vX.Y.Z" stub bodies over several
# weeks before anyone noticed, because nothing ever printed why). A create/edit
# failure is loud now but non-fatal: the tag/push already succeeded by this point, and
# the release can be fixed after the fact with `gh release edit "$TAG" --notes "..."`.
create_err="$(gh release create "$TAG" --title "$TAG" --notes "$NOTES" 2>&1 >/dev/null)"
if [[ $? -ne 0 ]]; then
  edit_err="$(gh release edit "$TAG" --title "$TAG" --notes "$NOTES" 2>&1 >/dev/null)"
  if [[ $? -ne 0 ]]; then
    echo "⚠️  GitHub release create AND edit both failed for $TAG:"
    echo "   create: $create_err"
    echo "   edit:   $edit_err"
    echo "   Fix manually with: gh release edit \"$TAG\" --notes \"\$(git-cliff <prev>..$TAG --strip header)\""
  fi
fi

echo ""
echo "✅ Full cycle complete. Version: $TAG"

# Check daemon status and prompt user if version mismatch exists
CLI_BIN="$HOME/Library/Application Support/Kouen/bin/kouen-cli"
if [[ -x "$CLI_BIN" ]]; then
  VER_JSON=$("$CLI_BIN" version --json 2>/dev/null || echo "")
  if [[ -n "$VER_JSON" ]]; then
    CLI_BUILD=$(echo "$VER_JSON" | grep -o '"cliBuild":[0-9]*' | cut -d: -f2 || true)
    DAEMON_BUILD=$(echo "$VER_JSON" | grep -o '"daemonBuild":[0-9]*' | cut -d: -f2 || true)
    DAEMON_VER=$(echo "$VER_JSON" | grep -o '"daemonVersion":"[^"]*"' | cut -d'"' -f4 || true)
    CLI_VER=$(echo "$VER_JSON" | grep -o '"cliVersion":"[^"]*"' | cut -d'"' -f4 || true)
    if [[ -n "$CLI_BUILD" && -n "$DAEMON_BUILD" && "$CLI_BUILD" != "$DAEMON_BUILD" ]]; then
      echo ""
      echo "⚠️  Daemon status check: Running daemon is on an older build"
      echo "   Daemon: v${DAEMON_VER} (build ${DAEMON_BUILD})"
      echo "   App:    v${CLI_VER} (build ${CLI_BUILD})"
      echo ""
      echo "   Restarting the daemon loads the new build but stops every process running in a"
      echo "   Kouen pane (agents included); tabs and layout come back."
      echo ""
      # `kouen-cli install` only copies the binaries; launchd must restart the daemon to load them.
      restart_daemon() {
        local daemon_log="$HOME/Library/Application Support/Kouen/logs/daemon.log"
        local log_start_line=0
        if [[ -f "$daemon_log" ]]; then
          log_start_line="$(wc -l < "$daemon_log" | tr -d ' ')"
        fi
        "$CLI_BIN" install >/dev/null
        "$CLI_BIN" flush-session-state >/dev/null 2>&1 || sleep 1
        launchctl kickstart -k "gui/$(id -u)/com.vit129.kouen.daemon"
        for _ in $(seq 1 20); do
          sleep 0.5
          NOW=$("$CLI_BIN" version --json 2>/dev/null | grep -o '"daemonBuild":[0-9]*' | cut -d: -f2 || true)
          if [[ "$NOW" == "$CLI_BUILD" ]]; then
            echo "   ✅ Daemon restarted on v${CLI_VER} (build ${CLI_BUILD})."
            sleep 3
            summarize_daemon_restore "$daemon_log" "$log_start_line" || true
            return 0
          fi
        done
        echo "   ❌ Daemon did not come back on build ${CLI_BUILD}; check: $CLI_BIN version"
        return 1
      }
      if [[ "$AUTO_YES" -eq 1 ]]; then
        restart_daemon
      elif [ -t 0 ]; then
        read -r -p "   Restart the daemon now? [Y/n]: " restart_choice
        case "$restart_choice" in
          [nN]|[nN][oO]) echo "   ⏭️  Skipped. Later: kouen-cli install && launchctl kickstart -k gui/\$(id -u)/com.vit129.kouen.daemon" ;;
          *) restart_daemon ;;
        esac
      else
        # No TTY and no --yes: likely an agent running inside a Kouen pane, which the restart would kill.
        echo "   👉 To load it: kouen-cli install && launchctl kickstart -k gui/\$(id -u)/com.vit129.kouen.daemon"
        echo "      (or re-run with --yes)"
      fi
    else
      echo "ℹ️  Daemon is up to date (v${CLI_VER} matches running daemon)."
    fi
  fi
fi
