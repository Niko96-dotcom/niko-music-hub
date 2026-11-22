# Shared shell library for Niko Music Hub scripts.
# shellcheck shell=bash
#
# `source script/lib/app_lifecycle.sh --release-env` loads only the first part: the release constants, pure
# functions over VERSION, BUNDLE_ID, Package.swift, RELEASE_ARCHITECTURES, SPARKLE_PUBLIC_ED_KEY and git.
# Without the flag the second part also derives the app bundle paths and loads the build, sign, isolate and
# stop helpers. That part refuses unsafe overrides at source time, so release-all.sh loads it only after it
# has set its snapshot paths.

NMH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NMH_SCRIPT_DIR="$(cd "$NMH_LIB_DIR/.." && pwd)"
NMH_ROOT_DIR="$(cd "$NMH_SCRIPT_DIR/.." && pwd)"

# MARK: Release constants

nmh_json_value() {
  /usr/bin/python3 - "$1" "$2" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    value = json.load(handle)
for component in sys.argv[2].split("."):
    value = value[int(component)] if isinstance(value, list) else value[component]
if isinstance(value, bool):
    print("true" if value else "false")
elif value is None:
    print("")
elif isinstance(value, (dict, list)):
    print(json.dumps(value, sort_keys=True))
else:
    print(value)
PY
}

nmh_json_lint() {
  /usr/bin/python3 -m json.tool "$1" >/dev/null
}

nmh_release_version() {
  local version_file="${NMH_VERSION_FILE:-$NMH_ROOT_DIR/VERSION}" version
  [[ -f "$version_file" ]] || { echo "missing canonical VERSION file: $version_file" >&2; return 1; }
  version="$(tr -d '[:space:]' <"$version_file")"
  if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+){2}(-[0-9A-Za-z.-]+)?$ ]]; then
    echo "invalid release version '$version' in $version_file; expected semver like 1.4.0" >&2
    return 1
  fi
  printf '%s\n' "$version"
}

nmh_release_min_macos_version() {
  local package_file="${NMH_PACKAGE_FILE:-$NMH_ROOT_DIR/Package.swift}" minimum_version
  [[ -f "$package_file" ]] || { echo "missing Package.swift for minimum macOS contract: $package_file" >&2; return 1; }
  minimum_version="$(sed -nE 's/.*\.macOS\("([0-9]+(\.[0-9]+)*)"\).*/\1/p' "$package_file" | head -n 1)"
  if [[ ! "$minimum_version" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    echo "invalid minimum macOS version in $package_file: '$minimum_version'" >&2
    return 1
  fi
  printf '%s\n' "$minimum_version"
}

# The supported architectures, one per non-comment line, printed sorted on one line.
nmh_release_architectures() {
  local file="${NMH_RELEASE_ARCHITECTURES_FILE:-$NMH_ROOT_DIR/RELEASE_ARCHITECTURES}" entries architecture
  [[ -f "$file" ]] || { echo "missing canonical release architecture file: $file" >&2; return 1; }
  if ! entries="$(awk '/^[[:space:]]*(#|$)/ { next } NF != 1 { exit 2 } { print $1 }' "$file")"; then
    echo "invalid release architecture file (one architecture per non-comment line): $file" >&2
    return 1
  fi
  [[ -n "$entries" ]] || { echo "release architecture contract is empty: $file" >&2; return 1; }
  for architecture in $entries; do
    case "$architecture" in
      arm64|x86_64) ;;
      *) echo "unsupported release architecture '$architecture' in $file" >&2; return 1 ;;
    esac
  done
  # shellcheck disable=SC2086 # one architecture per word
  if [[ -n "$(printf '%s\n' $entries | sort | uniq -d)" ]]; then
    echo "duplicate release architecture in $file" >&2
    return 1
  fi
  # shellcheck disable=SC2086
  printf '%s\n' $entries | sort | paste -sd' ' -
}

nmh_validate_release_host_architecture() {
  local host_architecture supported_architectures
  host_architecture="$(uname -m)"
  supported_architectures="$(nmh_release_architectures)" || return 1
  if ! printf '%s\n' "$supported_architectures" | tr ' ' '\n' | grep -Fxq "$host_architecture"; then
    echo "release architecture contract does not include host architecture '$host_architecture' (supported: $supported_architectures)" >&2
    return 1
  fi
}

