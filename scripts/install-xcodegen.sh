#!/bin/bash
set -euo pipefail

# Installs a pinned XcodeGen for CI and puts it on GITHUB_PATH. From the release archive
# rather than Homebrew: runner images preinstall third-party taps that can fail the install.

VERSION="2.49.1"
SHA256="85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b"

DEST="${RUNNER_TEMP:?only meant for a CI runner}/xcodegen"
ARCHIVE="$DEST.zip"
curl -fsSL -o "$ARCHIVE" \
  "https://github.com/yonaskolb/XcodeGen/releases/download/${VERSION}/xcodegen.zip"
echo "$SHA256  $ARCHIVE" | shasum -a 256 -c -
rm -rf "$DEST"
unzip -q "$ARCHIVE" -d "$DEST"

# Run from inside the archive's own tree: the setting presets live beside the binary in
# share/xcodegen, and a binary copied out alone silently generates without them.
BIN="$DEST/xcodegen/bin"
chmod 755 "$BIN/xcodegen"
"$BIN/xcodegen" --version
echo "$BIN" >> "$GITHUB_PATH"
