#!/bin/sh
set -eu

# Builds MacVoice.app, signs it, and zips it for a GitHub Release / Homebrew
# cask. Shares its signing logic with create_dmg.sh on purpose: whichever
# codesigning identity is installed on this machine is what gets used.
#
#   - No Apple Developer ID installed (today): ad-hoc signs only
#     (`codesign --sign -`), same as create_dmg.sh's fallback path. No
#     entitlements, no hardened runtime, no notarization.
#   - A Developer ID Application cert installed (later): signs with it,
#     hardened runtime + entitlements, and notarizes automatically if a
#     `notarytool` keychain profile also exists. No script change needed
#     when that day comes — see doc/RELEASING.md.
#
# SECURITY NOTE (read this before you ship): an ad-hoc-signed, unnotarized
# app is NOT quarantine-exempt. Homebrew will still download it with the
# quarantine flag set, and macOS Gatekeeper will show "cannot be opened" /
# "unidentified developer" on first launch, by design. This script does not
# strip that quarantine flag, and does not weaken Gatekeeper in any way -
# users must explicitly approve the app once (System Settings -> Privacy &
# Security -> Open Anyway, or `xattr -cr`). See the cask's `caveats` block.
#
# Also: an ad-hoc signature is a hash of the binary itself, so it is
# DIFFERENT on every build. macOS ties Microphone/Accessibility grants to
# the signing identity, so users will be asked to re-grant both permissions
# after every update until this is signed with a real Developer ID.

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DIST_DIR="$REPO_ROOT/dist"
APP_BUNDLE="$DIST_DIR/MacVoice.app"
ZIP_FILE="$DIST_DIR/MacVoice.zip"
RELEASE_ENV_FILE="$DIST_DIR/release.env"
PATCHED_INFO_PLIST="$DIST_DIR/VoiceTypingApp-Info.plist"

# --- 1. Resolve the version being released -----------------------------
# Priority: explicit $1 arg > $RELEASE_VERSION env (CI sets this from the
# git tag) > the version already committed in Resources/Info.plist.
CURRENT_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$REPO_ROOT/Resources/VoiceTypingApp-Info.plist")
VERSION="${1:-${RELEASE_VERSION:-$CURRENT_VERSION}}"
VERSION="${VERSION#v}" # tags look like "v1.0.0"; the cask wants "1.0.0"
echo "==> Releasing version $VERSION"

# --- 2. Determine code signing identity, exactly like create_dmg.sh ----
APPLE_DEV_ID=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application:" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)
SIGNING_IDENTITY=${MACVOICE_CODESIGN_IDENTITY:-$APPLE_DEV_ID}

echo "==> Building optimized universal (arm64 + x86_64) Release binary..."
cd "$REPO_ROOT"
swift build -c release --arch arm64 --arch x86_64 --product VoiceTypingApp
BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/VoiceTypingApp"
ARCHS="$(lipo -archs "$BIN_PATH")"
echo "--> Architectures: $ARCHS"
case " $ARCHS " in *" arm64 "*) ;; *) echo "ERROR: missing arm64 in universal binary, got: $ARCHS" >&2; exit 1 ;; esac
case " $ARCHS " in *" x86_64 "*) ;; *) echo "ERROR: missing x86_64 in universal binary, got: $ARCHS" >&2; exit 1 ;; esac

echo "==> Packaging MacVoice.app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/VoiceTypingApp"
chmod +x "$APP_BUNDLE/Contents/MacOS/VoiceTypingApp"
strip -x "$APP_BUNDLE/Contents/MacOS/VoiceTypingApp"

# Patch a throwaway copy of Info.plist with the release version so the
# shipped bundle's version matches the git tag; never edit the tracked file.
cp "$REPO_ROOT/Resources/VoiceTypingApp-Info.plist" "$PATCHED_INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PATCHED_INFO_PLIST"
# Keep CFBundleVersion in step too - left alone it stays frozen at whatever
# was last committed (currently "7"), identical across every future release
# regardless of actual version, which is confusing for anything that reads
# it (crash reports, `mdls`, support requests).
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$PATCHED_INFO_PLIST"
cp "$PATCHED_INFO_PLIST" "$APP_BUNDLE/Contents/Info.plist"
cp "$REPO_ROOT/Brand/Exports/MacVoice.icns" "$APP_BUNDLE/Contents/Resources/MacVoice.icns"
cp "$REPO_ROOT/Brand/Exports/macvoice-menubar-36.png" "$APP_BUNDLE/Contents/Resources/MacVoiceMenuBar.png"

# Strip any extended attributes/quarantine this checkout happens to carry
# before signing (signing a quarantined file is fine, but a clean input is
# easier to reason about). This has no effect on what Homebrew applies to
# the file IT downloads later - that quarantine is reapplied by the
# downloading machine and is untouched by this script.
xattr -cr "$APP_BUNDLE"

echo "==> Signing MacVoice.app..."
if [ -n "$SIGNING_IDENTITY" ]; then
  echo "--> Signing with Apple Developer ID: $SIGNING_IDENTITY"
  codesign --force --deep --options runtime --timestamp \
    --entitlements "$REPO_ROOT/Resources/MacVoice.entitlements" \
    --sign "$SIGNING_IDENTITY" "$APP_BUNDLE"
else
  echo "--> No Developer ID certificate found. Ad-hoc signing (unsigned for Gatekeeper purposes)."
  echo "--> Users WILL see an 'unidentified developer' warning on first launch. This is expected."
  codesign --force --deep --sign - "$APP_BUNDLE"
fi

echo "==> Verifying signature..."
codesign --verify --verbose "$APP_BUNDLE"

echo "==> Zipping for distribution..."
rm -f "$ZIP_FILE"
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_FILE"

SHA256=$(shasum -a 256 "$ZIP_FILE" | awk '{print $1}')

if [ -n "$SIGNING_IDENTITY" ]; then
  NOTARY_KEYCHAIN_PROFILE=${MACVOICE_NOTARY_PROFILE:-macvoice-notarize}
  if xcrun notarytool history --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" >/dev/null 2>&1; then
    echo "==> Submitting zip to Apple Notary Service..."
    xcrun notarytool submit "$ZIP_FILE" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait
    # Stapling a .zip is not supported; staple the .app, then re-zip so the
    # staple travels with the download.
    xcrun stapler staple "$APP_BUNDLE"
    rm -f "$ZIP_FILE"
    ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_FILE"
    SHA256=$(shasum -a 256 "$ZIP_FILE" | awk '{print $1}')
  else
    echo "--> No notarytool keychain profile '$NOTARY_KEYCHAIN_PROFILE' found; skipping notarization."
  fi
fi

{
  echo "VERSION=$VERSION"
  echo "ZIP_PATH=$ZIP_FILE"
  echo "SHA256=$SHA256"
} > "$RELEASE_ENV_FILE"

echo ""
echo "=================================================="
echo "  MacVoice release build complete"
echo "  Version : $VERSION"
echo "  Zip     : $ZIP_FILE ($(du -sh "$ZIP_FILE" | awk '{print $1}'))"
echo "  SHA-256 : $SHA256"
echo "  (also written to $RELEASE_ENV_FILE for CI to read)"
echo "=================================================="