# Canonical update-feed contract. This URL is compiled into every shipped bundle and old installs poll it
# forever, so it is a one-way door: changing it strands every build already in the field.
# NMH_UPDATE_FEED_URL only points a deliberately labeled test build at a test feed, never a public release.
nmh_release_repository_url() {
  printf 'https://github.com/Niko96-dotcom/niko-music-hub\n'
}

# Where a published release's assets are downloaded from. Sparkle enclosure URLs
# are built from this, so it must agree with the channel docs/release.md declares.
nmh_release_download_url_prefix() {
  local tag="${1:?missing release tag}"
  printf '%s/releases/download/%s/\n' "$(nmh_release_repository_url)" "$tag"
}

nmh_update_feed_url() {
  local url="${NMH_UPDATE_FEED_URL:-$(nmh_release_repository_url)/releases/latest/download/appcast.xml}"
  if [[ "$url" != https://* ]]; then
    echo "update feed URL must be HTTPS: $url" >&2
    return 1
  fi
  printf '%s\n' "$url"
}

# Highest sparkle:version currently published on the live feed: the number a
# candidate's CFBundleVersion must beat before Sparkle offers it to anyone.
# Fails on any transport or parse error; the feed has existed since 1.5.0 and
# a release that cannot see it must not guess.
nmh_live_feed_max_build_number() {
  local url
  url="$(nmh_update_feed_url)" || return 1
  curl -4 -fsSL --max-time 30 "$url" | /usr/bin/python3 -c '
import sys
import xml.etree.ElementTree as ElementTree

namespaces = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
root = ElementTree.fromstring(sys.stdin.read())
versions = [int(node.text.strip()) for node in root.iterfind(".//sparkle:version", namespaces)]
if not versions:
    raise SystemExit("live update feed has no sparkle:version entries")
print(max(versions))
'
}

# Public half of the EdDSA key pair that signs update enclosures (the private half lives only in the release
# owner's Keychain). Prints nothing and succeeds without a key: such a build ships without update keys at
# all rather than with an unverifiable update path.
nmh_sparkle_public_ed_key() {
  local key_file="${NMH_SPARKLE_PUBLIC_ED_KEY_FILE:-$NMH_ROOT_DIR/SPARKLE_PUBLIC_ED_KEY}"
  local key="${NMH_SPARKLE_PUBLIC_ED_KEY:-}"
  if [[ -z "$key" ]]; then
    [[ -f "$key_file" ]] || return 0
    key="$(tr -d '[:space:]' <"$key_file")"
  fi
  [[ -n "$key" ]] || return 0

  # An ed25519 public key is 32 raw bytes; anything else would be embedded as a
  # key that can never validate a real signature.
  if ! /usr/bin/python3 - "$key" <<'PY_KEY'
import base64
import sys

try:
    decoded = base64.b64decode(sys.argv[1], validate=True)
except Exception:
    raise SystemExit("SUPublicEDKey is not valid base64")
if len(decoded) != 32:
    raise SystemExit(f"SUPublicEDKey must decode to 32 bytes, got {len(decoded)}")
PY_KEY
  then
    return 1
  fi
  printf '%s\n' "$key"
}

nmh_bundle_id() {
  local bundle_id_file="${NMH_BUNDLE_ID_FILE:-$NMH_ROOT_DIR/BUNDLE_ID}" bundle_id
  [[ -f "$bundle_id_file" ]] || { echo "missing canonical BUNDLE_ID file: $bundle_id_file" >&2; return 1; }
  bundle_id="$(tr -d '[:space:]' <"$bundle_id_file")"
  if [[ ! "$bundle_id" =~ ^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z][A-Za-z0-9-]*){2,}$ ]]; then
    echo "invalid bundle identifier '$bundle_id' in $bundle_id_file; expected reverse-DNS form" >&2
    return 1
  fi
  case "$bundle_id" in
    local.*|test.*|example.*|*.example.*)
      echo "non-production bundle identifier '$bundle_id' in $bundle_id_file" >&2
      return 1
      ;;
  esac
  printf '%s\n' "$bundle_id"
}

nmh_git_commit() { git -C "$NMH_ROOT_DIR" rev-parse HEAD; }
nmh_git_short_commit() { git -C "$NMH_ROOT_DIR" rev-parse --short=12 HEAD; }
nmh_git_build_number() { git -C "$NMH_ROOT_DIR" rev-list --count HEAD; }

