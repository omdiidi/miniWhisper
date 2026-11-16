#!/usr/bin/env bash
# build-client-local.sh — Build WisprAlt.app for personal use.
#
# Needs only the Command Line Tools. Signs with your Apple Development identity
# (free: Xcode → Settings → Accounts → any Apple ID) when there is one, else
# ad-hoc (works, but launch at login cannot register).
#
# For distribution to other users, see build-client.sh (requires Developer ID).
#
# Usage:
#   ./scripts/build-client-local.sh
#
#   # Override identity when multiple Apple Development certs exist:
#   SIGN_IDENTITY="Apple Development: you@example.com (TEAMID)" ./scripts/build-client-local.sh
#
# Output:
#   client/build/WisprAlt.app   (Apple-Development-signed, runnable via right-click → Open)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CLIENT_DIR="$REPO_ROOT/client"
BUILD_DIR="$CLIENT_DIR/build"
APP_PATH="$BUILD_DIR/WisprAlt.app"

# Detect arch — supports both Apple Silicon and Intel hosts. SPM emits the
# binary under .build/<triple>/release/. Fall back to whichever directory
# exists (or fail explicitly if neither does).
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
    arm64)  SPM_TRIPLE="arm64-apple-macosx" ;;
    x86_64) SPM_TRIPLE="x86_64-apple-macosx" ;;
    *)
        echo "ERROR: unsupported host arch '$HOST_ARCH' — expected arm64 or x86_64" >&2
        exit 1
        ;;
esac

cd "$CLIENT_DIR"

# ── Step 1: SPM build ─────────────────────────────────────────────────────────
echo "Step 1/4: swift build -c release..."
# --disable-keychain: every dependency is public, and SwiftPM's default credential
# lookup reads any saved github.com Keychain item, which can block on a hidden
# "allow access" dialog and hang an unattended (agent) install.
swift build -c release --disable-keychain

EXEC_PATH="$CLIENT_DIR/.build/$SPM_TRIPLE/release/WisprAlt"
SPARKLE_PATH="$CLIENT_DIR/.build/$SPM_TRIPLE/release/Sparkle.framework"

if [[ ! -x "$EXEC_PATH" ]]; then
    echo "ERROR: build did not produce $EXEC_PATH (host arch: $HOST_ARCH)" >&2
    exit 1
fi

if [[ ! -d "$SPARKLE_PATH" ]]; then
    echo "ERROR: Sparkle.framework not found at $SPARKLE_PATH" >&2
    echo "       SPM did not link Sparkle — check Package.swift dependencies." >&2
    exit 1
fi

# ── Step 2: Assemble .app bundle ──────────────────────────────────────────────
echo "Step 2/4: Assembling $APP_PATH..."
rm -rf "$BUILD_DIR"
mkdir -p "$APP_PATH/Contents/MacOS" \
         "$APP_PATH/Contents/Resources" \
         "$APP_PATH/Contents/Frameworks"

# ditto with --norsrc --noextattr keeps xattrs/resource forks out, which would
# otherwise cause codesign to refuse the bundle.
ditto --norsrc --noextattr "$EXEC_PATH" "$APP_PATH/Contents/MacOS/WisprAlt"
ditto --norsrc --noextattr "$CLIENT_DIR/WisprAlt/Info.plist" "$APP_PATH/Contents/Info.plist"
ditto --norsrc --noextattr "$SPARKLE_PATH" "$APP_PATH/Contents/Frameworks/Sparkle.framework"

# The app's update check polls this clone's GitHub releases (owner/name from
# `origin`, or WISPRALT_RELEASE_REPO). A non-GitHub clone gets no key and skips it.
RELEASE_REPO="${WISPRALT_RELEASE_REPO:-}"
if [[ -z "$RELEASE_REPO" ]]; then
    ORIGIN="$(git -C "$CLIENT_DIR" remote get-url origin 2>/dev/null || true)"
    RELEASE_REPO="$(printf '%s' "$ORIGIN" | sed -nE 's#^.*github\.com[:/]([^/]+/[^/]+)$#\1#p' | sed 's#\.git$##')"
fi
if [[ -n "$RELEASE_REPO" ]]; then
    /usr/libexec/PlistBuddy -c "Add :WisprAltReleaseRepo string $RELEASE_REPO" \
        "$APP_PATH/Contents/Info.plist"
fi
# The clone commit, so `wispralt setup|update --client` can tell an old build of the
# same version from this one.
SOURCE_COMMIT="$(git -C "$CLIENT_DIR" rev-parse HEAD 2>/dev/null || true)"
if [[ -n "$SOURCE_COMMIT" ]]; then
    /usr/libexec/PlistBuddy -c "Add :WisprAltSourceCommit string $SOURCE_COMMIT" \
        "$APP_PATH/Contents/Info.plist"
fi

# Compile the asset catalog with actool. SPM does NOT auto-run actool on .xcassets
# resources — it just copies the directory raw. We compile manually so the bundle
# ships a proper Assets.car.
ASSETS_SRC="$CLIENT_DIR/WisprAlt/Resources/Assets.xcassets"
if [[ ! -d "$ASSETS_SRC" ]]; then
    echo "ERROR: $ASSETS_SRC missing. Run scripts/build-icon.sh first to generate the source." >&2
    exit 1
