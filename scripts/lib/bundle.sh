# shellcheck shell=bash
# Checks and signing shared by build.sh and release.sh.
#
# Every tool's output is captured before it is searched. Under `pipefail`, `tool | grep -q`
# reports a *match* as a failure: grep exits at the first hit, the tool dies of SIGPIPE, and
# the pipeline takes the tool's status. A gate written that way lets through exactly what it
# was written to stop.

refuse() {
  echo "==> REFUSING: $1" >&2
  exit 1
}

require_shippable_bundle() {
  local app="$1" executable dylibs load_commands symbols entitlements
  executable="$app/Contents/MacOS/HyperSwitch"

  dylibs=$(find "$app/Contents" -type f \( -name '*.debug.dylib' -o -name '__preview.dylib' \))
  [ -z "$dylibs" ] || refuse "the Release bundle carries Xcode debug/preview dylibs"

  load_commands=$(otool -l "$executable")
  symbols=$(nm -a "$executable" 2>/dev/null)
  if grep -Eq '__llvm_(prf|cov)' <<<"$load_commands" \
      || grep -Eq '___llvm_(profile|cov)' <<<"$symbols"; then
    refuse "the Release executable contains LLVM coverage instrumentation"
  fi

  entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null)
  if grep -q 'get-task-allow' <<<"$entitlements"; then
    refuse "the bundle carries get-task-allow; CODE_SIGN_INJECT_BASE_ENTITLEMENTS must be NO"
  fi
}

# sign_bundle <app> <identity> [extra codesign arguments]
sign_bundle() {
  local app="$1" identity="$2"
  shift 2
  codesign --force --sign "$identity" --options runtime \
    --entitlements Sources/HyperSwitch/Resources/HyperSwitch.entitlements \
    "$@" "$app"
  codesign --verify --strict "$app"
}
