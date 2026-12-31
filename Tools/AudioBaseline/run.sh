#!/bin/bash
# Records what the App's audio code gives for fixed input, or how fast it is.
#
# usage: run.sh BUILD_DATA INPUT OUTPUT samples|speed
#
# BUILD_DATA comes from `xcodebuild build-for-testing` of kmgccc_playerTests:
# Debug for samples, Release with ENABLE_TESTABILITY=YES for speed. INPUT comes
# from make_input.py. Record speed while nothing else is running.
set -euo pipefail

RUN="$(ls "$1"/Build/Products/*.xctestrun)"
TESTS=kmgccc_playerTests/AudioBaselineTests
if [[ "$4" == speed ]]; then
  ONLY=("-only-testing:$TESTS/testMeasureSpeed")
else
  ONLY=("-only-testing:$TESTS/testRenderEffects" "-only-testing:$TESTS/testRenderChangesWhilePlaying"
        "-only-testing:$TESTS/testMeasureLoudness" "-only-testing:$TESTS/testDecodeFiles")
fi
mkdir -p "$3"
export TEST_RUNNER_BASELINE_INPUT="$(cd "$2" && pwd)" TEST_RUNNER_BASELINE_OUTPUT="$(cd "$3" && pwd)"
# Sets keep one order in every run. The spatial effects still have two results:
# now and then the system's head model fails to load and a simpler one is used.
export TEST_RUNNER_SWIFT_DETERMINISTIC_HASHING=1
# Nothing is compiled here, so the build queue's lower priority does not apply.
/usr/bin/xcrun xcodebuild test-without-building -xctestrun "$RUN" -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO "${ONLY[@]}" > "$3/run.log" 2>&1 || { grep -E 'error:|FAILED' "$3/run.log" | head -30; exit 1; }
grep -E "Test Case.*(passed|failed|skipped)|Executed" "$3/run.log" | sort -u
