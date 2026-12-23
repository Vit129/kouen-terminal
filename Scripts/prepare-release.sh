#!/usr/bin/env bash
# Bump local release metadata only. This intentionally does not build, commit,
# push, tag, or dispatch the signed GitHub release workflow.
#
# Usage:
#   Scripts/prepare-release.sh
#   Scripts/prepare-release.sh patch|minor|major
#   Scripts/prepare-release.sh --version X.Y.Z [--build N]
#   Scripts/prepare-release.sh --dry-run
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

INFO_PLIST="Apps/Kouen/Sources/KouenApp/Resources/Info.plist"
KOUEN_VERSION_SWIFT="Packages/KouenCore/Sources/KouenCore/KouenVersion.swift"
RELEASE_NOTES_SWIFT="Packages/KouenCore/Sources/KouenCore/ReleaseNotes/GeneratedReleaseNotes.swift"

plist_version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFO_PLIST")"
plist_build="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$INFO_PLIST")"
cl_version="$(grep -m1 -oE '^## \[[^]]+\]' CHANGELOG.md | sed -E 's/^## \[(.+)\]$/\1/')"
version=""
build=""
dry_run=0

usage() {
  cat <<'USAGE'
Usage:
  Scripts/prepare-release.sh [patch|minor|major] [options]

Options:
  --version X.Y.Z  Set an explicit marketing version.
  --build N        Set a build number greater than all recorded builds.
  --dry-run        Print the planned metadata changes without editing files.
  -h, --help       Show this help.
USAGE
}

next_semver() {
  local kind="$1"
  local major minor patch
  IFS='.' read -r major minor patch <<< "$plist_version"
  case "$kind" in
    patch) printf '%s.%s.%s\n' "$major" "$minor" "$((patch + 1))" ;;
    minor) printf '%s.%s.0\n' "$major" "$((minor + 1))" ;;
    major) printf '%s.0.0\n' "$((major + 1))" ;;
    *) echo "Unknown version bump: $kind" >&2; exit 2 ;;
  esac
}

while (($#)); do
  case "$1" in
    patch|minor|major)
      version="$(next_semver "$1")"
      shift
      ;;
    --version)
      version="${2:?Missing value for --version}"
      shift 2
      ;;
    --build)
      build="${2:?Missing value for --build}"
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

echo ""
echo "Info.plist version/build: $plist_version ($plist_build)"
echo "CHANGELOG.md top version:  $cl_version"
echo ""

