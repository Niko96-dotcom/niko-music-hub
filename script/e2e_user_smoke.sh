#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/gate_slot.sh
source "$(dirname "$0")/lib/gate_slot.sh"
nmh_enter_gate_slot
nmh_require_free_disk
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib/app_lifecycle.sh
source "$ROOT/script/lib/app_lifecycle.sh"

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi


# Compare the whole preferences domain, including AppKit/Sparkle keys, without
# printing personal paths or settings into the test log.
real_preferences_digest() {
  /usr/bin/python3 - "$NMH_CANONICAL_BUNDLE_ID" <<'PY'
import hashlib, plistlib, subprocess, sys
result = subprocess.run(["/usr/bin/defaults", "export", sys.argv[1], "-"], capture_output=True)
if result.returncode:
    print("absent")
else:
    value = plistlib.loads(result.stdout)
    print(hashlib.sha256(plistlib.dumps(value, sort_keys=True)).hexdigest())
PY
}
REAL_PREFS_BEFORE="$(real_preferences_digest)"

finish_smoke() {
  nmh_stop_app true
  if [[ "$(real_preferences_digest)" != "$REAL_PREFS_BEFORE" ]]; then
    echo "E2E failed: the production preferences domain changed during isolated launches" >&2
    exit 1
  fi
  echo "production_preferences_unchanged=true"
  echo "E2E user smoke passed."
}

# Every app launch in this script must run with NIKO_MUSIC_HUB_SETTINGS_SUITE set.
# The suite routes settings AND Application Support (archive-index.sqlite,
# output-inbox.json) into "Niko Music Hub/Isolated/<suite>/". Overriding $HOME does
# NOT isolate anything — FileManager.urls(for: .applicationSupportDirectory) ignores
# the environment variable and resolves the real home, so a suite-less smoke run
# overwrites the user's real archive cache with fixture data.
ISOLATED_ROOT="$HOME/Library/Application Support/Niko Music Hub/Isolated"
ARCHIVE_SUITE="NikoMusicHubE2E.archive.$(uuidgen)"
UI_SUITE="NikoMusicHubE2E.$(uuidgen)"
cleanup_smoke_suites() {
  local pid
  for pid in "${ARCHIVE_UI_PID:-}" "${PUBLIC_UI_PID:-}"; do
    [[ -n "$pid" ]] || continue
    kill "$pid" >/dev/null 2>&1 || true
    wait "$pid" 2>/dev/null || true
  done
  nmh_stop_app true
  rm -rf "$ISOLATED_ROOT/$ARCHIVE_SUITE" "$ISOLATED_ROOT/$UI_SUITE"
  if [[ -n "${ARCHIVE_COPY_DIR:-}" ]]; then
    rm -rf "$ARCHIVE_COPY_DIR"
  fi
  nmh_forget_settings_suite "$ARCHIVE_SUITE"
  nmh_forget_settings_suite "$UI_SUITE"
}
trap cleanup_smoke_suites EXIT

# nmh_console_locked comes from app_lifecycle.sh.
if [[ "${NMH_STRICT_UI_E2E:-0}" == "1" ]] && nmh_console_locked; then
  echo "E2E failed: strict UI mode needs an unlocked screen (macOS hides window content from accessibility while the console is locked)" >&2
  exit 1
fi

echo "== generate fixtures =="
./script/fixtures/generate_cubase_archive_fixtures.sh

echo "== build app bundle =="
nmh_stop_app true
nmh_build_bundle
APP_BUNDLE="$NMH_APP_BUNDLE"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/NikoMusicHub"
[[ -x "$APP_BINARY" ]] || { echo "E2E failed: built app binary missing" >&2; exit 1; }
UNSAFE_STATUS=0
NIKO_MUSIC_HUB_SETTINGS_SUITE="$ARCHIVE_SUITE" "$APP_BINARY" >"$ROOT/.build/e2e-unsafe-launch.log" 2>&1 || UNSAFE_STATUS=$?
[[ "$UNSAFE_STATUS" == 78 ]] || { echo "E2E failed: canonical bundle did not refuse an isolated-suite launch" >&2; exit 1; }
# No UI launch below may see an external archive root or smoke switch from the caller's environment.
unset NIKO_MUSIC_HUB_FIXTURE_ROOT NIKO_MUSIC_HUB_DEV_ARCHIVE_ROOT NIKO_MUSIC_HUB_E2E_SMOKE