# Resolve any commit-ish (full/short SHA, HEAD, ref, historical commit) to its
# canonical full SHA, verifying it is an actual commit object (not blob/tree).
# Rejects missing objects before any evidence is trusted. Uses --verify with
# end-of-options safe input so option-like values cannot escape.
nmh_resolve_commit() {
  local input="${1:?missing commit}" full=""
  full="$(git -C "$NMH_ROOT_DIR" rev-parse --verify --end-of-options "$input^{commit}" 2>/dev/null)" || {
    echo "unknown commit object: $input" >&2
    return 1
  }
  printf '%s\n' "$full"
}

# The strict E2E gate reads the app's window through accessibility, which macOS
# withholds while the console is locked; the public pipeline burned eight minutes
# of gates before finding that out. Check up front instead.
nmh_console_locked() {
  local registry
  registry="$(/usr/sbin/ioreg -n Root -d1 -a 2>/dev/null || true)"
  [[ "$(grep -A1 IOConsoleLocked <<<"$registry" || true)" == *"<true/>"* ]]
}

# notarytool uploads to this S3 bucket over IPv4 and gives up after ~100 s. The
# API host answering is not enough: with the bucket unreachable every run dies
# after the gates with HTTPClientError.deadlineExceeded.
NMH_NOTARY_UPLOAD_HOST="https://notary-submissions-prod.s3.amazonaws.com/"

nmh_notary_upload_endpoint_reachable() {
  local code
  code="$(curl -4 --silent --output /dev/null --max-time 15 --write-out '%{http_code}' "$NMH_NOTARY_UPLOAD_HOST" 2>/dev/null || true)"
  [[ "$code" == "403" || "$code" == "200" ]]
}

# Check an app bundle against this checkout's release contract: version, bundle ID, minimum macOS, a build ID
# that starts with the version, and the architectures. NMH_EXPECTED_BUILD_ID, NMH_EXPECTED_BUILD_CONFIGURATION,
# NMH_EXPECTED_SOURCE_COMMIT and NMH_EXPECTED_BINARY_SHA256 pin it to one exact build when set. A set but empty or
# malformed NMH_EXPECTED_BINARY_SHA256 (a hash that failed upstream) is refused, never read as "no hash check".
nmh_verify_app_bundle() {
  local app="${1:?missing app bundle path}" version bundle_id min_macos architectures check key want got
  local info="$app/Contents/Info.plist" binary="$app/Contents/MacOS/NikoMusicHub"
  if [[ -n "${NMH_EXPECTED_BINARY_SHA256+set}" && ! "$NMH_EXPECTED_BINARY_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "expected binary hash is not a SHA-256: '$NMH_EXPECTED_BINARY_SHA256'" >&2
    return 1
  fi
  version="$(nmh_release_version)" && bundle_id="$(nmh_bundle_id)" && min_macos="$(nmh_release_min_macos_version)" &&
    architectures="$(nmh_release_architectures)" || return 1
  [[ -d "$app" && -f "$info" && -x "$binary" ]] || { echo "installed app or its executable missing: $app" >&2; return 1; }
  for check in "CFBundleShortVersionString|$version" "CFBundleIdentifier|$bundle_id" "LSMinimumSystemVersion|$min_macos" \
    "NMHBuildID|${NMH_EXPECTED_BUILD_ID:-}" "NMHBuildConfiguration|${NMH_EXPECTED_BUILD_CONFIGURATION:-}" \
    "NMHSourceCommit|${NMH_EXPECTED_SOURCE_COMMIT:-}"; do
    key="${check%%|*}" want="${check#*|}"
    got="$(/usr/libexec/PlistBuddy -c "Print :$key" "$info" 2>/dev/null || true)"
    [[ -z "$want" || "$got" == "$want" ]] || { echo "installed $key mismatch: '$got' != '$want'" >&2; return 1; }
  done
  got="$(/usr/libexec/PlistBuddy -c 'Print :NMHBuildID' "$info" 2>/dev/null || true)"
  [[ "$got" == "$version"+* ]] || { echo "installed NMHBuildID mismatch: '$got' does not start with $version+" >&2; return 1; }
  got="$(lipo -archs "$binary" | tr ' ' '\n' | sed '/^[[:space:]]*$/d' | sort | paste -sd' ' -)" || return 1
  [[ "$got" == "$architectures" ]] || { echo "installed architecture mismatch: $got != $architectures" >&2; return 1; }
  if [[ -n "${NMH_EXPECTED_BINARY_SHA256+set}" ]]; then
    got="$(/usr/bin/shasum -a 256 "$binary")" || return 1
    got="${got%% *}"
    [[ "$got" == "$NMH_EXPECTED_BINARY_SHA256" ]] || { echo "installed binary hash mismatch: '$got' != '$NMH_EXPECTED_BINARY_SHA256'" >&2; return 1; }
  fi
  echo "installed release ok: $app bundle_id=$bundle_id version=$version architectures=$architectures minimum_macos=$min_macos"
}

[[ "${1:-}" == "--release-env" ]] && return 0

# MARK: App bundle

NMH_APP_NAME="${NMH_APP_NAME:-NikoMusicHub}"
NMH_CANONICAL_BUNDLE_ID="$(nmh_bundle_id)"
NMH_BUNDLE_ID="${NMH_BUNDLE_ID:-$NMH_CANONICAL_BUNDLE_ID}"
if [[ "$NMH_BUNDLE_ID" != "$NMH_CANONICAL_BUNDLE_ID" ]]; then
  echo "bundle identifier override '$NMH_BUNDLE_ID' does not match canonical '$NMH_CANONICAL_BUNDLE_ID'" >&2
  exit 1
fi
NMH_VERSION_FILE="${NMH_VERSION_FILE:-$NMH_ROOT_DIR/VERSION}"
if [[ -z "${NMH_MARKETING_VERSION:-}" ]]; then
  if [[ ! -f "$NMH_VERSION_FILE" ]]; then
    echo "missing VERSION file: $NMH_VERSION_FILE" >&2
    exit 1
  fi
  NMH_MARKETING_VERSION="$(tr -d '[:space:]' <"$NMH_VERSION_FILE")"
fi
if [[ -z "${NMH_BUILD_VERSION:-}" ]]; then
  NMH_BUILD_VERSION="$(git -C "$NMH_ROOT_DIR" rev-list --count HEAD 2>/dev/null || printf '0')"
fi
if [[ -z "${NMH_SOURCE_COMMIT:-}" ]]; then
  NMH_SOURCE_COMMIT="$(git -C "$NMH_ROOT_DIR" rev-parse HEAD 2>/dev/null || printf 'unknown')"
fi
if [[ -z "${NMH_BUILD_ID:-}" ]]; then
  NMH_BUILD_ID="$NMH_MARKETING_VERSION+$(git -C "$NMH_ROOT_DIR" rev-parse --short=12 HEAD 2>/dev/null || printf 'unknown')"
fi
NMH_MIN_SYSTEM_VERSION="${NMH_MIN_SYSTEM_VERSION:-$(nmh_release_min_macos_version)}"
NMH_BUILD_CONFIGURATION="${NMH_BUILD_CONFIGURATION:-debug}"
case "$NMH_BUILD_CONFIGURATION" in
  debug|release) ;;
  *)
    echo "unsupported NMH_BUILD_CONFIGURATION '$NMH_BUILD_CONFIGURATION' (expected debug or release)" >&2
    exit 2
    ;;
