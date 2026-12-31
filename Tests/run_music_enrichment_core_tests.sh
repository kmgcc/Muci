#!/usr/bin/env bash
# Standalone model/store/service tests; does not build or launch the main App.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_OUTPUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/music-enrichment-tests.XXXXXX")"
trap 'rm -rf "$TEST_OUTPUT_DIR"' EXIT

xcrun swiftc -swift-version 6 -parse-as-library -default-isolation MainActor \
  "$ROOT/Dependencies/MuciModels/Sources/MuciModels/Models/MusicEnrichment.swift" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/MusicEnrichment/MusicEnrichmentStore.swift" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/MusicEnrichment/MusicEnrichmentHelperClient.swift" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/MusicEnrichment/MusicEnrichmentService.swift" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/MusicEnrichment/MusicEnrichmentService+Completion.swift" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/MusicEnrichment/MusicEnrichmentService+Editing.swift" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/MusicEnrichment/MusicEnrichmentService+Import.swift" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/MusicEnrichment/MusicEnrichmentService+AlbumMotion.swift" \
  "$ROOT/Dependencies/MuciBackgroundWork/Sources/MuciBackgroundWork/BackgroundWorkContext.swift" \
  "$ROOT/Tests/MusicEnrichmentCoreTests.swift" \
  -o "$TEST_OUTPUT_DIR/music-enrichment-core-tests"

"$TEST_OUTPUT_DIR/music-enrichment-core-tests"
