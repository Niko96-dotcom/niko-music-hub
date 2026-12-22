#!/usr/bin/env bash
# The local developer flow: run, check and install Niko Music Hub. docs/local-dev-flow.md explains it.
set -euo pipefail
# A CDPATH from the caller would let a relative `cd` land in another folder.
unset CDPATH

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# A relative `verify-installed` path names an app in the caller's folder: resolve it before the cd.
VERIFY_APP=/Applications/NikoMusicHub.app
if [[ "${1:-}" == verify-installed && -n "${2:-}" ]]; then
  VERIFY_APP="$2"
  [[ "$VERIFY_APP" == /* ]] || VERIFY_APP="$PWD/$VERIFY_APP"
fi
cd "$ROOT_DIR"

usage() {
  cat <<'HELP'
usage: script/dev.sh run [--real-defaults] | check | install [--app-path PATH] | verify-installed [APP]

run                    Build dist/NikoMusicHub.app and run a disposable isolated copy: its own bundle ID, settings
                       suite and Application Support folder. Set NIKO_MUSIC_HUB_SETTINGS_SUITE to keep one suite
                       across runs. Logs stream here; Ctrl-C quits the app and removes the copy.
run --real-defaults    Build and open the canonical bundle with your real settings and music folders.
check                  The full local truth: script/ci.sh, then the strict user E2E smoke.
install                Build, verify and swap the app into /Applications/NikoMusicHub.app, or into PATH (an
                       absolute .app path). A failed build, verification or swap leaves the installed app as it was.
verify-installed       Check an installed app (default /Applications/NikoMusicHub.app) against this checkout.
HELP
}

load_lifecycle() {
  # shellcheck source=lib/app_lifecycle.sh
  source "$ROOT_DIR/script/lib/app_lifecycle.sh"
}

# Runs until the app quits. A suite this run generates goes away afterwards with the copy and its data folder.
# A suite the caller named (NIKO_MUSIC_HUB_SETTINGS_SUITE) is kept, and is never seeded or removed.
run_isolated() {
  DEV_KEEP_SUITE=false
  if [[ -n "${NIKO_MUSIC_HUB_SETTINGS_SUITE:-}" ]]; then
    DEV_SUITE="$NIKO_MUSIC_HUB_SETTINGS_SUITE"
    DEV_KEEP_SUITE=true
  else
    DEV_SUITE="NikoMusicHubDev.$(uuidgen)"
  fi
  nmh_stop_app true
  nmh_build_bundle
  nmh_prepare_isolated_app "$DEV_SUITE"
  trap cleanup_isolated_run EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [[ "$DEV_KEEP_SUITE" == false ]]; then
    seed_isolated_output_folder
  fi
  # The app logs through OSLog; this variable makes the system copy each line to stderr, so it shows here.
  OS_ACTIVITY_DT_MODE=YES NIKO_MUSIC_HUB_SETTINGS_SUITE="$DEV_SUITE" "$NMH_ISOLATED_APP_BINARY" &
  DEV_PID=$!
  echo "Running $NMH_ISOLATED_APP_BUNDLE (pid $DEV_PID, settings suite $DEV_SUITE). Ctrl-C quits it."
  wait "$DEV_PID"
}

# True only for the suite this run generated: the dev prefix and one uuidgen UUID, never a caller's name.
is_generated_suite() {
  local pattern='^NikoMusicHubDev\.[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$'
  [[ "$DEV_KEEP_SUITE" == false && "$DEV_SUITE" =~ $pattern && "$DEV_SUITE" != "$NMH_CANONICAL_BUNDLE_ID" ]]
}

# Changes the working directory to the physical <Application Support>/Niko Music Hub/Isolated/<components…>,
# one component at a time from the resolved Application Support folder. A component that is a symlink, or that
# resolves anywhere else, stops the walk, so nothing is created or removed behind a link. `create` makes a
# missing component inside the folder it just verified; `find` returns 3 for a missing one. Call it in a subshell.
cd_isolated_data() {
  local mode="$1" path component
  shift
  [[ "$HOME" == /* ]] && cd -P -- "$HOME" && [[ "$(pwd -P)" != / ]] || { echo "HOME is no usable home folder: '$HOME'" >&2; return 1; }
  # Every relative operand starts with ./ so that it names an entry of the folder just verified, nothing else.
  if [[ "$mode" == create && ! -d "./Library/Application Support" ]]; then
    [[ ! -L ./Library && ! -L "./Library/Application Support" ]] || { echo "refusing to create Application Support behind a symlink in $HOME" >&2; return 1; }
    mkdir -p -- "./Library/Application Support" || return 1
  fi
  cd -P -- "./Library/Application Support" 2>/dev/null || return 3
  path="$(pwd -P)"
  for component in "Niko Music Hub" Isolated "$@"; do
    path="$path/$component"
    [[ ! -L "./$component" ]] || { echo "refusing the symlink $path" >&2; return 1; }
    if [[ ! -d "./$component" ]]; then
      [[ "$mode" == create ]] || return 3
      mkdir -- "./$component" || return 1
    fi
    cd -P -- "./$component" && [[ "$(pwd -P)" == "$path" ]] || { echo "refusing $path: it resolves elsewhere" >&2; return 1; }
  done
}

# An empty suite means the default output folder, the person's real ~/Music/Niko Music Hub/Inbox. Point the
# generated suite's output folder into its own data folder instead, which goes away with the suite. Seed nothing
# else, so the first-run Set Up still appears.
seed_isolated_output_folder() {
  local seed_hex
  is_generated_suite || { echo "refusing to seed settings suite '$DEV_SUITE': this run did not generate it" >&2; return 1; }
  DEV_OUTPUT_DIR="$(cd_isolated_data create "$DEV_SUITE" Output && pwd -P)" || { echo "no safe isolated output folder; nothing seeded" >&2; return 1; }
  seed_hex="$(/usr/bin/python3 -I - "$DEV_OUTPUT_DIR" <<'PY'
import json, pathlib, sys
print(json.dumps({"outputFolder": {"url": pathlib.Path(sys.argv[1]).as_uri() + "/"}}).encode().hex())
PY
)" || return 1
  is_generated_suite || { echo "refusing to seed settings suite '$DEV_SUITE': this run did not generate it" >&2; return 1; }
  defaults write "$DEV_SUITE" nikoMusicHub.settings -data "$seed_hex"
}

cleanup_isolated_run() {
  local status=0
  # Do not remove state while its process could still be writing it.
  nmh_stop_app true || return 1
  rm -rf "$(dirname "$NMH_ISOLATED_APP_BUNDLE")"
  [[ "$DEV_KEEP_SUITE" == false ]] || return 0
  is_generated_suite || { echo "left settings suite '$DEV_SUITE' and its data in place: this run did not generate it" >&2; return 1; }
  # Remove the suite's folder only from inside the verified, physical Isolated folder, and never through a link.
  ( cd_isolated_data find && [[ ! -L "$DEV_SUITE" ]] && rm -rf -- "./$DEV_SUITE" ) || status=$?
  if [[ "$status" != 0 && "$status" != 3 ]]; then
    echo "left the run's data folder in place: $HOME/Library/Application Support/Niko Music Hub/Isolated/$DEV_SUITE" >&2
  fi
  nmh_forget_settings_suite "$DEV_SUITE"
}

# Fail-closed destination guard, run before the build and again right before the swap: an absolute .app path
# that is no symlink, in an existing folder, and anything already there is a bundle with the canonical ID.
check_install_destination() {
  local app="$1" existing_id
  [[ "$app" == /* ]] || { echo "--app-path must be absolute: $app" >&2; return 1; }
  [[ "$app" == *.app ]] || { echo "--app-path must be a .app bundle: $app" >&2; return 1; }
  [[ ! -L "$app" ]] || { echo "--app-path must not be a symlink: $app" >&2; return 1; }
  [[ -d "$(dirname "$app")" ]] || { echo "--app-path folder does not exist: $app" >&2; return 1; }
  [[ -e "$app" ]] || return 0
  [[ -d "$app" ]] || { echo "refusing to replace $app: it is not a .app directory" >&2; return 1; }
  existing_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)"
  if [[ "$existing_id" != "$NMH_CANONICAL_BUNDLE_ID" ]]; then
    echo "refusing to replace $app (bundle identifier '${existing_id:-missing}' does not match canonical '$NMH_CANONICAL_BUNDLE_ID')" >&2
    return 1
  fi
}

# One atomic rename on one volume: RENAME_SWAP exchanges the staged and the installed bundle (RENAME_EXCL for a
# first install), so the destination is never missing or half-written. The prior app ends in the staging folder.
swap_into_place() {
  /usr/bin/python3 -I - "$1" "$2" <<'PY'
import ctypes, os, sys
staged, target = os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2])
flag = 0x2 if os.path.lexists(target) else 0x4  # RENAME_SWAP, else RENAME_EXCL
libc = ctypes.CDLL(None, use_errno=True)
if libc.renamex_np(staged, target, ctypes.c_uint(flag)) != 0:
    raise SystemExit(f"swap into {sys.argv[2]} failed: {os.strerror(ctypes.get_errno())}")
PY
}

# The build ID of this checkout: VERSION+<commit>, and for a dirty tree a fingerprint of the build inputs'
# content, so two different dirty trees at one commit never share an ID. Sets INSTALL_BUILD_ID.
set_install_build_id() {
  local inputs=(Package.swift Package.resolved Sources Resources VERSION) short dirty path digest manifest=""
  short="$(git rev-parse --short=12 HEAD)"
  dirty="$(git status --porcelain --untracked-files=all -- "${inputs[@]}")"
  INSTALL_BUILD_ID="$NMH_MARKETING_VERSION+$short"
  [[ -n "$dirty" ]] || return 0
  while IFS= read -r -d '' path; do
    if [[ -f "$path" ]]; then
      digest="$(/usr/bin/shasum -a 256 -- "$path")"
      manifest+="file"$'\t'"$path"$'\t'"${digest%% *}"$'\n'
    else
      manifest+="missing"$'\t'"$path"$'\n'
    fi
  done < <(git ls-files -z --cached --others --exclude-standard -- "${inputs[@]}")
  digest="$(printf '%s' "$manifest" | /usr/bin/shasum -a 256)"
  INSTALL_BUILD_ID+=".dirty.${digest:0:16}"
}

install_app() {
  local app="/Applications/NikoMusicHub.app" staged binary_sha256
  if [[ $# -gt 0 ]]; then
    [[ "$1" == --app-path && $# -eq 2 ]] || { usage >&2; exit 2; }
    app="$2"
  fi
  check_install_destination "$app" || exit 1
  # The checkout's own commit, never a stale NMH_SOURCE_COMMIT from the environment.
  NMH_SOURCE_COMMIT="$(git rev-parse HEAD)"
  set_install_build_id
  NMH_BUILD_ID="$INSTALL_BUILD_ID"
  nmh_build_bundle
  # Its own checked assignment: a failed hash stops the install before anything is staged.
  binary_sha256="$(/usr/bin/shasum -a 256 "$NMH_APP_BINARY")"
  binary_sha256="${binary_sha256%% *}"
  [[ "$binary_sha256" =~ ^[0-9a-f]{64}$ ]] || { echo "no SHA-256 for $NMH_APP_BINARY: '$binary_sha256'" >&2; exit 1; }
  INSTALL_STAGE="$(mktemp -d "$(dirname "$app")/.nmh-install.XXXXXX")"
  # Bash 3.2 exits 0 after an EXIT trap that follows a fatal error (an unbound variable), so only a finished
  # swap may end the install with success.
  INSTALL_SWAPPED=false
  trap 'rm -rf "$INSTALL_STAGE"; [[ "$INSTALL_SWAPPED" == true ]] || exit 1' EXIT
  staged="$INSTALL_STAGE/$(basename "$app")"
  /usr/bin/ditto "$NMH_APP_BUNDLE" "$staged"
  NMH_EXPECTED_BUILD_ID="$NMH_BUILD_ID" NMH_EXPECTED_SOURCE_COMMIT="$NMH_SOURCE_COMMIT" \
    NMH_EXPECTED_BUILD_CONFIGURATION="$NMH_BUILD_CONFIGURATION" NMH_EXPECTED_BINARY_SHA256="$binary_sha256" \
    nmh_verify_app_bundle "$staged" || exit 1
  /usr/bin/codesign --verify --deep --strict --verbose=2 "$staged" || exit 1
  nmh_stop_app_binary "$app/Contents/MacOS/$NMH_APP_NAME" true
  check_install_destination "$app" || exit 1
  swap_into_place "$staged" "$app" || exit 1
  INSTALL_SWAPPED=true
  echo "local install ok: $app build_id=$NMH_BUILD_ID"
}

case "${1:-}" in
  run)
    load_lifecycle
    case "${2:-}" in
      "") run_isolated ;;
      --real-defaults)
        nmh_stop_app true
        nmh_build_bundle
        /usr/bin/open -n "$NMH_APP_BUNDLE"
        echo "Opened $NMH_APP_BUNDLE with your real settings."
        ;;
      *) usage >&2; exit 2 ;;
    esac
    ;;
  check)
    ./script/ci.sh && NMH_STRICT_UI_E2E=1 ./script/e2e_user_smoke.sh
    ;;
  install)
    load_lifecycle
    shift
    install_app "$@"
    ;;
  verify-installed)
    load_lifecycle
    [[ $# -le 2 ]] || { usage >&2; exit 2; }
    nmh_verify_app_bundle "$VERIFY_APP"
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$VERIFY_APP"
    ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
