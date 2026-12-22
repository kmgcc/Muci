#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[[ "$(uname -s)" == "Darwin" ]] || { echo "This signature test requires macOS." >&2; exit 2; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/muci-automation-signature.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/Test.app"
BIN="$APP/Contents/MacOS/Test"
mkdir -p "$(dirname "$BIN")"

printf '%s\n' 'int main(void) { return 0; }' | xcrun clang -x c - -o "$BIN"
python3 - "$APP/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as f:
    plistlib.dump({
        "CFBundleExecutable": "Test",
        "CFBundleIdentifier": "org.muci.signature-test",
        "CFBundlePackageType": "APPL",
        "NSAppleEventsUsageDescription": "Signature test fixture; never launched.",
    }, f)
PY

CHECK="$ROOT/scripts/check-apple-music-signature.sh"
sign() { /usr/bin/codesign --force --sign - "$@" "$APP"; }
rejects() {
  local reason="$1"
  if "$CHECK" "$APP" >"$WORK/check.log" 2>&1; then
    echo "Unexpected pass: $reason" >&2
    exit 1
  fi
  grep -Fq "$reason" "$WORK/check.log" || { cat "$WORK/check.log" >&2; exit 1; }
}

ENT="$ROOT/kmgccc_player/kmgccc_player.release.entitlements"
sign --options runtime
rejects 'signed executable lacks com.apple.security.automation.apple-events=true'
sign --options runtime --entitlements "$ENT"
if ! "$CHECK" "$APP"; then
  # A test fixture only; show the native extractor's error separately if the
  # positive case still fails. Do not print a production app's entitlements.
  /usr/bin/codesign --display --entitlements - --xml "$APP" |
    /usr/bin/plutil -lint - || true
  exit 1
fi
python3 - "$WORK/disabled.plist" <<'PY_DISABLED'
import plistlib, sys
with open(sys.argv[1], "wb") as f:
    plistlib.dump({"com.apple.security.automation.apple-events": False}, f)
PY_DISABLED
sign --options runtime --entitlements "$WORK/disabled.plist"
rejects 'signed executable lacks com.apple.security.automation.apple-events=true'
sign --options 0 --entitlements "$ENT"
rejects 'signed executable lacks Hardened Runtime'
/usr/libexec/PlistBuddy -c 'Delete :NSAppleEventsUsageDescription' "$APP/Contents/Info.plist"
sign --options runtime --entitlements "$ENT"
rejects 'no NSAppleEventsUsageDescription'
echo '[OK] Signature gate accepts a valid fixture and rejects four broken fixtures.'
