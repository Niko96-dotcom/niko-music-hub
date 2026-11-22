#!/usr/bin/env bash
# The one release pipeline. Every refusal prints one line and exits non-zero.
#   --local-only                  all gates, an ad-hoc signed DMG; no notary, no Keychain, publishes nothing
#   --public --dry-run-publish    everything up to publication; the tag v<VERSION> may not exist yet
#   --public --publish            then a GitHub release of exactly the DMG, its .sha256 and appcast.xml, re-verified hosted
# Public needs NMH_DEVELOPER_ID_APPLICATION ("Developer ID Application: ..."), NMH_NOTARY_PROFILE, the Sparkle
# private key in the Keychain, and for --publish gh auth and the tag on origin at HEAD. See docs/release.md.
set -euo pipefail

LIVE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$LIVE_ROOT"
MODE="" PUBLISH=false DRY_RUN_PUBLISH=false STAGE_SRC="" MOUNT_DIR=""
# The digest of the DMG bytes verify_dmg mounted and checked, and of the appcast the feed validator read: feed
# generation, feed validation and publication all require these exact bytes.
CANDIDATE_DMG_SHA256="" VALIDATED_APPCAST_SHA256=""
VALIDATED_ASSETS=() VALIDATED_DIGESTS=()
RELEASE_DIR="${NMH_RELEASE_DIR:-$LIVE_ROOT/dist/release}"
LOG_FILE="${NMH_RELEASE_LOG:-}"
# What a public build may not take from the environment: everything that would change its identity, inputs,
# key, feed, signing or output (local-only keeps them for test builds and test feeds).
PUBLIC_REFUSED_OVERRIDES=(NMH_VERSION_FILE NMH_BUNDLE_ID_FILE NMH_PACKAGE_FILE NMH_RELEASE_ARCHITECTURES_FILE
  NMH_SPARKLE_PUBLIC_ED_KEY NMH_SPARKLE_PUBLIC_ED_KEY_FILE NMH_SPARKLE_PRIVATE_KEY_FILE NMH_UPDATE_FEED_URL
  NMH_BUNDLE_ID NMH_APP_NAME NMH_MARKETING_VERSION NMH_BUILD_VERSION NMH_SOURCE_COMMIT NMH_BUILD_ID
  NMH_BUILD_CONFIGURATION NMH_MIN_SYSTEM_VERSION NMH_DIST_DIR NMH_SIGNING_IDENTITY NMH_RELEASE_TEST_MODE)
# The release contract's entitlements: the recorder's Core Audio tap under hardened runtime, nothing else.
NMH_EXPECTED_APP_ENTITLEMENTS='{"com.apple.security.device.audio-input":true}'

usage() {
  echo "usage: script/release-all.sh --local-only | --public (--publish|--dry-run-publish)" >&2
}

die() { echo "$*" >&2; exit 1; }

log() {
  printf '== %s ==\n' "$*"
  [[ -z "$LOG_FILE" ]] || printf '== %s ==\n' "$*" >>"$LOG_FILE"
}

# run <label> <command...>: the command's output also goes to the release log.
run() {
  shift
  if [[ -n "$LOG_FILE" ]]; then
    { printf '+'; printf ' %q' "$@"; printf '\n'; } >>"$LOG_FILE"
    "$@" 2>&1 | tee -a "$LOG_FILE"
  else
    "$@"
  fi
}

require_clean_release_worktree() {
  local status
  status="$(git -C "$1" status --porcelain=v1 --untracked-files=all)"
  [[ -z "$status" ]] || die "release artifacts require a completely clean working tree, including untracked files; use ./script/dev.sh run for dirty local development builds ($1)"
}

# Git for the pin: never through replacement objects (refs/replace/*), which can make HEAD name the commit while
# its tree, its blobs and the index all agree on substitute files. main also exports GIT_NO_REPLACE_OBJECTS=1 and
# drops the GIT_* variables that would show git another repository, index, object store or config.
pin_git() {
  GIT_NO_REPLACE_OBJECTS=1 git --no-replace-objects "$@"
}

