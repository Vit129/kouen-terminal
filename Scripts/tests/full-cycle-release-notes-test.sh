#!/usr/bin/env bash
# Runs Scripts/full-cycle.sh end to end in a throwaway repo (every external command stubbed,
# origin is a local bare repo) and checks that the app is built from, and the tag contains,
# release notes matching the final CHANGELOG.md. Reproduces v4.30.7, where the last CHANGELOG
# rewrite reordered sections and added a commit link after the notes were generated.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir -p "$HOME" "$tmp/bin"
export PATH="$tmp/bin:$PATH" TEST_TMP="$tmp"

notes=Packages/KouenCore/Sources/KouenCore/ReleaseNotes/GeneratedReleaseNotes.swift
plist=Apps/Kouen/Sources/KouenApp/Resources/Info.plist

stub() { cat >"$1"; chmod +x "$1"; }
stub "$tmp/bin/swift" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
stub "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
stub "$tmp/bin/git-cliff" <<'STUB'
#!/usr/bin/env bash
[[ " $* " == *" --output "* ]] || { echo "- note"; exit 0; }
cat >CHANGELOG.md <<'CL'
# Changelog

## [4.30.7] - 2026-12-22

### Documentation
- Update test locations

### Fixed
- Draw images ([`45acbd6`](https://example.invalid/45acbd6))
CL
STUB
# The stand-in for the notes generator: the "notes" are the top CHANGELOG block itself.
stub "$tmp/bin/make" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == "release-notes" && -z "${FAIL_NOTES:-}" ]] || exit 1
awk '/^## \[/ { n++ } n == 1' CHANGELOG.md \
  >Packages/KouenCore/Sources/KouenCore/ReleaseNotes/GeneratedReleaseNotes.swift
STUB

new_repo() {
  local repo="$tmp/$1"
  git init -q --bare -b main "$repo.git"
  git init -q -b main "$repo"
  cd "$repo"
  mkdir -p Scripts docs "$(dirname "$notes")" "$(dirname "$plist")"
  cp "$ROOT/Scripts/full-cycle.sh" Scripts/
  stub Scripts/commit-push-merge.sh <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  # Records the notes the production app would be compiled from.
  stub Scripts/install-graceful.sh <<'STUB'
#!/usr/bin/env bash
cp Packages/KouenCore/Sources/KouenCore/ReleaseNotes/GeneratedReleaseNotes.swift "$TEST_TMP/built-notes"
STUB
  /usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 4.30.7' "$plist" >/dev/null
  printf '# Changelog\n\n## [4.30.7] - 2026-12-22\n\n### Fixed\n- Draw images\n' >CHANGELOG.md
  awk '/^## \[/ { n++ } n == 1' CHANGELOG.md >"$notes"
  echo "# Changelog Archive" >docs/CHANGELOG-archive.md
  echo "// version" >Packages/KouenCore/Sources/KouenCore/KouenVersion.swift
  git add Scripts docs CHANGELOG.md Apps Packages
  git commit -q -m init
  git tag v4.30.6
  git remote add origin "$repo.git"
  git push -q origin main
  rm -f "$tmp/built-notes"
}

fail=0
check() {
  local label="$1"
  shift
  "$@" || { echo "FAIL ($label)"; fail=1; }
}
release() {
  bash Scripts/full-cycle.sh --no-bump -y -m "fix: x" </dev/null >"$tmp/out.log" 2>&1 || { cat "$tmp/out.log"; return 1; }
}
tagged_notes_match() {
  git show "v4.30.7:CHANGELOG.md" | awk '/^## \[/ { n++ } n == 1' >"$tmp/expected"
  git show "v4.30.7:$notes" | diff "$tmp/expected" - >/dev/null
}
built_matches_tag() { git show "v4.30.7:$notes" | diff "$tmp/built-notes" - >/dev/null; }

# Release from a plain checkout, then from a worktree (the script then works in main).
for mode in plain worktree; do
  new_repo "$mode"
  if [[ "$mode" == worktree ]]; then
    git worktree add -q -b feat "$tmp/wt"
    cd "$tmp/wt"
  fi
  check "$mode: release succeeds" release
  cd "$tmp/$mode"
  check "$mode: tagged notes match tagged CHANGELOG" tagged_notes_match
  check "$mode: built app matches tagged notes" built_matches_tag
  check "$mode: nothing left uncommitted" test -z "$(git status --porcelain --untracked-files=no)"
done

# Notes generation fails: stop before the build and the tag, leave the tree clean.
new_repo failing
if FAIL_NOTES=1 release; then echo "FAIL (failing notes: release should exit non-zero)"; fail=1; fi
check "failing notes: no tag" test -z "$(git tag -l v4.30.7)"
check "failing notes: no build" test ! -e "$tmp/built-notes"
check "failing notes: tree restored" test -z "$(git status --porcelain)"

[ "$fail" = 0 ] && echo "PASS"
exit "$fail"