if [[ -z "$version" ]]; then
  if [[ "$cl_version" != "Unreleased" && "$cl_version" != "$plist_version" ]]; then
    version="$cl_version"
  else
    IFS='.' read -r major minor patch <<< "$plist_version"
    next_patch="$major.$minor.$((patch + 1))"
    next_minor="$major.$((minor + 1)).0"
    next_major="$((major + 1)).0.0"
    if [[ ! -t 0 ]]; then
      version="$next_patch"
      echo "No TTY available; defaulting to patch bump ($plist_version -> $version)."
    else
      options=("patch ($plist_version -> $next_patch)" "minor ($plist_version -> $next_minor)" "major ($plist_version -> $next_major)")
      values=("$next_patch" "$next_minor" "$next_major")
      selected=0

      # Hide cursor
      tput civis 2>/dev/null || true

      display_menu() {
        # Move cursor up to redraw
        if [[ ${1:-0} -eq 1 ]]; then printf '\033[%dA' "${#options[@]}"; fi
        for i in "${!options[@]}"; do
          if [[ $i -eq $selected ]]; then
            printf '\r\033[K  \033[1;36m❯ %s\033[0m\n' "${options[$i]}"
          else
            printf '\r\033[K    %s\n' "${options[$i]}"
          fi
        done
      }

      echo "Select version bump:"
      display_menu 0

      while true; do
        IFS= read -rsn1 key
        case "$key" in
          $'\x1b')
            read -rsn2 key
            case "$key" in
              '[A') selected=$(( (selected - 1 + ${#options[@]}) % ${#options[@]} )); display_menu 1 ;;
              '[B') selected=$(( (selected + 1) % ${#options[@]} )); display_menu 1 ;;
            esac
            ;;
          '') break ;;  # Enter
        esac
      done

      tput cnorm 2>/dev/null || true
      version="${values[$selected]}"
      echo ""
      echo "✅ Selected: ${options[$selected]}"
    fi
  fi
fi

if [[ ! "$version" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]]; then
  echo "Version must look like X.Y.Z: $version" >&2
  exit 2
fi

# CFBundleVersion must strictly increase across the project's whole history, not just
# against the current plist. Build is a monotonic identity, not a cosmetic counter:
# DaemonStats.isStale compares it with `!=` (so a rollback counts as stale, not just a
# downgrade), SurfaceRegistry keys the version banner on `lastSeen != build`, and
# DoctorRunner reports a daemon/CLI build mismatch as a problem. Once 295 has shipped,
# a later 257 is still below it — the number stops ordering releases, and the next
# release has to jump above 295 anyway. v4.22.6 went 295 -> 256 this way, and comparing
# only against the plist would have let v4.22.7 go 256 -> 257, still below 295.
historical_build="$(git log -p --format= -- "$INFO_PLIST" | awk '
  /<key>CFBundleVersion<\/key>/ { capture=1; next }
  capture && /^[ +-][[:space:]]*<string>[0-9]+<\/string>/ {
    value=$0; sub(/^.*<string>/, "", value); sub(/<\/string>.*$/, "", value)
    if (value+0 > max) max=value+0
    next
  }
  capture { capture=0 }
  END { print max+0 }
')"
max_build="$plist_build"
if (( historical_build > max_build )); then max_build="$historical_build"; fi

if [[ -z "$build" ]]; then
  next_build=$((max_build + 1))
  if [[ -n "${AUTO_YES:-}" || "${CI:-}" == "1" || "${NON_INTERACTIVE:-}" == "1" ]]; then
    build="$next_build"
    echo "Auto-yes / CI mode: defaulting build number to $build."
  elif [[ -t 0 ]]; then
    while true; do
      read -erp "Build number for $version [$next_build] (Enter keeps default): " build_input
      build="${build_input:-$next_build}"
      if [[ "$build" =~ ^[0-9]+$ ]]; then
        break
      fi
      echo "Build number must be numeric. Enter a number or press Enter for $next_build."
      echo "Pass the commit message earlier with: make start patch msg=\"fix: ...\""
    done
  else
    build="$next_build"
    echo "No TTY available; defaulting build number to $build."
  fi
fi

if [[ ! "$build" =~ ^[0-9]+$ ]]; then
  echo "Build must be numeric: $build" >&2
  exit 2
fi

if (( 10#$build <= max_build )); then
  echo "Build must be greater than the highest recorded build ($max_build): $build" >&2
  echo "Use the default (build+1) or pass a higher --build N." >&2
  exit 2
fi

echo ""
echo "Release metadata plan:"
echo "  version: $plist_version -> $version"
echo "  build:   $plist_build -> $build"
echo ""

run() {
  echo "+ $*"
  if [[ "$dry_run" == "0" ]]; then
    "$@"
  fi
}

# Build the changelog block before touching any file, so a release with nothing to list stops
# here instead of leaving a half-applied bump. It comes from the real unreleased commits so
# `make release-notes` (the in-app What's New) lists them. A placeholder here shipped "Release
# version bump" as the whole changelog in v4.20.16. full-cycle rewrites CHANGELOG.md and the
# notes again before its production build, but a manual release uses these as they are.
# COMMIT_MESSAGE is the commit full-cycle will make after this script, so its work is listed too.
tmp_block=""
if [[ "$cl_version" != "$version" ]]; then
  tmp_block="$(mktemp)"
  if command -v git-cliff >/dev/null 2>&1; then
    cliff_args=("$(git describe --tags --abbrev=0)..HEAD" --tag "v$version" --strip header)
    if [[ -n "${COMMIT_MESSAGE:-}" ]]; then
      cliff_args+=(--with-commit "$COMMIT_MESSAGE")
    fi
    # A commit that does not exist yet has no hash, so drop its empty link.
    git-cliff "${cliff_args[@]}" 2>/dev/null \
      | sed -E -e '/./,$!d' -e 's/ \(\[``\]\([^)]*\)\)$//' > "$tmp_block" || true
    # Uncommitted work is filed by git-cliff under [Unreleased], leaving the version heading empty.
    # Move the entries under the version heading so `make release-notes` finds the bullets.
    if grep -q '^## \[Unreleased\]' "$tmp_block"; then
      awk -v v="$version" -v d="$(date +%Y-%m-%d)" '
        /^## \[Unreleased\]/ { print "## [" v "] - " d; next }
        index($0, "## [" v "]") == 1 { next }
        { print }' "$tmp_block" > "$tmp_block.fixed" && mv "$tmp_block.fixed" "$tmp_block"
    fi
    if ! grep -q '^- ' "$tmp_block"; then
      rm -f "$tmp_block"
      echo "error: no feat/fix/refactor/perf/docs commits since the last tag, so v$version has no release notes." >&2
      echo "Pass a release-note commit message with -m or make start patch msg=\"fix: ...\". Nothing was changed." >&2
      exit 1
    fi
  else
    cat <<EOF > "$tmp_block"
## [$version] - $(date +%Y-%m-%d)

### Added
- Release version bump to v$version.
EOF
  fi
fi

run /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$INFO_PLIST"
run /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$INFO_PLIST"

if [[ "$dry_run" == "0" ]]; then
  tmp="$(mktemp)"
  sed -E \
    -e "s/public static let short = \"[^\"]+\"/public static let short = \"$version\"/" \
    -e "s/public static let build = [0-9]+/public static let build = $build/" \
    "$KOUEN_VERSION_SWIFT" > "$tmp"
  mv "$tmp" "$KOUEN_VERSION_SWIFT"
else
  echo "+ update $KOUEN_VERSION_SWIFT short=$version build=$build"
fi

if [[ "$cl_version" != "$version" ]]; then
  echo ""
  echo "CHANGELOG.md top entry is [$cl_version], not [$version]."
  if [[ "$dry_run" == "0" ]]; then
    echo "Prepending new release block to CHANGELOG.md..."
    tmp_cl="$(mktemp)"
    awk -v block_file="$tmp_block" '
      BEGIN { inserted = 0 }
      /^## \[/ && !inserted {
        while ((getline line < block_file) > 0) {
          print line
        }
        close(block_file)
        print ""
        inserted = 1
      }
      { print }
    ' CHANGELOG.md > "$tmp_cl"
    mv "$tmp_cl" CHANGELOG.md
    rm "$tmp_block"
    cl_version="$version"
  else
    rm -f "$tmp_block"
    echo "+ would prepend new release block to CHANGELOG.md for $version"
  fi
fi

echo ""
echo "Regenerating release notes from CHANGELOG.md [$version]..."
run make release-notes

echo ""
echo "Changed release files:"
git --no-pager diff -- "$INFO_PLIST" "$KOUEN_VERSION_SWIFT" "$RELEASE_NOTES_SWIFT" CHANGELOG.md || true

echo ""
echo "Release metadata prepared. Next:"
echo "  Scripts/commit-push-merge.sh"
echo "  make prod              # repo-root production build"
echo "  make install-graceful  # manual /Applications install only"
