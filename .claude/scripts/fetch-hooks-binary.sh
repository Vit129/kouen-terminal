#!/usr/bin/env bash
# Download the prebuilt aodd-hooks binary for this machine from the GitHub Release that matches this checkout's VERSION.
#   fetch-hooks-binary.sh <checkout dir> <destination file>
# Exit 0 with the binary written and its SHA-256 checked, or exit 1 with the reason on stderr (the installers then
# carry on without the binary). The repo comes from the checkout's origin remote, or AODD_RELEASE_REPO=owner/name.
set -euo pipefail

SRC="$1"; DEST="$2"
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) ASSET=aodd-hooks-darwin-arm64 ;;
  Darwin-x86_64) ASSET=aodd-hooks-darwin-x86_64 ;;
  Linux-x86_64) ASSET=aodd-hooks-linux-x86_64 ;;
  *) echo "no prebuilt aodd-hooks for $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
command -v curl >/dev/null 2>&1 || { echo "curl not found" >&2; exit 1; }

REPO="${AODD_RELEASE_REPO:-}"
if [ -z "$REPO" ]; then
  URL="$(git -C "$SRC" remote get-url origin 2>/dev/null || true)"
  REPO="$(printf '%s\n' "$URL" | sed -nE 's#.*github\.com[:/]([^/]+/[^/]+)$#\1#p' | sed 's/\.git$//')"
fi
[ -n "$REPO" ] || { echo "cannot tell the GitHub repo (no GitHub origin remote; set AODD_RELEASE_REPO=owner/name)" >&2; exit 1; }

TAG="v$(tr -d '[:space:]' < "$SRC/VERSION")"
BASE="https://github.com/$REPO/releases/download/$TAG"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
if ! curl -fsSL --max-time 120 "$BASE/$ASSET" -o "$TMP/$ASSET" || ! curl -fsSL --max-time 60 "$BASE/$ASSET.sha256" -o "$TMP/$ASSET.sha256"; then
  echo "download failed: $BASE/$ASSET (is the $TAG release published?)" >&2
  exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then CHECK="sha256sum -c"; else CHECK="shasum -a 256 -c"; fi
(cd "$TMP" && $CHECK "$ASSET.sha256" >/dev/null 2>&1) || { echo "checksum mismatch for $ASSET; not installed" >&2; exit 1; }
mkdir -p "$(dirname "$DEST")"
mv "$TMP/$ASSET" "$DEST"
chmod +x "$DEST"
echo "fetch   $ASSET from $BASE -> $DEST"