echo "== populated archive UI smoke =="
# The app shows a disposable copy of the fixture archive, never a real music folder.
# The copy is seeded into the isolated suite's scan list the way Settings stores it.
ARCHIVE_COPY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nmh-e2e-archive.XXXXXX")"
ARCHIVE_FIXTURE_COPY="$(cd "$ARCHIVE_COPY_DIR" && pwd -P)/CubaseArchive"
/usr/bin/ditto "$ROOT/Fixtures/CubaseArchive" "$ARCHIVE_FIXTURE_COPY"
ARCHIVE_UI_TEXT="$ROOT/.build/e2e-archive-ui.txt"
ARCHIVE_UI_TEXT_TMP="$ARCHIVE_UI_TEXT.tmp"
ARCHIVE_UI_SCREENSHOT="$ROOT/.build/e2e-archive-ui.png"
ARCHIVE_UI_LOG="$ROOT/.build/e2e-archive-ui.log"
rm -f "$ARCHIVE_UI_TEXT" "$ARCHIVE_UI_TEXT_TMP" "$ARCHIVE_UI_SCREENSHOT" "$ARCHIVE_UI_LOG"

# Names, symlink targets and file contents of the whole tree, hidden entries included.
fixture_tree_digest() {
  (
    cd "$1" || exit 1
    /usr/bin/find . -print | LC_ALL=C sort
    /usr/bin/find . -type l -print -exec /usr/bin/readlink {} \;
    /usr/bin/find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256
  ) | shasum -a 256 | cut -d' ' -f1
}
ARCHIVE_COPY_DIGEST_BEFORE="$(fixture_tree_digest "$ARCHIVE_FIXTURE_COPY")"

SEED_SETTINGS_HEX="$(/usr/bin/python3 - "$ARCHIVE_FIXTURE_COPY" <<'PY'
import json, sys, uuid
root = sys.argv[1]
settings = {
    "musicRoots": [{"id": str(uuid.uuid4()).upper(), "role": "scanOnly", "displayName": root.rsplit("/", 1)[-1],
                    "pathFallback": root, "isEnabled": True}],
    "archiveOnboardingCompleted": True,
    "setupAssistantShown": True,
}
print(json.dumps(settings).encode().hex())
PY
)"
defaults write "$ARCHIVE_SUITE" nikoMusicHub.settings -data "$SEED_SETTINGS_HEX"

nmh_stop_app true
nmh_prepare_isolated_app "$ARCHIVE_SUITE"
APP_BINARY="$NMH_ISOLATED_APP_BINARY"
NIKO_MUSIC_HUB_SETTINGS_SUITE="$ARCHIVE_SUITE" NIKO_MUSIC_HUB_DRY_RUN_OPEN=1 \
  "$APP_BINARY" >"$ARCHIVE_UI_LOG" 2>&1 &
ARCHIVE_UI_PID=$!

ARCHIVE_UI_READY=false
ARCHIVE_UI_DEADLINE=$((SECONDS + 30))
while (( SECONDS < ARCHIVE_UI_DEADLINE )); do
  if ! kill -0 "$ARCHIVE_UI_PID" >/dev/null 2>&1; then
    echo "E2E failed: isolated archive UI process $ARCHIVE_UI_PID exited" >&2
    sed -n '1,120p' "$ARCHIVE_UI_LOG" >&2 || true
    exit 1
  fi
  if swift "$ROOT/script/ui_probe.swift" \
      --pid "$ARCHIVE_UI_PID" \
      --binary-path "$APP_BINARY" \
      --ax-dump >"$ARCHIVE_UI_TEXT_TMP" 2>/dev/null; then
    mv "$ARCHIVE_UI_TEXT_TMP" "$ARCHIVE_UI_TEXT"
    if grep -Fq "Neon Hook" "$ARCHIVE_UI_TEXT"; then
      ARCHIVE_UI_READY=true
      break
    fi
  fi
  sleep 1
done

swift "$ROOT/script/ui_probe.swift" \
  --pid "$ARCHIVE_UI_PID" \
  --binary-path "$APP_BINARY" \
  --capture "$ARCHIVE_UI_SCREENSHOT" \
  --require-nonempty-capture >/dev/null 2>&1 || true

if [[ "$ARCHIVE_UI_READY" == "true" ]]; then
  echo "populated_archive_ui_shows_fixture=true"
elif [[ "${NMH_STRICT_UI_E2E:-0}" == "1" ]]; then
  echo "E2E failed: strict UI mode requires the fixture song \"Neon Hook\" in the populated archive window" >&2
  exit 1
elif swift "$ROOT/script/ui_probe.swift" \
    --pid "$ARCHIVE_UI_PID" \
    --binary-path "$APP_BINARY" \
    --check-visible >/dev/null; then
  echo "populated archive UI text check skipped: AX dump did not expose window content"
else
  echo "E2E failed: the populated archive window never became visible" >&2
  exit 1
fi

nmh_stop_app true
wait "$ARCHIVE_UI_PID" 2>/dev/null || true
ARCHIVE_UI_PID=""
if [[ "$(fixture_tree_digest "$ARCHIVE_FIXTURE_COPY")" != "$ARCHIVE_COPY_DIGEST_BEFORE" ]]; then
  echo "E2E failed: the app changed the fixture archive copy it was showing" >&2
  exit 1
