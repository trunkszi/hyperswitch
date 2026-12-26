#!/bin/bash
set -euo pipefail

# Builds, signs and installs HyperSwitch.
#
#   CONFIG=Debug|Release   configuration, Debug by default
#   INSTALL=0              stop at the signed bundle in .build/Signed, leaving /Applications
#                          and any running copy alone

cd "$(dirname "$0")/.."
ROOT="$PWD"
# shellcheck source=scripts/lib/bundle.sh
source scripts/lib/bundle.sh

APP="/Applications/HyperSwitch.app"
CONFIG="${CONFIG:-Debug}"
INSTALL="${INSTALL:-1}"
BUILD_JOBS="${BUILD_JOBS:-4}"
SIGNED="$ROOT/.build/Signed/HyperSwitch.app"

echo "==> Generating Xcode project"
xcodegen generate --quiet

echo "==> Building ($CONFIG)"
set +e
xcodebuild \
  -project HyperSwitch.xcodeproj \
  -scheme HyperSwitch \
  -configuration "$CONFIG" \
  -jobs "$BUILD_JOBS" \
  -derivedDataPath "$ROOT/.build/DerivedData" \
  -quiet \
  build 2>&1 | grep -v "CoreSimulator" | grep -v "^$"
STATUS=${PIPESTATUS[0]}
set -e
if [ "$STATUS" -ne 0 ]; then
  echo "==> BUILD FAILED"
  exit "$STATUS"
fi

BUILT="$ROOT/.build/DerivedData/Build/Products/$CONFIG/HyperSwitch.app"
if [ ! -d "$BUILT" ]; then
  echo "==> Could not find built app at $BUILT"
  exit 1
fi

# Signed away from /Applications, so a signature that fails leaves the installed copy as it was.
rm -rf "$SIGNED"
mkdir -p "$(dirname "$SIGNED")"
ditto "$BUILT" "$SIGNED"

SIGN_IDENTITY="HyperSwitch Local Signing"
SIGN_KEYCHAIN="$HOME/Library/Keychains/hyperswitch-signing.keychain-db"
SIGN_PASSWORD_FILE="$HOME/Library/Application Support/HyperSwitch/signing-keychain-password"

IDENTITIES=""
if [ -f "$SIGN_KEYCHAIN" ]; then
  # Locked again after every reboot. Without this codesign would put up a password prompt.
  if [ -f "$SIGN_PASSWORD_FILE" ]; then
    security unlock-keychain -p "$(cat "$SIGN_PASSWORD_FILE")" "$SIGN_KEYCHAIN"
  fi
  IDENTITIES=$(security find-identity "$SIGN_KEYCHAIN" 2>/dev/null)
fi

if grep -qF "$SIGN_IDENTITY" <<<"$IDENTITIES"; then
  echo "==> Signing as '$SIGN_IDENTITY'"
  sign_bundle "$SIGNED" "$SIGN_IDENTITY" --keychain "$SIGN_KEYCHAIN"
else
  echo "==> Signing (ad-hoc — run scripts/setup-signing.sh to stop losing permissions on rebuild)"
  sign_bundle "$SIGNED" -
fi
if [ "$CONFIG" = "Release" ]; then require_shippable_bundle "$SIGNED"; fi

if [ "$INSTALL" = "0" ]; then
  echo "==> Built $SIGNED"
  exit 0
fi

echo "==> Installing to $APP"
STAGED="$APP.new"
PREVIOUS="$APP.previous"
# Left by an install interrupted between its two moves, and then the only copy there is.
if [ -d "$PREVIOUS" ] && [ ! -d "$APP" ]; then mv "$PREVIOUS" "$APP"; fi
rm -rf "$STAGED" "$PREVIOUS"
ditto "$SIGNED" "$STAGED"

wait_for_exit() {
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x HyperSwitch >/dev/null 2>&1 || return 0
    sleep 0.2
  done
  return 1
}

# Asked to quit rather than killed outright: the running app is holding the system's ⌘Tab
# switched off and gives it back as it terminates.
if pgrep -x HyperSwitch >/dev/null 2>&1; then
  osascript -e 'tell application "HyperSwitch" to quit' >/dev/null 2>&1 || true
  if ! wait_for_exit; then
    echo "    it did not quit; killing it and restoring the system shortcut by hand"
    pkill -x HyperSwitch || true
    wait_for_exit || pkill -9 -x HyperSwitch || true
    swift "$ROOT/scripts/restore-system-hotkeys.swift"
  fi
fi

if [ -d "$APP" ]; then mv "$APP" "$PREVIOUS"; fi
if ! mv "$STAGED" "$APP"; then
  if [ -d "$PREVIOUS" ]; then mv "$PREVIOUS" "$APP"; fi
  echo "==> Could not install; the previous copy is back in place"
  exit 1
fi
rm -rf "$PREVIOUS"

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -f "$APP" 2>/dev/null || true

echo "==> designated requirement (stable across rebuilds if certificate-based):"
codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated/    designated/p'
echo
echo "==> Built $APP"
echo
echo "    Launch it with:  open \"$APP\""
echo
echo "    Do NOT run the binary directly from a shell. A process started that way"
echo "    inherits the TERMINAL's TCC grants rather than the app's, so permissions"
echo "    will look granted when they are not."
