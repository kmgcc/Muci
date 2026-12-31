#!/bin/bash
# Records how long the App takes to build and how much memory its largest
# compiler needs, after nothing is built yet and after one file has changed.
#
# usage: run.sh FOLDER Debug|Release [ROUNDS]
#
# FOLDER keeps the results, the logs and the build data. Run it in a checkout
# without changes: it edits two source files and puts them back.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$(mkdir -p "$1" && cd "$1" && pwd)"
CONFIGURATION="$2"
ROUNDS="${3:-1}"
DATA="$OUT/DerivedData-$CONFIGURATION"
PACKAGES="${SOURCE_PACKAGES:-$OUT/SourcePackages}"
INTERFACE_FILE="${INTERFACE_FILE:-kmgccc_player/Views/Settings/AudioDSP/AudioProcessingGlobalsSettingsView.swift}"
AUDIO_FILE="${AUDIO_FILE:-$(cd "$ROOT" && git grep -lE '(class|struct) DSPCrossfeedKernel' -- 'kmgccc_player/*.swift' 'Dependencies/MuciAudio/*.swift')}"
cd "$ROOT"

git diff --quiet -- "$INTERFACE_FILE" "$AUDIO_FILE"
restore() { git checkout --quiet -- "$INTERFACE_FILE" "$AUDIO_FILE"; }
trap restore EXIT

# The decoders are built outside Swift and kept between builds.
mkdir -p "$OUT/codecs"
ARCHS=arm64 TARGET_BUILD_DIR="$OUT/codecs" UNLOCALIZED_RESOURCES_FOLDER_PATH=. \
  "$ROOT/scripts/build-audio-codecs.sh" > "$OUT/codecs.log" 2>&1

build() {
  local name="$CONFIGURATION-$1"
  python3 Tools/BuildBaseline/measure.py "$OUT/builds.jsonl" "$name" "$DATA" -- \
    xcodebuild -project kmgccc_player.xcodeproj -scheme kmgccc_player -configuration "$CONFIGURATION" \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DATA" -clonedSourcePackagesDirPath "$PACKAGES" \
    -showBuildTimingSummary -skipPackageUpdates -onlyUsePackageVersionsFromResolvedFile BUILD_EXTENSION_MODE=disabled CODE_SIGNING_ALLOWED=NO build \
    > "$OUT/$name.log" 2>&1 || { tail -30 "$OUT/$name.log"; exit 1; }
  tail -1 "$OUT/$name.log"
}

for round in $(seq "$ROUNDS"); do
  rm -rf "$DATA"
  build "clean-$round"
done
du -sk "$DATA/Build/Products/$CONFIGURATION/Muci.app" | cut -f1 > "$OUT/$CONFIGURATION-app-size-kib.txt"
sed -i '' 's/spacing: 12/spacing: 13/' "$INTERFACE_FILE"
[[ -n "$(git diff --name-only -- "$INTERFACE_FILE")" ]]
build interface
if [[ "$CONFIGURATION" == Debug ]]; then
  sed -i '' 's/(left + right) \* 0\.5$/(left + right) * 0.51/' "$AUDIO_FILE"
  [[ -n "$(git diff --name-only -- "$AUDIO_FILE")" ]]
  build audio
fi
