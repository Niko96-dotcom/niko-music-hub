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
if [[ -z "$MODE_FLAGS" ]]; then
  # The release tooling tests use nothing from the build, so they run beside it. Their result comes at the end.
  /usr/bin/python3 Tests/test_release_tooling.py >"$CLEAN_BUILD/release-tooling.log" 2>&1 &
  RELEASE_TOOLING_PID=$!
fi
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
# The test classes run side by side in several processes, straight from the build the warning gate checked, never from
# a stale .build. `swift test` cannot do that: it runs the bundles one after another and locks the build folder.
# xctest runs XCTest only, so a Swift Testing file would be left out without a word.
if grep -rqE '^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import Testing' Tests; then
  echo "Tests/ uses Swift Testing, which this step does not run; run the bundles with swift test again" >&2
  exit 1
fi
TEST_LIST="$CLEAN_BUILD/tests.txt"
swift test list --skip-build --scratch-path "$CLEAN_BUILD" >"$TEST_LIST"
TEST_BUNDLES=()
while IFS= read -r bundle; do TEST_BUNDLES+=("$bundle"); done < <(find "$CLEAN_BUILD" -name '*.xctest' -type d -prune | sort)
[[ ${#TEST_BUNDLES[@]} == "$(grep -c '^ *\.testTarget(' Package.swift)" ]] || { echo "found ${#TEST_BUNDLES[@]} test bundles in the build, not one per test target" >&2; exit 1; }
TEST_LOGS=()
TEST_PIDS=()
for bundle in "${TEST_BUNDLES[@]}"; do
  module="$(basename "$bundle" .xctest)"
  for part in 0 1 2 3; do
    # Every fourth class of the bundle, so the slow ones spread out.
    classes="$(sed -n "s|^\($module\.[^/]*\)/.*|\1|p" "$TEST_LIST" | sort -u | awk -v part=$part 'NR % 4 == part' | paste -sd, -)"
    [[ -n "$classes" ]] || continue
    log="$CLEAN_BUILD/$module-$part.log"
    xcrun xctest -XCTest "$classes" "$bundle" >"$log" 2>&1 &
    TEST_PIDS+=($!)
    TEST_LOGS+=("$log")
  done
done
TESTS_FAILED=0
for index in "${!TEST_LOGS[@]}"; do
  part_status=0
  wait "${TEST_PIDS[$index]}" || part_status=$?
  cat "${TEST_LOGS[$index]}"
  echo "$(basename "${TEST_LOGS[$index]}" .log): exit $part_status"
  [[ $part_status == 0 ]] || TESTS_FAILED=1
done
# A class that no process ran would be left out without a word.
TESTS_LISTED="$(grep -c / "$TEST_LIST")"
TESTS_RUN="$(cat "${TEST_LOGS[@]}" | grep -cE "^Test Case '.*' started\.")"
[[ $TESTS_RUN == "$TESTS_LISTED" ]] || { echo "ran $TESTS_RUN of $TESTS_LISTED tests" >&2; exit 1; }
echo "ran all $TESTS_RUN tests"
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
RELEASE_TOOLING_STATUS=0
wait "$RELEASE_TOOLING_PID" || RELEASE_TOOLING_STATUS=$?
cat "$CLEAN_BUILD/release-tooling.log"
exit "$RELEASE_TOOLING_STATUS"