# A checkout filter (smudge/clean from .gitattributes or local config) or a replacement object can change the
# checked-out bytes while `git status` stays clean. The pinned checkout must hold exactly the commit's own tree:
# every path of `ls-tree -r $COMMIT` a regular file with that mode and the unfiltered hash of that blob, the index
# the same entries and nothing else, nothing unmerged. The release metadata files are also compared with `cmp`.
require_pinned_bytes() {
  local root="$1" rel entry mode type object stage path digest i=0
  local -a paths=() objects=() tree=() index=()
  [[ "$(pin_git -C "$root" rev-parse HEAD)" == "$COMMIT" ]] || die "pinned checkout HEAD is not $COMMIT: $root"
  for rel in VERSION BUNDLE_ID RELEASE_ARCHITECTURES Package.swift SPARKLE_PUBLIC_ED_KEY; do
    if pin_git -C "$root" cat-file -e "$COMMIT:$rel" 2>/dev/null; then
      [[ -f "$root/$rel" && ! -L "$root/$rel" ]] || die "pinned checkout is missing $rel of $COMMIT: $root"
      pin_git -C "$root" cat-file blob "$COMMIT:$rel" | cmp -s - "$root/$rel" || die "pinned $rel differs from the blob of $COMMIT (a checkout filter or a replacement object?); refusing to read release metadata from it"
    else
      [[ ! -e "$root/$rel" && ! -L "$root/$rel" ]] || die "pinned checkout has $rel, which $COMMIT does not track: $root"
    fi
  done
  while IFS= read -r -d '' entry; do
    read -r mode type object <<<"${entry%%$'\t'*}" || true
    path="${entry#*$'\t'}"
    [[ "$path" != *$'\n'* ]] || die "pinned commit $COMMIT tracks a path with a newline; refusing"
    [[ "$type" == blob && ( "$mode" == 100644 || "$mode" == 100755 ) ]] || die "pinned commit $COMMIT tracks $path as $type mode $mode; release checkouts hold regular files only"
    [[ -f "$root/$path" && ! -L "$root/$path" ]] || die "pinned checkout is missing $path of $COMMIT, or it is not a regular file: $root"
    if [[ "$mode" == 100755 ]]; then
      [[ -x "$root/$path" ]] || die "pinned $path is not executable, but $COMMIT tracks it as mode 100755"
    else
      [[ ! -x "$root/$path" ]] || die "pinned $path is executable, but $COMMIT tracks it as mode 100644"
    fi
    paths+=("$path") objects+=("$object") tree+=("$mode $object 0"$'\t'"$path")
  done < <(pin_git -C "$root" ls-tree -r -z --full-tree "$COMMIT")
  (( ${#paths[@]} > 0 )) || die "pinned commit $COMMIT lists no files: $root"
  while IFS= read -r -d '' entry; do
    read -r mode object stage <<<"${entry%%$'\t'*}" || true
    [[ "$stage" == 0 ]] || die "pinned checkout has an unmerged entry for ${entry#*$'\t'}"
    index+=("$entry")
  done < <(pin_git -C "$root" ls-files -s -z)
  (( ${#index[@]} == ${#tree[@]} )) || die "pinned index does not list exactly the files of $COMMIT (an extra or a missing tracked path): $root"
  for i in "${!tree[@]}"; do
    [[ "${index[i]}" == "${tree[i]}" ]] || die "pinned index entry '${index[i]}' is not the entry '${tree[i]}' of $COMMIT; refusing"
  done
  i=0
  while IFS= read -r digest; do
    [[ "$digest" == "${objects[i]}" ]] || die "pinned ${paths[i]} differs from the blob of $COMMIT (a checkout filter or a replacement object?); refusing"
    i=$((i + 1))
  done < <(printf '%s\n' "${paths[@]}" | pin_git -C "$root" hash-object --no-filters --stdin-paths)
  (( i == ${#paths[@]} )) || die "could not hash every pinned file of $COMMIT: $root"
}

# sha256_of <file>: the file's SHA-256, or a refusal. Call it as a standalone assignment with `|| exit 1`.
sha256_of() {
  local digest
  digest="$(/usr/bin/shasum -a 256 "$1")" || die "could not hash $1"
  digest="${digest%% *}"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "hash of $1 is not a SHA-256: '$digest'"
  printf '%s\n' "$digest"
}

# Removes only what this run created: the mount of the DMG under check and the pinned worktree.
cleanup() {
  local status=$?
  cd "$LIVE_ROOT"
  if [[ -n "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -quiet -force >/dev/null 2>&1 || true
    rmdir "$MOUNT_DIR" 2>/dev/null || true # the empty mount point only; never a recursive remove
  fi
  if [[ -n "$STAGE_SRC" && -e "$STAGE_SRC" ]]; then
    git -C "$LIVE_ROOT" worktree remove --force "$STAGE_SRC" >/dev/null 2>&1 || echo "warning: could not remove the pinned worktree $STAGE_SRC" >&2
    git -C "$LIVE_ROOT" worktree prune >/dev/null 2>&1 || true
  fi
  exit "$status"
}

release_swift_version() {
  if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    DEVELOPER_DIR="$DEVELOPER_DIR" swift --version
  elif [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift --version
  else
    swift --version
  fi
}

# release_preflight <checkout> [--allow-missing-tag]: tools, a clean checkout, local release tags that mirror
# origin, and the tag v<VERSION> at HEAD (a rehearsal may run before the tag exists; a tag that exists must match).
release_preflight() {
  local root="$1" allow_missing_tag="${2:-}" tool version tag commit remote_tags sha ref remote_sha tag_commit
  git -C "$root" rev-parse --git-dir >/dev/null 2>&1 || { echo "public release preflight requires a Git checkout: $root" >&2; return 1; }
  for tool in git rg swift xcrun codesign hdiutil plutil spctl ditto curl shasum lipo /usr/libexec/PlistBuddy /usr/bin/python3; do
    command -v "$tool" >/dev/null 2>&1 || { echo "public release preflight missing required tool '$tool'" >&2; return 1; }
  done
  for tool in notarytool stapler; do
    xcrun --find "$tool" >/dev/null 2>&1 || { echo "public release preflight requires $tool via xcrun (Xcode command line tools)" >&2; return 1; }
  done
  version="$(release_swift_version 2>&1 || true)"
  grep -Eq 'Swift version 6(\.| |$)' <<<"$version" || { echo "public release preflight requires Swift 6.x: swift --version reported '${version:-unknown}'" >&2; return 1; }
  /usr/bin/python3 -c "import cryptography" 2>/dev/null || { echo "public release preflight requires the 'cryptography' module for /usr/bin/python3 (feed signature verification)" >&2; return 1; }
  [[ -z "$(git -C "$root" status --porcelain=v1 --untracked-files=all)" ]] || { echo "public release requires a completely clean working tree, including untracked files: $root" >&2; return 1; }
  tag="v$(tr -d '[:space:]' <"$root/VERSION")" commit="$(git -C "$root" rev-parse HEAD)"
  # A stray local v* tag anchors history that never went through the public filter; `git push --tags` would
  # publish it and the protect-release-tags ruleset forbids deleting it again.
  remote_tags="$(git -C "$root" ls-remote --tags origin 'refs/tags/v*')" || { echo "public release preflight could not list release tags on origin" >&2; return 1; }
  while read -r sha ref; do
    [[ "${ref#refs/tags/}" != "$tag" ]] || continue
    remote_sha="$(awk -v ref="$ref" '$2 == ref { print $1 }' <<<"$remote_tags")"
    [[ "$remote_sha" == "$sha" ]] || { echo "local tag ${ref#refs/tags/} ($sha) does not match origin (${remote_sha:-missing}); delete it with 'git tag -d ${ref#refs/tags/}' or push it deliberately before releasing" >&2; return 1; }
  done < <(git -C "$root" for-each-ref --format='%(objectname) %(refname)' 'refs/tags/v*')
  tag_commit="$(git -C "$root" rev-list -n 1 "$tag" 2>/dev/null || true)"
  if [[ -z "$tag_commit" && "$allow_missing_tag" == --allow-missing-tag ]]; then
    echo "public release preflight ok: tag=$tag (not created yet; rehearsal) commit=$commit"
    return 0
  fi
  [[ "$tag_commit" == "$commit" ]] || { echo "public release requires tag $tag to resolve exactly to HEAD $commit" >&2; return 1; }
  echo "public release preflight ok: tag=$tag commit=$commit"
}

extract_release_notes() {
  awk -v version="$VERSION" '
    $0 ~ "^## " version " - [0-9]{4}-[0-9]{2}-[0-9]{2}$" { active=1; next }
    active && /^## / { exit }
    active { print }
  ' "$ROOT/CHANGELOG.md" >"$1"
  grep -Eq '^- ' "$1" || { echo "release notes for $VERSION are missing or empty in CHANGELOG.md" >&2; return 1; }
}

# Notarization rejects a Developer ID signature without a secure timestamp or hardened runtime on any nested
# binary (the first public release was refused for Sparkle's helpers); dyld refuses a framework of another team
# under library validation; the app's entitlements must not reach Sparkle's helpers. Prove it before upload.
require_secure_timestamps() {
  local app="$1" nested signature entitlements team
  team="$(codesign -dvv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p' || true)"
  if [[ -z "$team" || "$team" == "not set" ]]; then
    echo "app signature has no TeamIdentifier (not a Developer ID signature): $app" >&2
    return 1
  fi
  for nested in "$app" "$app/Contents/Frameworks/Sparkle.framework/Versions/B" \
    "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" \
    "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" \
    "$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/"*.xpc; do
    [[ -e "$nested" ]] || continue
    # Capture first: `codesign | grep -q` under pipefail can fail with SIGPIPE when grep exits early.
    signature="$(codesign -dvv "$nested" 2>&1 || true)"
    grep -q '^Timestamp=' <<<"$signature" || { echo "signature without a secure timestamp (notarization would reject it): $nested" >&2; return 1; }
    grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$signature" || { echo "signature without hardened runtime (notarization would reject it): $nested" >&2; return 1; }
    grep -q "^TeamIdentifier=$team\$" <<<"$signature" || { echo "nested code signed by another team (library validation would refuse to load it): $nested" >&2; return 1; }
    entitlements="$(codesign -d --entitlements - --xml "$nested" 2>/dev/null || true)"
    if [[ "$nested" != "$app" && "$entitlements" == *'<key>'* ]]; then
      echo "Sparkle helper carries entitlements; nmh_sign_bundle must sign helpers without --entitlements: $nested" >&2
      return 1
    fi
  done
}

require_expected_entitlements() {
  local actual
  actual="$(codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null || true)"
  [[ "$actual" == "$NMH_EXPECTED_APP_ENTITLEMENTS" ]] || { echo "app entitlements drifted: got '$actual', expected '$NMH_EXPECTED_APP_ENTITLEMENTS'" >&2; return 1; }
}

# The signature names the one identity of this release and carries the hardened runtime.
require_release_identity() {
  local signature
  signature="$(codesign -dv --verbose=4 "$1" 2>&1 || true)"
  grep -Fxq "Authority=$NMH_DEVELOPER_ID_APPLICATION" <<<"$signature" || { echo "signature authority is not $NMH_DEVELOPER_ID_APPLICATION: $1" >&2; return 1; }
  [[ "$signature" =~ Runtime\ Version || "$signature" =~ flags=.*runtime ]] || { echo "app is not hardened-runtime signed: $1" >&2; return 1; }
}

# The bundle polls the permanent feed and checks it with this commit's key: a test feed or key must never ship.
require_update_keys() {
  local info="$1/Contents/Info.plist" key url
  key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$info" 2>/dev/null || true)"
  url="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$info" 2>/dev/null || true)"
  [[ "$key" == "$SPARKLE_PUBLIC_KEY" ]] || die "bundle SUPublicEDKey '$key' is not SPARKLE_PUBLIC_ED_KEY '$SPARKLE_PUBLIC_KEY' of $COMMIT"
  [[ -z "$key" || "$url" == "$(nmh_update_feed_url)" ]] || die "bundle SUFeedURL '$url' is not the feed $(nmh_update_feed_url)"
}

# Submit to the notary service, retrying only transport failures. Invalid or Rejected is final: Apple's log is
# saved next to the release output.
notarize() {
  local label="$1" file="$2" attempt output submission_id
  for attempt in 1 2 3; do
    # Never pipe into `grep -q` under pipefail (SIGPIPE turned an Accepted verdict into a failure once).
    output="$(xcrun notarytool submit "$file" --keychain-profile "$NMH_NOTARY_PROFILE" --wait 2>&1)" || true
    printf '%s\n' "$output" >>"$LOG_FILE"
    printf '%s\n' "$output"
    if grep -q 'status: Accepted' <<<"$output"; then
      return 0
    fi
    if grep -Eq 'status: (Invalid|Rejected)' <<<"$output"; then
      submission_id="$(grep -m1 -E '^ *id: ' <<<"$output" | awk '{print $2}')"
      if [[ -n "$submission_id" ]]; then
        xcrun notarytool log "$submission_id" --keychain-profile "$NMH_NOTARY_PROFILE" \
          >"$RELEASE_DIR/notary-$label-$submission_id.json" 2>&1 || true
        echo "notarization of $label rejected; Apple's log: $RELEASE_DIR/notary-$label-$submission_id.json" >&2
      fi
      return 1
    fi
    if grep -Eq 'deadlineExceeded|HTTPClientError|connection|timed out' <<<"$output"; then
      echo "notary upload of $label failed on attempt $attempt (transport); retrying in 30s" | tee -a "$LOG_FILE" >&2
      sleep 30
      continue
    fi
    return 1
  done
  echo "notarization of $label failed after 3 upload attempts" >&2
  return 1
}

# verify_dmg <dmg> <candidate|hosted>: the checksum, then the app as a person installs it from the DMG: the
# exact build, configuration, commit, executable bytes and architectures, a valid signature, and for a public
# release the identity, the stapled tickets and Gatekeeper for the app and the DMG.
verify_dmg() {
  local dmg="$1" label="$2" name installed binary_sha mount_base verified_before verified_after
  name="$(basename "$dmg")" installed="$RELEASE_DIR/install-smoke-$2/NikoMusicHub.app"
  [[ "$MODE" != public || "$name" == "NikoMusicHub-$VERSION.dmg" ]] || die "public artifact name mismatch: $name"
  [[ -f "$dmg.sha256" && "$(awk 'END {print NR}' "$dmg.sha256")" == 1 ]] || die "checksum file must exist and hold exactly one line: $dmg.sha256"
  ! grep -q '/' "$dmg.sha256" || die "checksum file must contain artifact basenames only: $dmg.sha256"
  [[ "$(awk '{name = $2; sub(/^\*/, "", name); print name}' "$dmg.sha256")" == "$name" ]] || die "checksum file does not name $name"
  (cd "$(dirname "$dmg")" && shasum -a 256 -c "$name.sha256")
  [[ ! -e "$(dirname "$installed")" ]] || die "install smoke directory already exists: $(dirname "$installed")"
  verified_before="$(sha256_of "$dmg")" || exit 1
  # Absolute from the start: cleanup changes directory before it detaches and removes the mount point.
  mount_base="${TMPDIR:-/tmp}"
  [[ "$mount_base" == /* ]] || mount_base="$PWD/$mount_base"
  MOUNT_DIR="$(mktemp -d "$mount_base/nmh-release-mount.XXXXXX")"
  hdiutil attach "$dmg" -mountpoint "$MOUNT_DIR" -nobrowse -readonly -quiet
  [[ -d "$MOUNT_DIR/NikoMusicHub.app" ]] || die "artifact layout invalid: NikoMusicHub.app missing in $name"
  mkdir -p "$(dirname "$installed")"
  /usr/bin/ditto "$MOUNT_DIR/NikoMusicHub.app" "$installed"
  hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || hdiutil detach "$MOUNT_DIR" -quiet -force >/dev/null
  rmdir "$MOUNT_DIR" 2>/dev/null || true
  MOUNT_DIR=""
  # A standalone assignment: a failed hash stops here instead of reaching the check as an empty value.
  binary_sha="$(sha256_of "$APP/Contents/MacOS/NikoMusicHub")" || exit 1
  NMH_EXPECTED_BUILD_ID="$BUILD_ID" NMH_EXPECTED_BUILD_CONFIGURATION=release NMH_EXPECTED_SOURCE_COMMIT="$COMMIT" \
    NMH_EXPECTED_BINARY_SHA256="$binary_sha" nmh_verify_app_bundle "$installed"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$installed/Contents/Info.plist")" == "$BUILD_NUMBER" ]] || die "$label CFBundleVersion is not $BUILD_NUMBER"
  run install-smoke-codesign codesign --verify --deep --strict --verbose=2 "$installed"
  if [[ "$MODE" == public ]]; then
    require_release_identity "$installed"
    run "staple-$label-app" xcrun stapler validate "$installed"
    run "spctl-$label-app" spctl --assess --type execute --verbose "$installed"
    run "staple-$label-dmg" xcrun stapler validate "$dmg"
    run "spctl-$label-dmg" spctl --assess --type open --context context:primary-signature --verbose "$dmg"
  fi
  # The bytes that were mounted and checked: hashed before the mount and again at the end, so a DMG replaced
  # meanwhile is refused; the candidate's digest is what feed and publication must carry.
  verified_after="$(sha256_of "$dmg")" || exit 1
  [[ "$verified_after" == "$verified_before" ]] || die "$name changed while it was verified (sha256 $verified_before, now $verified_after); refusing it"
  if [[ "$label" == candidate ]]; then
    CANDIDATE_DMG_SHA256="$verified_after"
  elif [[ "$verified_after" != "$CANDIDATE_DMG_SHA256" ]]; then
    die "$label $name is not the verified candidate (sha256 $verified_after, verified ${CANDIDATE_DMG_SHA256:-none})"
  fi
  log "$label artifact verified: $name build_id=$BUILD_ID"
}

# Sparkle's appcast generator from the pinned checkout's .build only: no live fallback.
find_generate_appcast() {
  local candidate="$ROOT/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
  [[ -x "$candidate" ]] || candidate="$(find "$ROOT/.build/artifacts" -type f -name generate_appcast -perm +111 2>/dev/null | head -n 1)"
  [[ -n "$candidate" ]] || { echo "Sparkle generate_appcast not found under $ROOT/.build/artifacts; run swift package resolve" >&2; return 1; }
  printf '%s\n' "$candidate"
}

# Runs on the stapled DMG only: the enclosure signature covers the exact published bytes. The public private key
# comes only from the Keychain; a local test feed only from an explicit throwaway key file.
generate_update_feed() {
  local dmg="${1:?missing dmg}" notes="${2:?missing release notes}"
  local workspace="$RELEASE_DIR/appcast-workspace" tool download_prefix signed_before signed_after
  local -a key_options=()
  if [[ "$MODE" == "local-only" ]]; then
    [[ -n "${NMH_SPARKLE_PRIVATE_KEY_FILE:-}" ]] || { echo "local-only update feed generation requires NMH_SPARKLE_PRIVATE_KEY_FILE" >&2; return 1; }
    [[ -f "$NMH_SPARKLE_PRIVATE_KEY_FILE" ]] || { echo "NMH_SPARKLE_PRIVATE_KEY_FILE does not exist: $NMH_SPARKLE_PRIVATE_KEY_FILE" >&2; return 1; }
    key_options=(--ed-key-file "$NMH_SPARKLE_PRIVATE_KEY_FILE")
  elif [[ "$MODE" == "public" ]]; then
    [[ -z "${NMH_SPARKLE_PRIVATE_KEY_FILE:-}" ]] || { echo "public update feed generation refuses NMH_SPARKLE_PRIVATE_KEY_FILE; it is for test feeds only" >&2; return 1; }
    key_options=(--account "${NMH_SPARKLE_KEY_ACCOUNT:-ed25519}")
  else
    echo "unsupported release mode for update feed generation: $MODE" >&2
    return 1
  fi
  tool="$(find_generate_appcast)" || return 1
  download_prefix="$(nmh_release_download_url_prefix "$TAG")" || return 1
  # generate_appcast rewrites its input directory and matches release notes to the archive by basename.
  rm -rf "$workspace"
  mkdir -p "$workspace"
  cp "$dmg" "$workspace/$ARTIFACT_NAME"
  cp "$notes" "$workspace/${ARTIFACT_NAME%.dmg}.md"
  # generate_appcast signs the copy: it must be the verified candidate before and after the signing.
  signed_before="$(sha256_of "$workspace/$ARTIFACT_NAME")" || exit 1
  [[ "$signed_before" == "$CANDIDATE_DMG_SHA256" ]] || die "the DMG given to generate_appcast is not the verified candidate (sha256 $signed_before, verified ${CANDIDATE_DMG_SHA256:-none}); refusing to sign it"
  "$tool" "${key_options[@]}" --download-url-prefix "$download_prefix" --link "$(nmh_release_repository_url)" \
    --embed-release-notes -o "$workspace/appcast.xml" "$workspace"
  signed_after="$(sha256_of "$workspace/$ARTIFACT_NAME")" || exit 1
  [[ "$signed_after" == "$signed_before" ]] || die "the DMG changed while generate_appcast signed it (sha256 $signed_before, now $signed_after); refusing"
  cp "$workspace/appcast.xml" "$APPCAST"
}

# validate_update_feed <app>: the validator checks $APPCAST against $DMG and the candidate app. Both files are
# hashed before and after it reads them and must not change; the DMG must be the verified candidate, and the
# appcast's digest is kept for publication.
validate_update_feed() {
  local app="$1" dmg_before appcast_before dmg_after appcast_after
  dmg_before="$(sha256_of "$DMG")" || exit 1
  appcast_before="$(sha256_of "$APPCAST")" || exit 1
  [[ "$dmg_before" == "$CANDIDATE_DMG_SHA256" ]] || die "$DMG is not the verified candidate (sha256 $dmg_before, verified ${CANDIDATE_DMG_SHA256:-none}); refusing to validate a feed for it"
  "$ROOT/script/validate-update-feed.py" \
    --appcast "$APPCAST" \
    --artifact "$DMG" \
    --app "$app" \
    --version "$VERSION" \
    --build-number "$BUILD_NUMBER" \
    --minimum-macos "$MIN_MACOS_VERSION" \
    --architectures "$RELEASE_ARCHITECTURES" \
    --expected-enclosure-url "$(nmh_release_download_url_prefix "$TAG")$ARTIFACT_NAME" 2>&1 | tee -a "$LOG_FILE"
  dmg_after="$(sha256_of "$DMG")" || exit 1
  appcast_after="$(sha256_of "$APPCAST")" || exit 1
  [[ "$dmg_after" == "$dmg_before" && "$appcast_after" == "$appcast_before" ]] || die "the DMG or the appcast changed while the feed validator read them; refusing to publish"
  VALIDATED_APPCAST_SHA256="$appcast_after"
}

verify_remote_release_tag() {
  local remote_refs object ref remote_tag_ref="" remote_tag_peeled="" remote_tag_commit
  remote_refs="$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")" || { echo "public publish could not inspect remote tag $TAG on origin" >&2; return 1; }
  while IFS=$'\t' read -r object ref; do
    case "$ref" in
      "refs/tags/$TAG") remote_tag_ref="$object" ;;
      "refs/tags/$TAG^{}") remote_tag_peeled="$object" ;;
    esac
  done <<<"$remote_refs"
  # An annotated tag has a peeled commit ref; a lightweight tag points at its commit directly.
  remote_tag_commit="${remote_tag_peeled:-$remote_tag_ref}"
  if [[ -z "$remote_tag_ref" || "$remote_tag_commit" != "$COMMIT" ]]; then
    echo "public publish requires remote tag $TAG on origin to resolve exactly to local release commit $COMMIT; got ${remote_tag_commit:-missing}" >&2
    return 1
  fi
  printf 'remote tag verified: %s -> %s\n' "$TAG" "$remote_tag_commit"
}

# verify_hosted_release_contract <record> <asset...>: a published, non-draft, non-prerelease release holding
# exactly these uploaded, non-empty assets.
verify_hosted_release_contract() {
  local record="$1"
  shift
  gh release view "$TAG" --json tagName,isDraft,isPrerelease,assets >"$record"
  /usr/bin/python3 - "$record" "$TAG" "$@" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
tag, expected_names = sys.argv[2], set(sys.argv[3:])
failures = []
if payload.get("tagName") != tag:
    failures.append(f"tagName is {payload.get('tagName')!r}, expected {tag!r}")
if payload.get("isDraft") is not False or payload.get("isPrerelease") is not False:
    failures.append("release is a draft or a prerelease")
assets = payload.get("assets") if isinstance(payload.get("assets"), list) else []
actual_names = [asset.get("name") for asset in assets if isinstance(asset, dict)]
for asset in assets:
    if not isinstance(asset, dict) or asset.get("state") != "uploaded" or not isinstance(asset.get("size"), int) or asset.get("size") <= 0:
        failures.append(f"asset {asset!r} is not an uploaded, non-empty file")
actual_name_set = set(actual_names)
if actual_name_set != expected_names or len(actual_names) != len(assets) or len(actual_names) != len(actual_name_set):
    failures.append(f"asset set mismatch; missing={sorted(expected_names - actual_name_set)!r} unexpected={sorted(map(str, actual_name_set - expected_names))!r} count={len(assets)}")
if failures:
    raise SystemExit("hosted GitHub Release contract failed: " + "; ".join(failures))
print(f"hosted GitHub Release contract verified for {tag}: {len(actual_names)} exact assets")
PY
}

verify_hosted_release_asset_bytes() {
  local hosted_dir="$1" source hosted
  shift
  for source in "$@"; do
    hosted="$hosted_dir/$(basename "$source")"
    [[ -f "$source" && -f "$hosted" ]] || { echo "hosted asset byte check missing file: source=$source hosted=$hosted" >&2; return 1; }
    cmp -s "$source" "$hosted" || { echo "hosted asset differs from candidate: $(basename "$source")" >&2; return 1; }
  done
}

# record_validated_assets: the SHA-256 of the DMG, its .sha256 and the appcast, taken right after the feed
# validator passed. The DMG must still be the verified candidate, its checksum file must name it, and the appcast
# must be the bytes the validator read.
record_validated_assets() {
  local asset digest
  VALIDATED_ASSETS=("$DMG" "$DMG.sha256" "$APPCAST") VALIDATED_DIGESTS=()
  for asset in "${VALIDATED_ASSETS[@]}"; do
    digest="$(sha256_of "$asset")" || exit 1
    VALIDATED_DIGESTS+=("$digest")
  done
  [[ -n "$CANDIDATE_DMG_SHA256" && "${VALIDATED_DIGESTS[0]}" == "$CANDIDATE_DMG_SHA256" ]] || die "$DMG changed after it was verified (sha256 ${VALIDATED_DIGESTS[0]}, verified ${CANDIDATE_DMG_SHA256:-none}); refusing to publish"
  [[ "$(awk 'NR == 1 {print $1}' "$DMG.sha256")" == "$CANDIDATE_DMG_SHA256" ]] || die "$DMG.sha256 does not name the verified candidate's digest; refusing to publish"
  [[ -n "$VALIDATED_APPCAST_SHA256" && "${VALIDATED_DIGESTS[2]}" == "$VALIDATED_APPCAST_SHA256" ]] || die "$APPCAST changed after the feed validator read it; refusing to publish"
}

# require_validated_assets_unchanged: re-hash the three validated assets. main calls it as the step right
# before the upload, so a file replaced after validation is refused, not published.
require_validated_assets_unchanged() {
  local i digest
  (( ${#VALIDATED_ASSETS[@]} == 3 && ${#VALIDATED_DIGESTS[@]} == 3 )) || die "publication needs the three validated assets and their digests"
  [[ -n "$CANDIDATE_DMG_SHA256" && "${VALIDATED_DIGESTS[0]}" == "$CANDIDATE_DMG_SHA256" ]] || die "publication needs the verified candidate DMG"
  for i in 0 1 2; do
    digest="$(sha256_of "${VALIDATED_ASSETS[i]}")" || exit 1
    [[ "$digest" == "${VALIDATED_DIGESTS[i]}" ]] || die "${VALIDATED_ASSETS[i]} changed after validation (sha256 $digest, validated ${VALIDATED_DIGESTS[i]}); refusing to publish"
  done
}

# The hosted downloads carry exactly the validated digests.
verify_hosted_release_digests() {
  local hosted_dir="$1" i digest
  for i in 0 1 2; do
    digest="$(sha256_of "$hosted_dir/$(basename "${VALIDATED_ASSETS[i]}")")" || exit 1
    [[ "$digest" == "${VALIDATED_DIGESTS[i]}" ]] || die "hosted $(basename "${VALIDATED_ASSETS[i]}") is not the validated file (sha256 $digest, validated ${VALIDATED_DIGESTS[i]})"
  done
}

# Bash reads a script one command at a time; inside main() all of it is parsed before any of it runs, so the
# live-vs-pinned cmp below covers every command that runs after it.
main() {
while [[ $# -gt 0 ]]; do
  case "$1" in
    --local-only) MODE="local-only" ;;
    --public) MODE="public" ;;
    --publish) PUBLISH=true ;;
    --dry-run-publish) DRY_RUN_PUBLISH=true ;;
    --install-smoke) ;; # the install check of the DMG always runs; kept so documented commands still parse
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
  shift
done
[[ -n "$MODE" ]] || { usage; exit 2; }
if [[ "$MODE" == "local-only" && ( "$PUBLISH" == true || "$DRY_RUN_PUBLISH" == true ) ]]; then
  echo "local-only release cannot publish or dry-run hosted publication" >&2
  exit 2
fi
if [[ "$MODE" == "public" && "$PUBLISH" == "$DRY_RUN_PUBLISH" ]]; then
  echo "public release requires exactly one of --publish or --dry-run-publish" >&2
  exit 2
fi

# The output stays a real child of dist/ (never through a symlink), and the log stays inside the output.
RELEASE_DIR="$(/usr/bin/python3 -I - "$LIVE_ROOT/dist" "$RELEASE_DIR" <<'PY'
import os, sys
root, candidate = os.path.realpath(sys.argv[1]), os.path.abspath(sys.argv[2])
if candidate == root or os.path.commonpath([root, candidate]) != root:
    raise SystemExit(f"release output must be a child of {root}: {candidate}")
current = os.path.sep
for component in candidate.strip(os.path.sep).split(os.path.sep):
    current = os.path.join(current, component)
    if os.path.islink(current):
        raise SystemExit(f"release output must not traverse a symlink: {current}")
print(os.path.realpath(candidate))
PY
)" || exit 2
if [[ -n "$LOG_FILE" ]]; then
  LOG_FILE="$(/usr/bin/python3 -I -c 'import os, sys
d, f = map(os.path.realpath, sys.argv[1:3])
if os.path.commonpath([d, f]) != d: raise SystemExit(f"release log must stay beneath {d}: {f}")
print(f)' "$RELEASE_DIR" "$LOG_FILE")" || exit 2
fi

if [[ "$MODE" == "public" ]]; then
  for var in "${PUBLIC_REFUSED_OVERRIDES[@]}"; do
    [[ -z "${!var:-}" ]] || die "public release refuses $var; a public build takes its identity, key, feed and signing only from the pinned commit (test feeds only in --local-only)"
  done
fi
# Git environment that would show git another repository, index, object store, history or config than the
# checkout's own: public refuses it, local-only drops it. Replacement objects stay off for every git call.
for var in $(compgen -e); do
  case "$var" in
    GIT_CONFIG_NOSYSTEM) ;; # only drops the system config file
    GIT_DIR|GIT_WORK_TREE|GIT_INDEX_FILE|GIT_OBJECT_DIRECTORY|GIT_ALTERNATE_OBJECT_DIRECTORIES|GIT_COMMON_DIR|GIT_NAMESPACE|GIT_REPLACE_REF_BASE|GIT_GRAFT_FILE|GIT_SHALLOW_FILE|GIT_CONFIG|GIT_CONFIG_*)
      [[ "$MODE" != public ]] || die "public release refuses $var; git must read the pinned checkout's own repository, objects and config"
      unset "$var"
      ;;
  esac
done
export GIT_NO_REPLACE_OBJECTS=1
require_clean_release_worktree "$LIVE_ROOT"
if [[ "$MODE" == "public" ]]; then
  [[ -n "${NMH_DEVELOPER_ID_APPLICATION:-}" ]] || die "public release requires NMH_DEVELOPER_ID_APPLICATION"
  [[ "$NMH_DEVELOPER_ID_APPLICATION" == "Developer ID Application: "* ]] || die "NMH_DEVELOPER_ID_APPLICATION must be a 'Developer ID Application: ...' identity, got '$NMH_DEVELOPER_ID_APPLICATION'"
  [[ -n "${NMH_NOTARY_PROFILE:-}" ]] || die "public release requires NMH_NOTARY_PROFILE"
fi

# Pin: gates, build, signing, notarization and the feed run from a detached worktree of the exact commit, so a
# concurrent change or branch move in this checkout cannot enter the artifact. No live file is read after this.
COMMIT="$(pin_git -C "$LIVE_ROOT" rev-parse HEAD)"
STAGE_SRC="$RELEASE_DIR.$$.pinned-source"
[[ ! -e "$STAGE_SRC" ]] || die "pinned worktree path already exists: $STAGE_SRC"
trap cleanup EXIT
mkdir -p "$(dirname "$STAGE_SRC")"
pin_git -C "$LIVE_ROOT" worktree add --detach "$STAGE_SRC" "$COMMIT" >/dev/null 2>&1 || die "could not create the pinned worktree of $COMMIT at $STAGE_SRC"
[[ -f "$STAGE_SRC/.git" && "$(pin_git -C "$STAGE_SRC" rev-parse HEAD)" == "$COMMIT" ]] || die "pinned worktree $STAGE_SRC is not a checkout of $COMMIT"
require_pinned_bytes "$STAGE_SRC"
require_clean_release_worktree "$STAGE_SRC"
ROOT="$STAGE_SRC"
cmp -s "${BASH_SOURCE[0]}" "$ROOT/script/release-all.sh" || die "running release-all.sh differs from pinned commit $COMMIT; refusing to continue with mixed live/pinned logic"
# git ls-remote and gh find their repository from the working directory: make it the pinned checkout, never
# whatever directory the caller ran this from.
cd "$ROOT"
# shellcheck source=lib/app_lifecycle.sh
source "$ROOT/script/lib/app_lifecycle.sh" --release-env

VERSION="$(nmh_release_version)"
BUNDLE_ID="$(nmh_bundle_id)"
TAG="v$VERSION"
SHORT_COMMIT="$(pin_git -C "$ROOT" rev-parse --short=12 "$COMMIT")"
BUILD_NUMBER="$(pin_git -C "$ROOT" rev-list --count "$COMMIT")"
BUILD_ID="$VERSION+$SHORT_COMMIT"
RELEASE_ARCHITECTURES="$(nmh_release_architectures)"
MIN_MACOS_VERSION="$(nmh_release_min_macos_version)"
SPARKLE_PUBLIC_KEY="$(nmh_sparkle_public_ed_key)"
[[ "$RELEASE_ARCHITECTURES" == arm64 ]] || die "release architectures must be exactly arm64 (RELEASE_ARCHITECTURES), got '$RELEASE_ARCHITECTURES'"
nmh_validate_release_host_architecture
ARTIFACT_NAME="NikoMusicHub-$VERSION.dmg" SIGNING_IDENTITY="${NMH_DEVELOPER_ID_APPLICATION:-}"
if [[ "$MODE" != public ]]; then
  ARTIFACT_NAME="NikoMusicHub-$VERSION+$SHORT_COMMIT.LOCAL-ONLY-UNSIGNED.dmg" SIGNING_IDENTITY="-"
fi

# Fail on environment problems now, not after the gates.
if [[ "$MODE" == "public" ]]; then
  [[ -n "$SPARKLE_PUBLIC_KEY" ]] || die "public release requires SPARKLE_PUBLIC_ED_KEY so the published feed matches the shipped app"
  # Key continuity: the resolved key is the pinned commit's blob, byte for byte (whitespace aside); the bundle's
  # SUPublicEDKey is held to the same key by require_update_keys after the build.
  PINNED_SPARKLE_KEY="$(pin_git -C "$ROOT" cat-file blob "$COMMIT:SPARKLE_PUBLIC_ED_KEY" 2>/dev/null | tr -d '[:space:]')" || PINNED_SPARKLE_KEY=""
  [[ "$SPARKLE_PUBLIC_KEY" == "$PINNED_SPARKLE_KEY" ]] || die "public release Sparkle public key mismatch: the resolved key differs from SPARKLE_PUBLIC_ED_KEY of $COMMIT; refusing to build or publish"
  if [[ "$PUBLISH" == true ]]; then
    release_preflight "$ROOT"
    command -v gh >/dev/null || die "public publish requires gh CLI"
    gh auth status >/dev/null || die "public publish requires gh auth"
    verify_remote_release_tag
  else
    release_preflight "$ROOT" --allow-missing-tag
  fi
  nmh_notary_upload_endpoint_reachable || die "notary upload endpoint $NMH_NOTARY_UPLOAD_HOST is unreachable over IPv4; notarytool would time out after the gates"
  xcrun notarytool history --keychain-profile "$NMH_NOTARY_PROFILE" >/dev/null 2>&1 || die "notary credentials for keychain profile $NMH_NOTARY_PROFILE do not work"
  # Sparkle offers an update only when sparkle:version (CFBundleVersion, the commit count) grows. Compare against
  # the feed installed apps poll: a release cut from another clone or a side branch would never be offered.
  LIVE_BUILD_NUMBER="$(nmh_live_feed_max_build_number)" || die "could not read the live update feed to prove the build number advances"
  if (( BUILD_NUMBER <= LIVE_BUILD_NUMBER )); then
    die "CFBundleVersion $BUILD_NUMBER does not exceed the published sparkle:version $LIVE_BUILD_NUMBER; installed apps would never be offered this release (build from the public history, see docs/release.md)"
  fi
  printf 'build number %s advances the live feed (%s)\n' "$BUILD_NUMBER" "$LIVE_BUILD_NUMBER"
fi
! nmh_console_locked || die "the release gates drive the app's UI; unlock the screen first (macOS hides window content from accessibility while the console is locked)"
require_clean_release_worktree "$LIVE_ROOT"

rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"
LOG_FILE="${LOG_FILE:-$RELEASE_DIR/release.log}"
mkdir -p "$(dirname "$LOG_FILE")"
: >"$LOG_FILE"
log "release identity"
printf 'version=%s\nbundle_id=%s\ncommit=%s\ntag=%s\nbuild_id=%s\nbuild_number=%s\narchitectures=%s\nminimum_macos=%s\nsigning_identity=%s\nmode=%s\npinned_source=%s\n' \
  "$VERSION" "$BUNDLE_ID" "$COMMIT" "$TAG" "$BUILD_ID" "$BUILD_NUMBER" "$RELEASE_ARCHITECTURES" "$MIN_MACOS_VERSION" \
  "$SIGNING_IDENTITY" "$MODE" "$STAGE_SRC" | tee -a "$LOG_FILE"

# The pinned checkout again, right before the gates: a file changed after the pin (during the live-feed request,
# say) must not reach a gate, and nothing untracked may join it.
require_pinned_bytes "$ROOT"
require_clean_release_worktree "$ROOT"
log "version, release notes and public-tree hygiene"
run version-verify "$ROOT/script/release-version-verify.sh"
RELEASE_NOTES="$RELEASE_DIR/NikoMusicHub-$VERSION-release-notes.md"
run release-notes extract_release_notes "$RELEASE_NOTES"
run hygiene "$ROOT/script/public-tree-hygiene.sh" --public-release

log "local gates"
run ci "$ROOT/script/ci.sh"
run e2e env NMH_STRICT_UI_E2E=1 "$ROOT/script/e2e_user_smoke.sh"
run release-config "$ROOT/script/ci.sh" --release
run thread-sanitizer "$ROOT/script/ci.sh" --tsan

log "build app bundle"
# And right before the build: a tracked file a gate changed must not be built or sourced.
require_pinned_bytes "$ROOT"
# app_lifecycle.sh takes its root from its own path, so SwiftPM builds in <pinned>/.build into <pinned>/dist; the
# app is then staged into the release output, which outlives the pinned worktree.
export NMH_DIST_DIR="$ROOT/dist/release-build" NMH_MARKETING_VERSION="$VERSION" NMH_BUILD_VERSION="$BUILD_NUMBER" \
  NMH_BUILD_ID="$BUILD_ID" NMH_BUILD_CONFIGURATION=release NMH_SOURCE_COMMIT="$COMMIT" \
  NMH_SIGNING_IDENTITY="$SIGNING_IDENTITY"
mkdir -p "$NMH_DIST_DIR"
# shellcheck source=lib/app_lifecycle.sh
source "$ROOT/script/lib/app_lifecycle.sh"
nmh_build_bundle
APP="$RELEASE_DIR/build/NikoMusicHub.app"
mkdir -p "$RELEASE_DIR/build"
/usr/bin/ditto "$NMH_APP_BUNDLE" "$APP"
run version-verify-bundle "$ROOT/script/release-version-verify.sh" --bundle "$APP"
require_update_keys "$APP"

log "app signature validation"
run codesign-verify codesign --verify --deep --strict --verbose=2 "$APP"
if [[ "$MODE" == "public" ]]; then
  require_release_identity "$APP"
  run secure-timestamps require_secure_timestamps "$APP"
fi
run app-entitlements require_expected_entitlements "$APP"
if [[ "$MODE" == "public" ]]; then
  APP_ZIP="$RELEASE_DIR/NikoMusicHub-$VERSION-app-notary.zip"
  run ditto ditto -c -k --keepParent "$APP" "$APP_ZIP"
  log "notarize and staple app"
  notarize app "$APP_ZIP"
  run staple-app xcrun stapler staple "$APP"
  run validate-staple-app xcrun stapler validate "$APP"
  run spctl-app spctl --assess --type execute --verbose "$APP"
else
  echo "LOCAL-ONLY: app is ad-hoc signed and intentionally not notarized" | tee -a "$LOG_FILE"
fi

log "package dmg"
DMG="$RELEASE_DIR/$ARTIFACT_NAME"
run hdiutil-create hdiutil create -volname "Niko Music Hub $VERSION" -srcfolder "$APP" -ov -format UDZO "$DMG"
if [[ "$MODE" == "public" ]]; then
  # Without an explicit identifier codesign derives one from the file name and truncates it at the first dot.
  run sign-dmg codesign --force --timestamp --identifier "$BUNDLE_ID.dmg" --sign "$NMH_DEVELOPER_ID_APPLICATION" "$DMG"
  log "notarize and staple dmg"
  notarize dmg "$DMG"
  run staple-dmg xcrun stapler staple "$DMG"
fi

log "checksums"
(cd "$RELEASE_DIR" && shasum -a 256 "$ARTIFACT_NAME" >"$ARTIFACT_NAME.sha256")
verify_dmg "$DMG" candidate

# The asset name is fixed: SUFeedURL points at releases/latest/download/appcast.xml.
APPCAST="$RELEASE_DIR/appcast.xml"
log "update feed"
if [[ -z "$SPARKLE_PUBLIC_KEY" ]]; then
  APPCAST=""
  echo "LOCAL-ONLY: update feed skipped because no SPARKLE_PUBLIC_ED_KEY is configured" | tee -a "$LOG_FILE"
elif [[ "$MODE" == "local-only" && -z "${NMH_SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
  APPCAST=""
  echo "LOCAL-ONLY: update feed skipped; set NMH_SPARKLE_PRIVATE_KEY_FILE to a throwaway private key and configure its matching SPARKLE_PUBLIC_ED_KEY to generate a test feed" | tee -a "$LOG_FILE"
else
  run update-feed generate_update_feed "$DMG" "$RELEASE_NOTES"
  validate_update_feed "$APP"
  if [[ "$MODE" == public ]]; then
    record_validated_assets
  fi
fi

log "publication"
if [[ "$PUBLISH" == true ]]; then
  run remote-tag-before-create verify_remote_release_tag
  # The re-hash and the upload are adjacent: no step may run between them.
  require_validated_assets_unchanged
  run gh-release-create gh release create "$TAG" "${VALIDATED_ASSETS[@]}" --verify-tag --title "Niko Music Hub $VERSION" --notes-file "$RELEASE_NOTES"
  run remote-tag-after-create verify_remote_release_tag
  run hosted-release-contract verify_hosted_release_contract "$RELEASE_DIR/hosted-release.json" "$ARTIFACT_NAME" "$ARTIFACT_NAME.sha256" appcast.xml
  HOSTED_DIR="$RELEASE_DIR/hosted-download"
  mkdir -p "$HOSTED_DIR"
  gh release download "$TAG" --dir "$HOSTED_DIR" --pattern "$ARTIFACT_NAME" --pattern "$ARTIFACT_NAME.sha256" --pattern appcast.xml
  run hosted-asset-byte-equality verify_hosted_release_asset_bytes "$HOSTED_DIR" "$DMG" "$DMG.sha256" "$APPCAST"
  verify_hosted_release_digests "$HOSTED_DIR"
  # The hosted feed is what installed apps poll, so verify it where it landed.
  run validate-hosted-update-feed "$ROOT/script/validate-update-feed.py" \
    --appcast "$HOSTED_DIR/appcast.xml" \
    --artifact "$HOSTED_DIR/$ARTIFACT_NAME" \
    --app "$APP" \
    --version "$VERSION" \
    --build-number "$BUILD_NUMBER" \
    --minimum-macos "$MIN_MACOS_VERSION" \
    --architectures "$RELEASE_ARCHITECTURES" \
    --expected-enclosure-url "$(nmh_release_download_url_prefix "$TAG")$ARTIFACT_NAME"
  verify_dmg "$HOSTED_DIR/$ARTIFACT_NAME" hosted
elif [[ "$DRY_RUN_PUBLISH" == true ]]; then
  echo "DRY-RUN: publication skipped after full local public artifact validation" | tee -a "$LOG_FILE"
else
  echo "LOCAL-ONLY: nothing published" | tee -a "$LOG_FILE"
fi
echo "release finished: mode=$MODE commit=$COMMIT build_id=$BUILD_ID artifact=$DMG log=$LOG_FILE" | tee -a "$LOG_FILE"
}

main "$@"; exit
