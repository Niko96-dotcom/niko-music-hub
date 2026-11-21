#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# Git does not preserve the equal modification times used by ranking fixtures.
echo "== generate deterministic fixtures =="
./script/fixtures/generate_cubase_archive_fixtures.sh

echo "== documentation links =="
# Every relative link and #anchor in the Markdown files resolves.
/usr/bin/python3 -I script/check-doc-links.py

echo "== swift build (clean, fails on any warning) =="
# -warnings-as-errors (strictSwiftSettings) cannot promote every warning: Swift keeps
# a call into main-actor isolation inferred from a @preconcurrency protocol (SwiftUI's
# View) a warning. An incremental build prints nothing for a file it does not
# recompile, so build into an empty scratch path and fail on any warning in its log.
CLEAN_BUILD="$(mktemp -d -t niko-ci-build.XXXXXX)"
CLEAN_BUILD_LOG="$CLEAN_BUILD/ci-build.log"
trap 'rm -rf "$CLEAN_BUILD"' EXIT
swift build --build-tests --explicit-target-dependency-import-check error --scratch-path "$CLEAN_BUILD" 2>&1 | tee "$CLEAN_BUILD_LOG"
# Every warning fails: the compiler's (<file>.swift:<line>:<col>: warning:), this
# package's manifest, the driver and the linker. Only SwiftPM's notices about a pinned
# dependency pass ("warning: 'sparkle': skipping cache due to an error" when two SwiftPM
# processes share the package cache); they say nothing about this code. Colors are
# stripped first, so a colored notice is recognized too.
DEPENDENCY_NOTICE="^warning: '($(sed -n 's/.*"identity" : "\([^"]*\)".*/\1/p' Package.resolved | paste -sd'|' -))': "
BUILD_WARNINGS="$(sed $'s/\033\\[[0-9;]*m//g' "$CLEAN_BUILD_LOG" | grep 'warning: ' | grep -Ev "$DEPENDENCY_NOTICE" || true)"
if [[ -n "$BUILD_WARNINGS" ]]; then
  echo "swift build printed warnings; AGENTS.md allows none:" >&2
  printf '%s\n' "$BUILD_WARNINGS" >&2
  exit 1
fi

echo "== swift test (local deterministic gate) =="
# The always-on Mac reports system-audio permission as authorized but cannot reliably
# start a CoreAudio aggregate capture device. Keep these real-device tests out of the
# default automation gate; run them manually on a supported release Mac when checking recorder hardware.
swift test \
  --skip CoreAudioTapAdapterTests \
  --skip 'RecorderIntegrationTests/testMaxDurationAutoStop' \
  --skip 'RecorderIntegrationTests/testOutputFileHasCorrectFormat' \
  --skip 'RecorderIntegrationTests/testRecordingCapturesRealSystemAudio' \
  --skip 'RecorderIntegrationTests/testRecordingProducesOutputInboxItem'

echo "== recorder deterministic gate =="
swift test --filter 'AudioRecorderViewModelTests/testMaxDurationAutoFinishFinalizesWAVAndInboxItem'

echo "== ui probe malformed AX self-test =="
swift script/ui_probe.swift --self-test-malformed-ax

echo "== release engineering regression gate =="
./script/release-version-verify.sh
./script/public-tree-hygiene.sh
./Tests/test_release_scripts.sh
/usr/bin/python3 Tests/test_release_provenance.py
/usr/bin/python3 -m unittest discover -s Tests -p 'test_release_pipeline_provenance.py'