fi
ACTOOL_TMP="$(mktemp -d)"
trap "rm -rf '$ACTOOL_TMP'" EXIT
mkdir -p "$APP_PATH/Contents/Resources"
if xcrun --find actool >/dev/null 2>&1; then
    xcrun actool \
        --compile "$ACTOOL_TMP" \
        --platform macosx \
        --minimum-deployment-target 14.0 \
        --app-icon AppIcon \
        --output-partial-info-plist "$ACTOOL_TMP/AppIcon-info.plist" \
        "$ASSETS_SRC" >&2 || { echo "ERROR: actool failed to compile $ASSETS_SRC into Assets.car." >&2; exit 1; }
    if [[ ! -f "$ACTOOL_TMP/Assets.car" ]]; then
        echo "ERROR: actool ran but did not produce Assets.car." >&2
        exit 1
    fi
    cp "$ACTOOL_TMP/Assets.car" "$APP_PATH/Contents/Resources/Assets.car"
    echo "  Compiled + copied Assets.car"
else
    # Command Line Tools only (no Xcode, so no actool): the catalog holds just the app
    # icon, so build AppIcon.icns with iconutil (part of macOS) and name it in Info.plist.
    ICONSET="$ACTOOL_TMP/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for f in "$ASSETS_SRC"/AppIcon.appiconset/icon_*.png; do
        name="$(basename "$f" .png)"           # icon_16 or icon_16@2x
        size="${name#icon_}"; size="${size%@2x}"
        suffix=""; [[ "$name" == *@2x ]] && suffix="@2x"
        cp "$f" "$ICONSET/icon_${size}x${size}${suffix}.png"
    done
    iconutil -c icns "$ICONSET" -o "$APP_PATH/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP_PATH/Contents/Info.plist" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile AppIcon" "$APP_PATH/Contents/Info.plist"
    echo "  No actool (Command Line Tools only): built AppIcon.icns with iconutil"
fi

xattr -cr "$APP_PATH"

# Add the @executable_path/../Frameworks rpath so the bundled Sparkle.framework
# resolves at runtime. Swift Package Manager's executable target doesn't add
# this by default — without it, dyld fails with "Library not loaded:
# @rpath/Sparkle.framework/Versions/B/Sparkle" on launch.
#
# Idempotent: if the rpath is already present (re-running over an existing
# build), install_name_tool errors with "would duplicate path" — we treat
# that one specific message as success. Any other failure is fatal so we
# don't ship a bundle that crashes at launch.
INSTALL_NAME_OUTPUT="$(install_name_tool -add_rpath '@executable_path/../Frameworks' \
    "$APP_PATH/Contents/MacOS/WisprAlt" 2>&1 || true)"
if [[ -n "$INSTALL_NAME_OUTPUT" ]]; then
    if echo "$INSTALL_NAME_OUTPUT" | grep -q "would duplicate path"; then
        echo "  rpath already present — skipping (idempotent)."
    else
        echo "ERROR: install_name_tool failed: $INSTALL_NAME_OUTPUT" >&2
        exit 1
    fi
fi

# Verify the rpath actually wound up in the binary. Catches the case where
# install_name_tool silently no-ops on a write-protected or pre-stripped binary.
if ! otool -l "$APP_PATH/Contents/MacOS/WisprAlt" \
        | grep -A2 LC_RPATH \
        | grep -q '@executable_path/../Frameworks'; then
    echo "ERROR: rpath @executable_path/../Frameworks missing after install_name_tool" >&2
    echo "       The bundle would fail at launch with a dyld error." >&2
    exit 1
fi
xattr -cr "$APP_PATH"

# ── Step 3: Apple Development sign with entitlements ─────────────────────────
# `--deep` recursively re-signs Sparkle.framework with the same identity
# in a single pass. Apple has deprecated `--deep` for distribution builds, but
# it's the simplest path for local builds and avoids stale-xattr issues that
# occur when signing nested bundles independently.
#
# Pipefail (set -o pipefail via `set -euo pipefail` above) ensures the script
# fails if codesign fails — `tee` preserves output without masking exit codes.
#
# Prefer an Apple Development identity (free, from Xcode → Settings → Accounts → any Apple ID):
# SMAppService.mainApp.register() needs it (Apple Developer Forums thread 799910). With none,
# the build falls back to ad-hoc signing (SIGN_IDENTITY=-), below.
# Multiple identities trigger an explicit-disambiguation error; set SIGN_IDENTITY env var
# to override.

# Find ALL Apple Development identities. security find-identity output looks like:
#   1) <SHA1HASH> "Apple Development: user@example.com (TEAMID)"
APPLE_DEV_IDENTITIES="$(security find-identity -v -p codesigning \
    | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p')"

NUM_IDENTITIES="$(printf '%s\n' "$APPLE_DEV_IDENTITIES" | grep -c 'Apple Development:' || true)"

