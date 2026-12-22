#!/usr/bin/env bash
# The macOS workflow uses separate steps so a test failure cannot hide the
# Release build, or vice versa. Keep all invocations on the same exact graph.
set -euo pipefail
cd "$(dirname "$0")/.."
work="${RUNNER_TEMP:?Use an isolated runner scratch directory}"
packages="$work/SourcePackages"
derived="$work/DerivedData"
project=kmgccc_player.xcodeproj
lock="$project/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
kit="$packages/checkouts/melismakit"
common=(
  -project "$project" -destination 'platform=macOS,arch=arm64'
  -derivedDataPath "$derived" -clonedSourcePackagesDirPath "$packages"
  -onlyUsePackageVersionsFromResolvedFile
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO
)
tests=(-scheme kmgccc_playerTests -configuration Debug -parallel-testing-enabled NO)

case "${1:-}" in
  resolve)
    ./scripts/check-melismakit-dependency.sh --require-remote
    xcodebuild "${common[@]}" -scheme kmgccc_player -resolvePackageDependencies
    python3 - "$lock" "$kit" <<'PY'
import json, pathlib, subprocess, sys
lock, kit = sys.argv[1:]
pins = json.loads(pathlib.Path(lock).read_text())["pins"]
committed = json.loads(subprocess.check_output(["git", "show", "HEAD:" + lock]))["pins"]
if pins != committed:
    sys.exit("SwiftPM changed the committed dependency pins")
# check-melismakit-dependency.sh has verified the exact remote, version and
# revision; also verify that Xcode actually checked that pin out.
expected = next(p["state"] for p in pins if p["identity"] == "melismakit")
actual = subprocess.check_output(["git", "-C", kit, "rev-parse", "HEAD"], text=True).strip()
if actual != expected["revision"]:
    sys.exit(f"Unexpected MelismaKit checkout {actual}, expected {expected!r}")
print("MelismaKit", expected.get("version", "revision"), actual)
PY
    ;;
  Debug|Release)
    xcodebuild "${common[@]}" -scheme kmgccc_player -configuration "$1" -quiet build
    ./scripts/check-app-bundle.sh "$derived/Build/Products/$1/Muci.app"
    ;;
  build-for-testing)
    xcodebuild "${common[@]}" "${tests[@]}" -quiet build-for-testing
    ;;
  focused|all)
    result="$work/$1.xcresult"
    if [[ "$1" == focused ]]; then
      suites=(LocalLyricsFormatTests NativeLyricsSurfaceManagerTests SkinLyricsTimelineTests SkinCueParityTests
              SkinSystemTests SkinComponentCompletionTests SkinPackageCompletionTests
              SkinLifecycleCompletionTests MelismaBackdropAndControlTests)
      for suite in "${suites[@]}"; do
        tests+=("-only-testing:kmgccc_playerTests/$suite")
      done
    fi
    status=0
    xcodebuild "${common[@]}" "${tests[@]}" -resultBundlePath "$result" test-without-building || status=$?
    xcrun xcresulttool get test-results summary --path "$result" | tee "$work/$1.json"
    if ((status != 0)); then exit "$status"; fi
    python3 - "$work/$1.json" <<'PY'
import json, sys
with open(sys.argv[1]) as report:
    if not json.load(report).get("passedTests"):
        sys.exit("No passing XCTest cases were recorded")
PY
    if [[ "$1" == focused ]]; then
      xcrun xcresulttool get test-results tests --path "$result" >"$work/focused-tests.json"
      for suite in "${suites[@]}"; do
        grep -Fq "$suite" "$work/focused-tests.json" || { echo "Missing suite: $suite"; exit 1; }
      done
    fi
    ;;
  *) echo "Usage: $0 resolve|Debug|Release|build-for-testing|focused|all" >&2; exit 2 ;;
esac
