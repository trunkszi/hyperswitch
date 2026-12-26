#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
# shellcheck source=scripts/lib/bundle.sh
source scripts/lib/bundle.sh

DIST="$ROOT/dist"
APP_NAME="HyperSwitch"
NOTARY_PROFILE="${NOTARY_PROFILE:-HyperSwitchNotary}"
STAGE=""

cleanup() {
  if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then
    rm -rf -- "$STAGE"
  fi
}
trap cleanup EXIT

VERSION=$(grep 'MARKETING_VERSION:' project.yml | head -1 | sed 's/.*"\(.*\)".*/\1/')
DMG="$DIST/$APP_NAME.dmg"

echo "==> Building Release $VERSION"
CONFIG=Release INSTALL=0 "$ROOT/scripts/build.sh"
APP="$ROOT/.build/Signed/$APP_NAME.app"
[ -d "$APP" ] || { echo "==> Build did not produce $APP"; exit 1; }

echo "==> Re-signing for distribution"
IDENTITIES=$(security find-identity -v -p codesigning 2>/dev/null)
DEV_ID=$(sed -n 's/.*"\(Developer ID Application.*\)"/\1/p' <<<"$IDENTITIES" | sed -n 1p)

if [ -n "$DEV_ID" ]; then
  echo "    identity: $DEV_ID"
  sign_bundle "$APP" "$DEV_ID" --timestamp
  require_shippable_bundle "$APP"
  DISTRIBUTABLE=yes
else
  echo "    No 'Developer ID Application' certificate found — keeping the local signature."
  echo "    That is fine for your own machines. Gatekeeper only stops a file that carries"
  echo "    a quarantine flag, which is stamped by browsers and AirDrop but not by a USB"
  echo "    copy, scp or rsync. If a copy does end up quarantined, clear it with:"
  echo "        xattr -d com.apple.quarantine /path/to/HyperSwitch.dmg"
  DISTRIBUTABLE=no
fi

echo "==> Building the disk image"
mkdir -p "$DIST"
rm -f "$DMG"
STAGE=$(mktemp -d)
/usr/bin/ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create \
  -volname "$APP_NAME $VERSION" \
  -srcfolder "$STAGE" \
  -fs HFS+ \
  -format UDZO \
  -imagekey zlib-level=9 \
  -quiet \
  "$DMG"
echo "==> Packaged $DMG"

if [ "$DISTRIBUTABLE" = "yes" ]; then
  codesign --force --timestamp --sign "$DEV_ID" "$DMG"
  if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "==> Notarising (this waits on Apple; a few minutes is normal)"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    echo "==> Notarised and stapled"
  else
    echo "==> Signed but NOT notarised: no '$NOTARY_PROFILE' credentials."
    echo "    Store them with:"
    echo "      xcrun notarytool store-credentials $NOTARY_PROFILE \\"
    echo "        --apple-id <id> --team-id <team> --password <app-specific-password>"
  fi
fi

echo
echo "==> Verification"
codesign --verify --strict --verbose=2 "$APP" 2>&1 | sed 's/^/    /'
echo "    Gatekeeper:"
spctl -a -vv -t exec "$APP" 2>&1 | sed 's/^/      /' || true
echo "    Disk image:"
spctl -a -vv -t open --context context:primary-signature "$DMG" 2>&1 | sed 's/^/      /' || true
echo
echo "==> $DMG"