if [ "$NUM_IDENTITIES" -eq 0 ] && [ -z "${SIGN_IDENTITY:-}" ]; then
    # No certificate: sign ad-hoc so a new Mac can build with the Command Line
    # Tools alone. The app works; two things differ (docs/SETUP-CLIENT.md):
    # launch at login cannot register (SMAppService refuses ad-hoc, Apple
    # Developer Forums thread 799910; the app logs it and carries on), and
    # macOS ties the three permissions to this exact build, so each rebuild
    # needs them granted again (`wispralt setup|update --client` resets them).
    cat >&2 <<'EOM'
NOTE: no Apple Development identity found, so the app is signed ad-hoc.
  It works, but "Launch at login" stays off, and each rebuild asks for the
  three macOS permissions again. For a stable signature: Xcode > Settings >
  Accounts > add any Apple ID, then rebuild.
EOM
    SIGN_IDENTITY="-"
fi

if [ "$NUM_IDENTITIES" -gt 1 ] && [ -z "${SIGN_IDENTITY:-}" ]; then
    cat >&2 <<EOM
ERROR: Multiple Apple Development identities found. Set SIGN_IDENTITY explicitly:

$APPLE_DEV_IDENTITIES

Example:
  SIGN_IDENTITY="Apple Development: you@example.com (TEAMID)" bash $0
EOM
    exit 1
fi

# Single identity OR explicit override via SIGN_IDENTITY env var.
SIGN_IDENTITY="${SIGN_IDENTITY:-$(printf '%s' "$APPLE_DEV_IDENTITIES" | head -1)}"
echo "Step 3/4: Codesigning with '$SIGN_IDENTITY'..."

# Strip Apple metadata. Real-identity signing (unlike ad-hoc) refuses to
# sign bundles with resource-fork / FinderInfo xattrs. macOS Sequoia/Tahoe
# auto-tags Sparkle.framework's nested files with com.apple.provenance and
# com.apple.FinderInfo, and re-applies them faster than `xattr -d` can strip.
#
# Workaround: tar archives DON'T include xattrs by default, so round-trip
# the bundle through tar. The extracted copy starts xattr-clean, and we
# sign immediately before the OS can re-tag it.
TAR_TMP="$(mktemp -t wispralt-build-XXXXXX).tar"
( cd "$BUILD_DIR" && tar -cf "$TAR_TMP" "WisprAlt.app" )
rm -rf "$APP_PATH"
( cd "$BUILD_DIR" && tar -xf "$TAR_TMP" )
rm -f "$TAR_TMP"

# NOTE: We do NOT use --options runtime here. Hardened Runtime would require
# the bundled Sparkle.framework to be either same-team-signed (impossible for
# ad-hoc / self-signed) or have `com.apple.security.cs.disable-library-validation`
# in the entitlements. Local builds skip this — see build-client.sh for the
# notarization-eligible path.
#
# Tahoe (26.x) re-tags com.apple.provenance on every FS event faster than
# `xattr -d` can strip — even the tar-roundtrip workaround above can lose
# the race. Retry the strip+sign in a tight loop. The `&&` chain ensures
# xattr-clear and codesign happen in the same shell command with no
# intervening process spawn for the OS to use.
CODESIGN_OK=0
for attempt in 1 2 3 4 5 6 7 8 9 10; do
    if xattr -cr "$APP_PATH" && codesign --force --deep --sign "$SIGN_IDENTITY" \
            --entitlements "$CLIENT_DIR/WisprAlt/WisprAlt.entitlements" \
            "$APP_PATH" 2>/dev/null; then
        echo "  Codesign succeeded on attempt $attempt"
        CODESIGN_OK=1
        break
    fi
    sleep 0.2
done
if [ "$CODESIGN_OK" -ne 1 ]; then
    echo "ERROR: codesign failed after 10 attempts. Real error follows:" >&2
    xattr -cr "$APP_PATH" 2>/dev/null
    codesign --force --deep --sign "$SIGN_IDENTITY" \
        --entitlements "$CLIENT_DIR/WisprAlt/WisprAlt.entitlements" \
        "$APP_PATH"
    exit 1
fi

# ── Step 4: Verify ────────────────────────────────────────────────────────────
# Use plain --verify (NOT --strict). macOS Sequoia/Tahoe re-applies
# com.apple.provenance and com.apple.FinderInfo to the bundle within
# milliseconds of signing — strict mode rejects those even though they
# don't invalidate the signature itself. Plain --verify confirms the
# signature is well-formed and matches the code; that's what dyld checks
# at launch, and what we actually care about.
echo "Step 4/4: Verifying signature..."
codesign --verify --verbose=1 "$APP_PATH"
echo "  ✓ valid"

echo ""
echo "Build complete."
echo "  $APP_PATH"
echo ""
echo "First launch:"
echo "  1. Drag $APP_PATH to /Applications/."
echo "  2. Right-click → Open the first time if macOS asks (a local build is not notarized)."
echo "  3. Grant the three TCC permissions (Accessibility, Input Monitoring, Microphone)."
echo "  4. Open Settings: Online mode needs your OpenAI key (Advanced); Local mode needs the server URL + key."
echo "  5. Toggle 'Launch at login' in Settings (needs an Apple Development identity; an ad-hoc build cannot register)."