esac

NMH_DIST_DIR="${NMH_DIST_DIR:-$NMH_ROOT_DIR/dist}"
NMH_DIST_DIR="$(/usr/bin/python3 - "$NMH_ROOT_DIR/dist" "$NMH_DIST_DIR" <<'PY'
import os
import sys

allowed = os.path.realpath(sys.argv[1])
candidate = os.path.realpath(sys.argv[2])
if os.path.commonpath([allowed, candidate]) != allowed:
    raise SystemExit(f"output directory must stay beneath {allowed}: {candidate}")
print(candidate)
PY
)" || exit 1

for _nmh_output_override in NMH_APP_BUNDLE NMH_APP_CONTENTS NMH_APP_MACOS NMH_APP_BINARY NMH_INFO_PLIST NMH_ENTITLEMENTS_PLIST NMH_APP_FRAMEWORKS NMH_SPARKLE_FRAMEWORK; do
  if [[ -n "${!_nmh_output_override:-}" ]]; then
    echo "$_nmh_output_override is derived from NMH_DIST_DIR and cannot be overridden" >&2
    exit 1
  fi
done
unset _nmh_output_override
NMH_APP_BUNDLE="$NMH_DIST_DIR/$NMH_APP_NAME.app"
NMH_APP_CONTENTS="$NMH_APP_BUNDLE/Contents"
NMH_APP_MACOS="$NMH_APP_CONTENTS/MacOS"
NMH_APP_BINARY="$NMH_APP_MACOS/$NMH_APP_NAME"
NMH_INFO_PLIST="$NMH_APP_CONTENTS/Info.plist"
# A build input, not a shipped resource: codesign treats a stray file directly
# under Contents/ as unsigned nested code and refuses to seal the bundle.
NMH_ENTITLEMENTS_PLIST="$NMH_DIST_DIR/NikoMusicHub.entitlements"
NMH_APP_FRAMEWORKS="$NMH_APP_CONTENTS/Frameworks"
NMH_SPARKLE_FRAMEWORK="$NMH_APP_FRAMEWORKS/Sparkle.framework"

