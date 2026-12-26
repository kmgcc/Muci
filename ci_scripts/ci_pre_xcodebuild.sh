#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

REPO_ROOT="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$REPO_ROOT"

T0="$(date +%s)"
printf '\n[ci_pre_xcodebuild] === Start (%s) CI_XCODEBUILD_ACTION=%s ===\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${CI_XCODEBUILD_ACTION:-}"

case "${CI_XCODEBUILD_ACTION:-archive}" in
  archive|build|build-for-testing)
    if ! ARCHS=arm64 ./scripts/build-audio-codecs.sh --check; then
      printf '[ci_pre_xcodebuild] Prebuilding AudioCodecs (arm64)...\n'
      ARCHS=arm64 ./scripts/build-audio-codecs.sh
      ARCHS=arm64 ./scripts/build-audio-codecs.sh --check
    else
      printf '[ci_pre_xcodebuild] AudioCodecs (arm64) already prepared.\n'
    fi
    ;;
  *)
    printf '[ci_pre_xcodebuild] Skipping AudioCodecs prebuild for action=%s\n' "${CI_XCODEBUILD_ACTION:-}"
    ;;
esac

printf '[ci_pre_xcodebuild] TOTAL=%ss (%s)\n' "$(( $(date +%s) - T0 ))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
