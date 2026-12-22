#!/usr/bin/env bash
# Validate the distributed app itself, not the project settings or source plist.
set -euo pipefail

fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }
if [[ $# -ne 1 ]]; then
  echo "Usage: $0 /path/to/signed/Muci.app" >&2
  exit 2
fi
APP="$1"
[[ "$APP" = /* ]] || APP="$PWD/$APP"
INFO="$APP/Contents/Info.plist"
[[ -f "$INFO" ]] || fail "Missing App Info.plist: $INFO"

EXECUTABLE="$(python3 - "$INFO" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as file:
    info = plistlib.load(file)
description = info.get("NSAppleEventsUsageDescription")
if not isinstance(description, str) or not description.strip():
    sys.exit("[FAIL] The built app has no NSAppleEventsUsageDescription.")
exe = info.get("CFBundleExecutable")
if not isinstance(exe, str) or not exe or "/" in exe or exe in {".", ".."}:
    sys.exit("[FAIL] Invalid CFBundleExecutable.")
print(exe)
PY
)"
BINARY="$APP/Contents/MacOS/$EXECUTABLE"
[[ -x "$BINARY" ]] || fail "Missing main executable."
/usr/bin/codesign --verify --strict --all-architectures "$APP" || fail "The app's signature is not valid."
ARCHS="$(/usr/bin/lipo -archs "$BINARY")" || fail "Cannot read executable architectures."
[[ -n "$ARCHS" ]] || fail "The app has no executable architectures."
ENTITLEMENTS_KEY="com.apple.security.automation.apple-events"
for arch in $ARCHS; do
  INFO_LINE="$(/usr/bin/codesign --display --verbose=4 --arch "$arch" "$BINARY" 2>&1)" || fail "$arch signature is unreadable."
  if ! grep -Eq '^CodeDirectory .*flags=.*\([^)]*runtime[^)]*\)' <<<"$INFO_LINE"; then
    fail "$arch signed executable lacks Hardened Runtime."
  fi
  # Without --xml, newer codesign versions can print entitlements as text
  # instead of a property list. Normalize the signed bundle's actual output.
  if ! /usr/bin/codesign --display --arch "$arch" --entitlements - --xml "$APP" 2>/dev/null |
    /usr/bin/plutil -convert xml1 -o - - 2>/dev/null |
    python3 -c '
import plistlib, sys
try:
    enabled = plistlib.loads(sys.stdin.buffer.read()).get(sys.argv[1]) is True
except (ValueError, OSError):
    enabled = False
sys.exit(0 if enabled else 1)
' "$ENTITLEMENTS_KEY"; then
    fail "$arch signed executable lacks $ENTITLEMENTS_KEY=true."
  fi
done
echo "[OK] Signed app has Hardened Runtime, Apple Events entitlement and purpose text."
