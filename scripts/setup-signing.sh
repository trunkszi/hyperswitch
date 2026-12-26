#!/bin/bash
set -euo pipefail

# Creates the self-signed identity build.sh signs with, in a keychain of its own.
#
# Permissions are granted to the signature, so replacing a working identity costs both grants.
# An existing one is therefore kept unless --force is given, and comes back if creating its
# replacement fails.
#
# The private key can be used by codesign without a prompt. Any process running as this user
# can run codesign, so this identity vouches for "built on this Mac", not for more than that.

KEYCHAIN_NAME="hyperswitch-signing"
KEYCHAIN="$HOME/Library/Keychains/${KEYCHAIN_NAME}.keychain-db"
KEYCHAIN_REF="${KEYCHAIN_NAME}.keychain"
PASSWORD="$(openssl rand -hex 24)"
PASSWORD_FILE="$HOME/Library/Application Support/HyperSwitch/signing-keychain-password"
IDENTITY="HyperSwitch Local Signing"
WORK="$(mktemp -d)"
COMMITTED=""
CHANGED=""

FORCE=""
if [ "${1:-}" = "--force" ]; then FORCE=1; fi

if [ -f "$KEYCHAIN" ] && [ -z "$FORCE" ]; then
  EXISTING=$(security find-identity "$KEYCHAIN" 2>/dev/null || true)
  if grep -qF "$IDENTITY" <<<"$EXISTING"; then
    rm -rf "$WORK"
    echo "==> '$IDENTITY' already exists; keeping it."
    echo "    Replace it with --force. macOS will then ask for both permissions again."
    exit 0
  fi
fi

BASELINE_AGENT="$(pgrep -x SecurityAgent | head -1 || true)"

guard() {
  local step="$1"
  sleep 0.4
  local now
  now="$(pgrep -x SecurityAgent | head -1 || true)"
  if [ -n "$now" ] && [ "$now" != "$BASELINE_AGENT" ]; then
    echo "!! A SecurityAgent prompt appeared during: $step"
    echo "!! Dismissing it and aborting so the screen does not lock up."
    kill -9 "$now" 2>/dev/null || true
    exit 1
  fi
}

ORIGINAL_KEYCHAINS="$(security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"$//')"

restore_search_list() {
  tr '\n' '\0' <<<"$ORIGINAL_KEYCHAINS" | xargs -0 security list-keychains -d user -s
}

finish() {
  local status=$?
  if [ -n "$CHANGED" ] && [ -z "$COMMITTED" ]; then
    echo "==> Rolling back"
    security delete-keychain "$KEYCHAIN_REF" 2>/dev/null || true
    if [ -f "$WORK/previous.keychain-db" ]; then
      cp -p "$WORK/previous.keychain-db" "$KEYCHAIN"
      echo "    the previous identity is back in place"
    fi
    restore_search_list || echo "!! could not restore the keychain search list"
  fi
  rm -rf "$WORK"
  exit "$status"
}
trap finish EXIT

if [ -f "$KEYCHAIN" ]; then
  echo "==> Setting the previous signing keychain aside"
  cp -p "$KEYCHAIN" "$WORK/previous.keychain-db"
fi
CHANGED=1
security delete-keychain "$KEYCHAIN_REF" 2>/dev/null || true

echo "==> Creating dedicated keychain (login keychain untouched)"
security create-keychain -p "$PASSWORD" "$KEYCHAIN_REF"
guard "create-keychain"

security set-keychain-settings "$KEYCHAIN_REF"
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN_REF"
guard "unlock-keychain"

echo "==> Generating self-signed code-signing certificate"
openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
  -subj "/CN=$IDENTITY/O=HyperSwitch/C=US" \
  -addext "basicConstraints=critical,CA:false" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  2>/dev/null

export_p12() {
  openssl pkcs12 -export -out "$WORK/identity.p12" \
    -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
    -name "$IDENTITY" -passout "pass:$PASSWORD" "$@" 2>"$WORK/p12err"
}

if ! export_p12 -legacy; then
  echo "    -legacy unavailable, falling back to explicit legacy algorithms"
  export_p12 -macalg sha1 -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES || {
    echo "!! Could not produce a PKCS#12 macOS will accept:"
    sed 's/^/     /' "$WORK/p12err"
    exit 1
  }
fi

echo "==> Importing into the dedicated keychain"
security import "$WORK/identity.p12" -k "$KEYCHAIN_REF" -P "$PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/security >/dev/null
guard "import"

echo "==> Pre-authorising codesign to use the private key"
security set-key-partition-list -S apple-tool:,apple:,codesign: \
  -s -k "$PASSWORD" "$KEYCHAIN_REF" >/dev/null 2>&1
guard "set-key-partition-list"

echo "==> Adding the keychain to the search list"
{ echo "$ORIGINAL_KEYCHAINS"; echo "$KEYCHAIN"; } | awk 'NF && !seen[$0]++' \
  | tr '\n' '\0' | xargs -0 security list-keychains -d user -s
guard "list-keychains"

echo "==> Verifying the identity is present"
CREATED=$(security find-identity "$KEYCHAIN_REF")
if ! grep -qF "$IDENTITY" <<<"$CREATED"; then
  echo "!! Identity not found in the keychain."
  exit 1
fi

PROBE="$WORK/probe"
printf 'int main(void){return 0;}' > "$WORK/probe.c"
clang -o "$PROBE" "$WORK/probe.c" 2>/dev/null
if ! codesign --force --sign "$IDENTITY" --keychain "$KEYCHAIN" "$PROBE" 2>"$WORK/err"; then
  echo "!! codesign failed:"
  sed 's/^/     /' "$WORK/err"
  exit 1
fi
guard "codesign probe"

# build.sh unlocks the keychain with this after a reboot.
mkdir -p "$(dirname "$PASSWORD_FILE")"
(umask 077 && rm -f "$PASSWORD_FILE" && printf '%s' "$PASSWORD" > "$PASSWORD_FILE")
COMMITTED=1

echo "==> Probe signed. Designated requirement:"
codesign -d -r- "$PROBE" 2>&1 | sed 's/^/     /'

echo
echo "==> Done. Identity ready: $IDENTITY"
echo "    Keychain: $KEYCHAIN"
echo
echo "    Rebuilds now keep the same designated requirement, so Accessibility and"
echo "    Screen Recording only have to be granted once."
