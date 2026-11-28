#!/bin/sh
set -eu

# Manual/local equivalent of the "bump-homebrew-tap" job in
# .github/workflows/release.yml. Use this if you want to bump the cask
# without waiting on CI, or while testing before the tap repo's automation
# is wired up.
#
# Usage:
#   ./scripts/bump_cask.sh <path-to-local-homebrew-tap-checkout> [version] [sha256]
#
# With no version/sha256 given, reads dist/release.env (written by
# scripts/release.sh's most recent run).

TAP_DIR=${1:?usage: bump_cask.sh <path-to-homebrew-tap-checkout> [version] [sha256]}
REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CASK_FILE="$TAP_DIR/Casks/mac-voice.rb"

if [ "${2-}" ] && [ "${3-}" ]; then
  VERSION="$2"
  SHA256="$3"
else
  RELEASE_ENV="$REPO_ROOT/dist/release.env"
  [ -f "$RELEASE_ENV" ] || { echo "ERROR: no version/sha256 given and $RELEASE_ENV doesn't exist. Run scripts/release.sh first." >&2; exit 1; }
  # Parsed, not sourced: ZIP_PATH in this file can contain spaces, which
  # `. "$RELEASE_ENV"` would word-split on.
  VERSION=$(sed -n 's/^VERSION=//p' "$RELEASE_ENV")
  SHA256=$(sed -n 's/^SHA256=//p' "$RELEASE_ENV")
fi

[ -f "$CASK_FILE" ] || { echo "ERROR: $CASK_FILE not found. Is $TAP_DIR really your homebrew-tap checkout?" >&2; exit 1; }

echo "==> Bumping $CASK_FILE to version $VERSION"
sed -i '' -E "s/version \"[^\"]*\"/version \"$VERSION\"/" "$CASK_FILE"
sed -i '' -E "s/sha256 \"[^\"]*\"/sha256 \"$SHA256\"/" "$CASK_FILE"

echo "==> Done. Review the diff, then commit and push from $TAP_DIR:"
echo "    cd '$TAP_DIR' && git diff && git add Casks/mac-voice.rb && git commit -m 'mac-voice $VERSION' && git push"
