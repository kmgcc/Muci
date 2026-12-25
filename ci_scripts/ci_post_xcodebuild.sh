#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$REPO_ROOT"

printf '\n[ci_post_xcodebuild] === %s action=%s exit=%s ===\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${CI_XCODEBUILD_ACTION:-}" "${CI_XCODEBUILD_EXIT_CODE:-}"

if [[ -n "${CI_ARCHIVE_PATH:-}" && -d "$CI_ARCHIVE_PATH" ]]; then
  APP="$CI_ARCHIVE_PATH/Products/Applications/Muci.app"
  printf '[ci_post_xcodebuild] Archive: %s\n' "$CI_ARCHIVE_PATH"
  du -sh "$CI_ARCHIVE_PATH" || true
  if [[ -d "$APP" ]]; then
    du -sh "$APP" || true
    /usr/libexec/PlistBuddy \
      -c 'Print :CFBundleIdentifier' \
      -c 'Print :CFBundleShortVersionString' \
      -c 'Print :CFBundleVersion' \
      -c 'Print :CFBundleExecutable' \
      "$APP/Contents/Info.plist" || true
    EXEC="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")"
    lipo -info "$APP/Contents/MacOS/$EXEC" || true
    printf '\n[ci_post_xcodebuild] codesign info:\n'
    codesign -dv --verbose=4 "$APP" 2>&1 || true
    printf '\n[ci_post_xcodebuild] entitlements:\n'
    codesign -d --entitlements :- "$APP" 2>&1 || true
    printf '\n[ci_post_xcodebuild] check-app-bundle:\n'
    ./scripts/check-app-bundle.sh "$APP" || true
  else
    printf '[ci_post_xcodebuild] Note: %s not found inside archive\n' "$APP"
    ls -la "$CI_ARCHIVE_PATH/Products" || true
  fi
fi