nmh_running_app_binary_pids() {
  local app_binary="${1:?missing app binary path}"
  # -ww: without a tty, ps cuts the command column at 79 columns, which hides
  # long bundle paths from the match below.
  /bin/ps -axww -o pid=,command= |/usr/bin/awk -v binary="$app_binary" '
    {
      pid = $1
      sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
      if (index($0, binary) == 1 &&
          (length($0) == length(binary) || substr($0, length(binary) + 1, 1) ~ /[[:space:]]/)) {
        print pid
      }
    }
  '
}

nmh_running_dist_app_pids() {
  nmh_running_app_binary_pids "${NMH_ISOLATED_APP_BINARY:-$NMH_APP_BINARY}"
}

# Stop only the processes that run exactly this binary: TERM, then (with force=true) KILL.
nmh_stop_app_binary() {
  local app_binary="${1:?missing app binary path}" force="${2:-false}" signal pause=0.3 pid attempt
  local -a pids
  [[ "$app_binary" == /* ]] || { echo "app binary path must be absolute: $app_binary" >&2; return 2; }
  for signal in TERM KILL; do
    if [[ "$signal" == KILL ]]; then
      [[ "$force" == true ]] || break
      pause=0.1
    fi
    pids=()
    while IFS= read -r pid; do
      [[ "$pid" =~ ^[0-9]+$ ]] && pids+=("$pid")
    done < <(nmh_running_app_binary_pids "$app_binary")
    ((${#pids[@]} > 0)) || return 0
    /bin/kill "-$signal" "${pids[@]}" >/dev/null 2>&1 || true
    for attempt in {1..10}; do
      sleep "$pause"
      nmh_running_app_binary_pids "$app_binary" | /usr/bin/grep -q '[0-9]' || return 0
    done
  done
  echo "timed out stopping app at $app_binary; refusing to signal unrelated installed copies" >&2
  return 1
}

nmh_stop_app() {
  nmh_stop_app_binary "${NMH_ISOLATED_APP_BINARY:-$NMH_APP_BINARY}" "${1:-false}"
}

# AppKit and Sparkle ignore the app's settings suite for their own preferences, so copy the bundle into a
# disposable, ad-hoc-signed identity with the suite embedded (it survives relaunches without env); never
# modify the source bundle. Fixture tooling, not proof of release signing, TCC or login-item behavior.
nmh_prepare_isolated_app() {
  local suite="${1:?missing settings suite}" source_bundle="${2:-$NMH_APP_BUNDLE}"
  local digest target_dir
  if [[ ! "$suite" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ || "$suite" == "$NMH_CANONICAL_BUNDLE_ID" ]]; then
    echo "unsafe isolated settings suite: $suite" >&2
    return 1
  fi
  digest="$(printf '%s' "$suite" | shasum -a 256 | cut -c1-16)"
  NMH_ISOLATED_BUNDLE_ID="$NMH_CANONICAL_BUNDLE_ID.isolated.$digest"
  mkdir -p "$NMH_DIST_DIR/isolated-apps" || return 1
  target_dir="$(mktemp -d "$NMH_DIST_DIR/isolated-apps/$digest.XXXXXX")" || return 1
  NMH_ISOLATED_APP_BUNDLE="$target_dir/$NMH_APP_NAME.app"
  NMH_ISOLATED_APP_BINARY="$NMH_ISOLATED_APP_BUNDLE/Contents/MacOS/$NMH_APP_NAME"
  /usr/bin/ditto "$source_bundle" "$NMH_ISOLATED_APP_BUNDLE" || return 1
  /usr/bin/python3 - "$NMH_ISOLATED_APP_BUNDLE/Contents/Info.plist" "$NMH_CANONICAL_BUNDLE_ID" "$NMH_ISOLATED_BUNDLE_ID" "$suite" <<'PY' || return 1
import pathlib, plistlib, sys
path = pathlib.Path(sys.argv[1])
info = plistlib.loads(path.read_bytes())
if info.get("CFBundleIdentifier") != sys.argv[2]:
    raise SystemExit("isolated source must be the canonical app bundle")
info["CFBundleIdentifier"] = sys.argv[3]
info["NMHCanonicalBundleIdentifier"] = sys.argv[2]
info["NMHIsolatedSettingsSuite"] = sys.argv[4]
path.write_bytes(plistlib.dumps(info))
PY
  nmh_write_entitlements "$target_dir/fixture.entitlements" || return 1
  nmh_sign_bundle - "$NMH_ISOLATED_APP_BUNDLE" "$NMH_ISOLATED_APP_BUNDLE/Contents/Frameworks/Sparkle.framework" "$target_dir/fixture.entitlements" || return 1
  NMH_ISOLATED_SETTINGS_SUITE="$suite"
}

# Forget a throwaway settings suite completely: `defaults delete` only empties the domain, and the
# 42-byte plists cfprefsd leaves had piled up to ~270 files. Only for suites the caller created itself,
# never the app's real domain; stop the process that owns the suite first.
nmh_forget_settings_suite() {
  local suite="${1:?missing settings suite name}"
  case "$suite" in
    ""|com.niko96.NikoMusicHub|*/*) echo "refusing to forget settings suite: $suite" >&2; return 1 ;;
  esac
  defaults delete "$suite" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$suite.plist"
  local isolated_domain="$NMH_CANONICAL_BUNDLE_ID.isolated.$(printf '%s' "$suite" | shasum -a 256 | cut -c1-16)"
  defaults delete "$isolated_domain" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$isolated_domain.plist"
}

nmh_swift() {
  if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    DEVELOPER_DIR="$DEVELOPER_DIR" swift "$@"
  elif [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift "$@"
  else
    swift "$@"
  fi
}

# Embed Sparkle.framework and add the rpath to it: SPM leaves only @loader_path (Contents/MacOS) on the
# binary, and without @executable_path/../Frameworks the bundle launches straight into a dyld failure.
nmh_embed_sparkle_framework() {
  local build_dir="${1:?missing build directory}"
  local source_framework="$build_dir/Sparkle.framework"
  local license_file="$NMH_ROOT_DIR/.build/artifacts/sparkle/Sparkle/LICENSE"

  if [[ ! -d "$source_framework" ]]; then
    echo "Sparkle.framework missing from build output: $source_framework" >&2
    return 1
  fi
  if [[ ! -s "$license_file" ]]; then
    echo "Sparkle license notices missing from the resolved package artifact: $license_file" >&2
    return 1
  fi

  mkdir -p "$NMH_APP_FRAMEWORKS"
  rm -rf "$NMH_SPARKLE_FRAMEWORK"
  # ditto keeps the versioned-bundle symlinks and executable bits that codesign and the installer need.
  /usr/bin/ditto "$source_framework" "$NMH_SPARKLE_FRAMEWORK"
  mkdir -p "$NMH_APP_CONTENTS/Resources"
  cp "$license_file" "$NMH_APP_CONTENTS/Resources/Sparkle-LICENSE.txt"

  if ! /usr/bin/otool -l "$NMH_APP_BINARY" \
    | /usr/bin/grep -q '@executable_path/../Frameworks'; then
    /usr/bin/install_name_tool -add_rpath "@executable_path/../Frameworks" "$NMH_APP_BINARY"
  fi
}

# Decide whether this bundle ships a live update configuration. Fail-closed on both axes: debug bundles
# stay inert unless a test feed is named explicitly, and no bundle gets a feed URL without a public key.
# Sets NMH_SPARKLE_PLIST_FRAGMENT (possibly empty) and NMH_UPDATE_STATE for logging.
nmh_resolve_update_configuration() {
  local key url
  NMH_SPARKLE_PLIST_FRAGMENT=""

  if ! key="$(nmh_sparkle_public_ed_key)"; then
    return 1
  fi

  if [[ -z "$key" ]]; then
    NMH_UPDATE_STATE="disabled: no SPARKLE_PUBLIC_ED_KEY"
    return 0
  fi

  if [[ "$NMH_BUILD_CONFIGURATION" != "release" && -z "${NMH_UPDATE_FEED_URL:-}" ]]; then
    NMH_UPDATE_STATE="disabled: $NMH_BUILD_CONFIGURATION build without an explicit NMH_UPDATE_FEED_URL"
    return 0
  fi

  url="$(nmh_update_feed_url)" || return 1

  # SUVerifyUpdateBeforeExtraction is SURequireSignedFeed's prerequisite: the
  # enclosure signature must be checked before anything is unpacked.
  NMH_SPARKLE_PLIST_FRAGMENT="$(cat <<SPARKLE_KEYS
  <key>SUFeedURL</key>
  <string>$url</string>
  <key>SUPublicEDKey</key>
  <string>$key</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>
  <key>SUScheduledCheckInterval</key>
  <integer>86400</integer>
  <key>SUVerifyUpdateBeforeExtraction</key>
  <true/>
  <key>SURequireSignedFeed</key>
  <true/>
SPARKLE_KEYS
)"
  if [[ -n "${NMH_UPDATE_FEED_URL:-}" ]]; then
    NMH_UPDATE_STATE="enabled against OVERRIDDEN TEST FEED $url"
  else
    NMH_UPDATE_STATE="enabled against $url"
  fi
}

# Sign the bundle inside-out, nested code first. Deliberately not `codesign --deep`: it is deprecated for
# signing, and it would stamp the app's own entitlements onto Sparkle's updater and installer helpers.
nmh_sign_bundle() {
  local identity="${1:?missing signing identity}"
  local NMH_APP_BUNDLE="${2:-$NMH_APP_BUNDLE}"
  local NMH_SPARKLE_FRAMEWORK="${3:-$NMH_SPARKLE_FRAMEWORK}"
  local NMH_ENTITLEMENTS_PLIST="${4:-$NMH_ENTITLEMENTS_PLIST}"
  local nested
  # Bash 3.2 treats an empty array as unbound under `set -u`, so the options always hold --force.
  # Notarization rejects a nested Sparkle binary without a secure timestamp (the first public release
  # was refused for that), so real identities get one and the hardened runtime; ad-hoc can carry neither.
  local -a sign_options=(--force --timestamp=none)
  [[ "$identity" == "-" ]] || sign_options=(--force --options runtime --timestamp)

  # No --preserve-metadata=entitlements on the helpers: upstream Sparkle ships Autoupdate with an ad-hoc
  # com.apple.application-identifier that notarization rejects under our team, and the helpers need none.
  # Every nested sign ends in `|| return 1`: the dev path calls this function as an `if !` condition, where
  # errexit is off, and a failed helper signature must not leave a bundle with mixed signatures.
  if [[ -d "$NMH_SPARKLE_FRAMEWORK" ]]; then
    for nested in "$NMH_SPARKLE_FRAMEWORK/Versions/B/XPCServices/"*.xpc; do
      [[ -e "$nested" ]] || continue
      /usr/bin/codesign "${sign_options[@]}" --sign "$identity" "$nested" >/dev/null || return 1
    done
    for nested in \
      "$NMH_SPARKLE_FRAMEWORK/Versions/B/Updater.app" \
      "$NMH_SPARKLE_FRAMEWORK/Versions/B/Autoupdate" \
      "$NMH_SPARKLE_FRAMEWORK/Versions/B"; do
      [[ -e "$nested" ]] || continue
      /usr/bin/codesign "${sign_options[@]}" --sign "$identity" "$nested" >/dev/null || return 1
    done
  fi

  /usr/bin/codesign "${sign_options[@]}" \
    --entitlements "$NMH_ENTITLEMENTS_PLIST" \
    --sign "$identity" "$NMH_APP_BUNDLE" >/dev/null || return 1
}

nmh_write_entitlements() {
  cat >"${1:?missing entitlements path}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.device.audio-input</key>
  <true/>
</dict>
</plist>
PLIST
}

nmh_build_bundle() {
  cd "$NMH_ROOT_DIR"
  # A later isolated copy must clone the new build rather than reuse an older fixture copy.
  unset NMH_ISOLATED_SETTINGS_SUITE

  local build_dir build_binary
  # NOTE: --show-bin-path only PRINTS the path — it does not compile. Build first,
  # otherwise the bundle silently ships a stale binary (burned us on 2026-07-02).
  (
    cd "$NMH_ROOT_DIR" || exit 1
    nmh_swift build -c "$NMH_BUILD_CONFIGURATION" --product "$NMH_APP_NAME" --explicit-target-dependency-import-check error
  )
  build_dir="$(
    cd "$NMH_ROOT_DIR" || exit 1
    nmh_swift build -c "$NMH_BUILD_CONFIGURATION" --product "$NMH_APP_NAME" --show-bin-path
  )"
  build_binary="$build_dir/$NMH_APP_NAME"

  rm -rf "$NMH_APP_BUNDLE"
  mkdir -p "$NMH_APP_MACOS"
  cp "$build_binary" "$NMH_APP_BINARY"
  chmod +x "$NMH_APP_BINARY"

  nmh_embed_sparkle_framework "$build_dir"

  local brand_dir="$NMH_ROOT_DIR/Resources/Brand"
  local app_resources="$NMH_APP_CONTENTS/Resources"
  if [[ -d "$brand_dir" ]]; then
    mkdir -p "$app_resources"
    for asset in AppIcon.icns AppLogo-48.png AppLogo-96.png; do
      if [[ -f "$brand_dir/$asset" ]]; then
        cp "$brand_dir/$asset" "$app_resources/$asset"
      fi
    done
  fi

  printf 'APPL????' >"$NMH_APP_CONTENTS/PkgInfo"

  nmh_resolve_update_configuration || exit 1
  printf 'update configuration: %s\n' "$NMH_UPDATE_STATE"

  # NSMicrophoneUsageDescription stays although nothing records the microphone:
  # when the default output device also has inputs (an audio interface, Jump
  # Desktop Audio), coreaudiod asks for microphone access as soon as previews or
  # the recorder's tap start IO on it. The text explains that prompt.
  cat >"$NMH_INFO_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>$NMH_APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$NMH_BUNDLE_ID</string>
  <key>CFBundleName</key>
  <string>Niko Music Hub</string>
  <key>CFBundleDisplayName</key>
  <string>Niko Music Hub</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$NMH_MARKETING_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$NMH_BUILD_VERSION</string>
  <key>NMHBuildID</key>
  <string>$NMH_BUILD_ID</string>
  <key>NMHBuildConfiguration</key>
  <string>$NMH_BUILD_CONFIGURATION</string>
  <key>NMHSourceCommit</key>
  <string>$NMH_SOURCE_COMMIT</string>
  <key>LSMultipleInstancesSupported</key>
  <false/>
  <key>LSMinimumSystemVersion</key>
  <string>$NMH_MIN_SYSTEM_VERSION</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>Niko Music Hub needs access to record your Mac's internal audio so you can import recordings directly into Cubase.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Niko Music Hub never records your microphone. macOS asks because your sound output also has inputs (an audio interface or remote-desktop audio, for example). Previews play either way. The Recorder captures system audio; allow that under Screen &amp; System Audio Recording in System Settings.</string>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>Niko Music Hub scans your Cubase project archive and saves recordings, downloads and converted files where you choose.</string>
  <key>NSDesktopFolderUsageDescription</key>
  <string>Niko Music Hub reads and writes project files where you choose.</string>
  <key>NSDownloadsFolderUsageDescription</key>
  <string>Niko Music Hub saves downloads and converted audio where you choose.</string>
  <key>NSRemovableVolumesUsageDescription</key>
  <string>Niko Music Hub reads archived Cubase projects on external drives.</string>
  <key>NSNetworkVolumesUsageDescription</key>
  <string>Niko Music Hub reads archived Cubase projects on network drives.</string>
$NMH_SPARKLE_PLIST_FRAGMENT
</dict>
</plist>
PLIST

  nmh_write_entitlements "$NMH_ENTITLEMENTS_PLIST"

  local sign_identity
  sign_identity="${NMH_SIGNING_IDENTITY:-}"
  if [[ -z "$sign_identity" ]]; then
    # macOS privacy grants are keyed by the bundle identifier plus the signature's designated requirement.
    # An ad-hoc build's requirement changes on every build, so a dev run that touches a privacy prompt
    # rebinds the grant away from the installed app. Prefer a stable certificate: Apple Development, else
    # this team's Developer ID (the shipped app's requirement). Ad-hoc stays the last resort.
    sign_identity="$(
      /usr/bin/security find-identity -v -p codesigning 2>/dev/null \
        | awk '/Apple Development:/ && $0 !~ /REVOKED|EXPIRED/ { print $2; exit }'
    )"
    if [[ -z "$sign_identity" ]]; then
      sign_identity="$(
        /usr/bin/security find-identity -v -p codesigning 2>/dev/null \
          | awk '/Developer ID Application:/ && $0 !~ /REVOKED|EXPIRED/ { print $2; exit }'
      )"
    fi
    # A real identity needs Apple's timestamp service; offline, fall back to ad-hoc (privacy prompts may
    # then reappear). codesign's stderr stays visible, so the warning below has its cause.
    if [[ -n "$sign_identity" ]]; then
      if ! nmh_sign_bundle "$sign_identity"; then
        echo "warning: stable dev signing failed (offline?); falling back to ad-hoc" >&2
        nmh_sign_bundle "-"
      fi
      return
    fi
  fi
  nmh_sign_bundle "${sign_identity:--}"
}