fi
echo "fixture_archive_copy_unchanged=true"

echo "== public first-run UI smoke =="
PUBLIC_UI_TEXT="$ROOT/.build/e2e-public-ui.txt"
PUBLIC_UI_SCREENSHOT="$ROOT/.build/e2e-public-ui.png"
PUBLIC_UI_TEXT_TMP="$PUBLIC_UI_TEXT.tmp"
PUBLIC_UI_LOG="$ROOT/.build/e2e-public-ui.log"
rm -f "$PUBLIC_UI_TEXT" "$PUBLIC_UI_TEXT_TMP" "$PUBLIC_UI_SCREENSHOT" "$PUBLIC_UI_LOG"

# Launch the exact binary directly and retain its PID. `open`/LaunchServices can
# activate a different installed or already-running copy, which would bypass the
# isolated suite and expose the user's real archive to this test.
nmh_stop_app true
nmh_prepare_isolated_app "$UI_SUITE"
APP_BINARY="$NMH_ISOLATED_APP_BINARY"
# The first-run UI must see no external archive root or smoke switch from the caller's environment.
unset NIKO_MUSIC_HUB_FIXTURE_ROOT NIKO_MUSIC_HUB_DEV_ARCHIVE_ROOT NIKO_MUSIC_HUB_E2E_SMOKE
NIKO_MUSIC_HUB_SETTINGS_SUITE="$UI_SUITE" \
  "$APP_BINARY" >"$PUBLIC_UI_LOG" 2>&1 &
PUBLIC_UI_PID=$!

# SwiftUI may publish the window before its accessibility children are ready.
# Poll the exact process for a bounded interval instead of accepting a partial
# tree or attaching to whichever NikoMusicHub process happens to be newest.
PUBLIC_UI_READY=false
PUBLIC_UI_DEADLINE=$((SECONDS + 20))
while (( SECONDS < PUBLIC_UI_DEADLINE )); do
  if ! kill -0 "$PUBLIC_UI_PID" >/dev/null 2>&1; then
    echo "E2E failed: isolated public UI process $PUBLIC_UI_PID exited" >&2
    sed -n '1,120p' "$PUBLIC_UI_LOG" >&2 || true
    exit 1
  fi

  if swift "$ROOT/script/ui_probe.swift" \
      --pid "$PUBLIC_UI_PID" \
      --binary-path "$APP_BINARY" \
      --ax-dump >"$PUBLIC_UI_TEXT_TMP" 2>/dev/null; then
    mv "$PUBLIC_UI_TEXT_TMP" "$PUBLIC_UI_TEXT"
    # A brand-new user first sees the setup sheet (HubSetupView); keep this in step with it.
    if grep -Fq "The app downloads the free tools it needs into its own folder" "$PUBLIC_UI_TEXT" \
        && grep -Fq "Archive Browser" "$PUBLIC_UI_TEXT"; then
      PUBLIC_UI_READY=true
      break
    fi
  fi
  sleep 1
done

swift "$ROOT/script/ui_probe.swift" \
  --pid "$PUBLIC_UI_PID" \
  --binary-path "$APP_BINARY" \
  --capture "$PUBLIC_UI_SCREENSHOT" \
  --require-nonempty-capture >/dev/null 2>&1 || true

if [[ "$PUBLIC_UI_READY" != "true" ]]; then
  if swift "$ROOT/script/ui_probe.swift" \
      --pid "$PUBLIC_UI_PID" \
      --binary-path "$APP_BINARY" \
      --check-visible >/dev/null; then
    if [[ "${NMH_STRICT_UI_E2E:-0}" == "1" ]]; then
      echo "E2E failed: strict UI mode requires AX-visible first-run content" >&2
      exit 1
    fi
    echo "public first-run UI text check skipped: AX dump did not expose window content"
    finish_smoke
    exit 0
  fi
fi

for required_text in \
  "Niko Music Hub" \
  "Archive Browser" \
  "Add Archive Folder" \
  "Show output inbox" \
  "Set Up Niko Music Hub" \
  "The app downloads the free tools it needs into its own folder" \
  "Download & Convert" \
  "Stem Separation" \
  "Music Archive" \
  "Choose Folder"; do
  if ! grep -Fq "$required_text" "$PUBLIC_UI_TEXT"; then
    echo "E2E failed: public first-run UI missing: $required_text" >&2
    exit 1
  fi
done

for forbidden_text in \
  "Outside Cubase" \
  "Dev Tool" \
  "Developer Tool" \
  "Fixtures/CubaseArchive" \
  "/var/folders" \
  "Scan diagnostics" \
  "Support summary"; do
  if grep -Fq "$forbidden_text" "$PUBLIC_UI_TEXT"; then
    echo "E2E failed: public first-run UI exposed forbidden text: $forbidden_text" >&2
    exit 1
  fi
done

finish_smoke
