#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/gate_slot.sh
source "$(dirname "$0")/lib/gate_slot.sh"
nmh_enter_gate_slot
cd "$(dirname "$0")/.."
nmh_require_free_disk

# No flag: the local deterministic gate. --release: the release-configuration build and
# `swift test -c release`. --tsan: the focused Thread Sanitizer gate. Every mode builds once,
# into a fresh scratch path, and fails on any warning in that build.
# --release builds with -enable-testing: the test targets' `@testable import`s need it, and
# `swift build --build-tests` never adds it (`swift test -c release` does). The shipped app
# (release, no testability) is built by release-all.sh's nmh_build_bundle after these gates;
# `--product` cannot be combined with `--build-tests`, which the warning gate requires.
case "${1:-}" in
  "") MODE_FLAGS="" ;;
  --release) MODE_FLAGS="-c release -Xswiftc -enable-testing" ;;
  --tsan) MODE_FLAGS="--sanitize=thread" ;;
  *) echo "usage: script/ci.sh [--release|--tsan]" >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { echo "usage: script/ci.sh [--release|--tsan]" >&2; exit 2; }

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# Git does not preserve the equal modification times used by ranking fixtures.
echo "== generate deterministic fixtures =="
./script/fixtures/generate_cubase_archive_fixtures.sh

if [[ -z "$MODE_FLAGS" ]]; then
  echo "== documentation links =="
  # Every relative link and #anchor in the Markdown files resolves.
  /usr/bin/python3 -I script/check-doc-links.py
fi

echo "== swift build ${MODE_FLAGS:+$MODE_FLAGS }(clean, fails on any warning) =="
# -warnings-as-errors (strictSwiftSettings) cannot promote every warning: Swift keeps
# a call into main-actor isolation inferred from a @preconcurrency protocol (SwiftUI's
# View) a warning. An incremental build prints nothing for a file it does not
# recompile, so build into an empty scratch path and fail on any warning in its log.
CLEAN_BUILD="$(mktemp -d -t niko-ci-build.XXXXXX)"
CLEAN_BUILD_LOG="$CLEAN_BUILD/ci-build.log"
# Background test runs ignore Ctrl-C: stop the ones still running, then remove the build they use.
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$CLEAN_BUILD"' EXIT
# shellcheck disable=SC2086 # MODE_FLAGS is zero or more words
swift build $MODE_FLAGS --build-tests --explicit-target-dependency-import-check error --scratch-path "$CLEAN_BUILD" 2>&1 | tee "$CLEAN_BUILD_LOG"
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

# Every mode tests the gated build above: same scratch path, same flags, so nothing compiles twice.
case "${1:-}" in
  --release)
    echo "== release configuration tests =="
    # Testability comes from MODE_FLAGS, as in the build; SwiftPM's own -enable-testing would
    # change every compile command and rebuild the whole package outside the warning gate.
    # shellcheck disable=SC2086 # MODE_FLAGS is several words
    swift test $MODE_FLAGS --disable-testable-imports --explicit-target-dependency-import-check error --scratch-path "$CLEAN_BUILD"
    exit 0
    ;;
  --tsan)
    echo "== focused Thread Sanitizer gate =="
    swift test --sanitize=thread --explicit-target-dependency-import-check error --scratch-path "$CLEAN_BUILD" \
      --filter '(JobRunnerTests|CoreAudioTapAdapterStateTests|ExternalProcessRunningTests|FSEventsArchiveRootWatcherTests|DownloaderViewModelTests)'
    exit 0
    ;;
esac

echo "== all tests (local deterministic gate) =="
# The test bundles run side by side, straight from the build the warning gate checked, never from a stale .build.
# `swift test` cannot do that: it runs them one after another and locks the build folder while it does.
# xctest runs XCTest only, so a Swift Testing file would be left out without a word.
if grep -rqE '^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import Testing' Tests; then
  echo "Tests/ uses Swift Testing, which this step does not run; run the bundles with swift test again" >&2
  exit 1
fi
TEST_BUNDLES=()
while IFS= read -r bundle; do TEST_BUNDLES+=("$bundle"); done < <(find -L "$CLEAN_BUILD/out/Products/Debug" -maxdepth 1 -name '*.xctest' | sort)
[[ ${#TEST_BUNDLES[@]} == "$(grep -c '^ *\.testTarget(' Package.swift)" ]] || { echo "found ${#TEST_BUNDLES[@]} test bundles in the build, not one per test target" >&2; exit 1; }
TEST_PIDS=()
for bundle in "${TEST_BUNDLES[@]}"; do
  xcrun xctest "$bundle" >"$CLEAN_BUILD/$(basename "$bundle").log" 2>&1 &
  TEST_PIDS+=($!)
done
TESTS_FAILED=0
for index in "${!TEST_BUNDLES[@]}"; do
  bundle_status=0
  wait "${TEST_PIDS[$index]}" || bundle_status=$?
  cat "$CLEAN_BUILD/$(basename "${TEST_BUNDLES[$index]}").log"
  echo "$(basename "${TEST_BUNDLES[$index]}"): exit $bundle_status"
  [[ $bundle_status == 0 ]] || TESTS_FAILED=1
done
[[ $TESTS_FAILED == 0 ]] || exit 1

echo "== recorder deterministic gate =="
# --skip-build: from the same gated build.
swift test --skip-build --explicit-target-dependency-import-check error --scratch-path "$CLEAN_BUILD" \
  --filter 'AudioRecorderViewModelTests/testMaxDurationAutoFinishFinalizesWAVAndInboxItem'

echo "== ui probe malformed AX self-test =="
swift script/ui_probe.swift --self-test-malformed-ax

echo "== release engineering regression gate =="
./script/release-version-verify.sh
./script/public-tree-hygiene.sh
/usr/bin/python3 Tests/test_release_tooling.py
