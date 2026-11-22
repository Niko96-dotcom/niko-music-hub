#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../script/lib/app_lifecycle.sh
source "$ROOT/script/lib/app_lifecycle.sh" --release-env
TMP="$(mktemp -d "${TMPDIR:-/tmp}/nmh-release-tests.XXXXXX")"
DIRTY_PROBE="$ROOT/release-script-dirty-probe-$$.txt"
trap 'rm -rf "$TMP"; rm -f "$DIRTY_PROBE"' EXIT

# These tests intentionally exercise the missing-credential fail-closed path.
# Keep them deterministic when the surrounding public release command has
# valid signing/notary/UAT credentials in its environment.
unset NMH_DEVELOPER_ID_APPLICATION NMH_NOTARY_PROFILE NMH_RELEASE_UAT_EVIDENCE
# The parent runner's output belongs to its checkout, not these nested fixtures.
# Each output-path test below supplies its own override explicitly.
unset NMH_RELEASE_DIR NMH_RELEASE_LOG

assert_fail() {
  local name="$1"
  shift
  if "$@" >"$TMP/$name.out" 2>"$TMP/$name.err"; then
    echo "expected failure but command passed: $name" >&2
    exit 1
  fi
}

assert_pass() {
  local name="$1"
  shift
  "$@" >"$TMP/$name.out" 2>"$TMP/$name.err"
}

assert_contains() {
  local file="$1"
  local needle="$2"
  if ! grep -Fq -- "$needle" "$file"; then
    echo "expected '$needle' in $file" >&2
    sed -n '1,120p' "$file" >&2
    exit 1
  fi
}

assert_not_contains() {
  local file="$1"
  local needle="$2"
  if grep -Fq -- "$needle" "$file"; then
    echo "did not expect '$needle' in $file" >&2
    exit 1
  fi
}

line_number() {
  local needle="$1"
  local file="$2"
  # Anchored ^...$ targets the actual invocation line (trimmed exact match),
  # not the function definition (which carries '() {'). Plain needles keep
  # the historical substring behavior for all other order checks.
  case "$needle" in
    ^*\$)
      local inner="${needle#^}"
      inner="${inner%$}"
      awk -v needle="$inner" '{ line=$0; sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line); if (line == needle) { print NR; exit } }' "$file"
      ;;
    *)
      awk -v needle="$needle" 'index($0, needle) { print NR; exit }' "$file"
      ;;
  esac
}

assert_order() {
  local first="$1"
  local second="$2"
  local file="$3"
  local first_line second_line
  first_line="$(line_number "$first" "$file")"
  second_line="$(line_number "$second" "$file")"
  if [[ -z "$first_line" || -z "$second_line" || "$first_line" -ge "$second_line" ]]; then
    echo "expected '$first' before '$second' in $file" >&2
    exit 1
  fi
}

echo "== release version verifier =="
assert_pass version-ok "$ROOT/script/release-version-verify.sh"
assert_fail stale-version "$ROOT/script/release-version-verify.sh" --previous-version 1.4
assert_contains "$TMP/stale-version.err" "previous version 1.4 appears outside allowlist"
# A git grep error (exit > 1) must fail the stale-version check, not pass it.
mkdir -p "$TMP/fake-git-bin"
printf '#!/usr/bin/env bash\necho "fatal: fake git error" >&2\nexit 128\n' >"$TMP/fake-git-bin/git"
chmod +x "$TMP/fake-git-bin/git"
assert_fail stale-version-git-error env PATH="$TMP/fake-git-bin:$PATH" "$ROOT/script/release-version-verify.sh" --previous-version 0.0.0-not-present
assert_contains "$TMP/stale-version-git-error.err" "git grep for previous version 0.0.0-not-present failed (exit 128)"

echo "== permanent bundle identity =="
EXPECTED_BUNDLE_ID="$(tr -d '[:space:]' <"$ROOT/BUNDLE_ID")"
EXPECTED_MIN_MACOS="$(nmh_release_min_macos_version)"
EXPECTED_ARCHITECTURES="$(nmh_release_architectures)"
[[ "$EXPECTED_BUNDLE_ID" == "com.niko96.NikoMusicHub" ]] || {
  echo "unexpected canonical bundle identifier: $EXPECTED_BUNDLE_ID" >&2
  exit 1
}
assert_fail bundle-id-override env NMH_BUNDLE_ID=local.niko-music-hub.app bash -c "source '$ROOT/script/lib/app_lifecycle.sh'"
assert_contains "$TMP/bundle-id-override.err" "does not match canonical"
assert_fail derived-output-override env NMH_APP_BUNDLE="$TMP/unsafe.app" bash -c "source '$ROOT/script/lib/app_lifecycle.sh'"
assert_contains "$TMP/derived-output-override.err" "derived from NMH_DIST_DIR"
assert_fail output-outside-repo env NMH_DIST_DIR="$TMP/outside" bash -c "source '$ROOT/script/lib/app_lifecycle.sh'"
assert_contains "$TMP/output-outside-repo.err" "output directory must stay beneath"
assert_pass lifecycle-missing-target bash -c "source '$ROOT/script/lib/app_lifecycle.sh'; nmh_stop_app_binary '$TMP/Missing.app/Contents/MacOS/NikoMusicHub' true"
assert_fail lifecycle-relative-target bash -c "source '$ROOT/script/lib/app_lifecycle.sh'; nmh_stop_app_binary 'relative/NikoMusicHub' true"
assert_contains "$TMP/lifecycle-relative-target.err" "app binary path must be absolute"
# A path longer than the 79-column non-tty ps width must still be found.
LONG_BINARY_DIR="$TMP/long-path-$(printf 'x%.0s' {1..120})/LongPath.app/Contents/MacOS"
mkdir -p "$LONG_BINARY_DIR"
cp /bin/sleep "$LONG_BINARY_DIR/NikoMusicHub"
# macOS kills a copied platform binary at launch unless it is signed again.
/usr/bin/codesign --force --sign - "$LONG_BINARY_DIR/NikoMusicHub" >/dev/null 2>&1
"$LONG_BINARY_DIR/NikoMusicHub" 30 </dev/null >/dev/null 2>&1 &
LONG_BINARY_PID=$!
assert_pass lifecycle-long-path bash -c "source '$ROOT/script/lib/app_lifecycle.sh'; nmh_running_app_binary_pids '$LONG_BINARY_DIR/NikoMusicHub'" </dev/null
kill "$LONG_BINARY_PID" >/dev/null 2>&1 || true
wait "$LONG_BINARY_PID" 2>/dev/null || true
if ! grep -qx "$LONG_BINARY_PID" "$TMP/lifecycle-long-path.out"; then
  echo "expected pid $LONG_BINARY_PID for long app binary path" >&2
  exit 1
fi
# A failed nested Sparkle helper signature must fail nmh_sign_bundle itself and
# stop before the app wrapper is signed. The dev path calls the function as an
# `if !` condition, where errexit is off, so only an explicit return makes the
# ad-hoc fallback run instead of leaving a bundle with mixed signatures.
SIGN_FIXTURE="$TMP/sign-fixture"
mkdir -p "$SIGN_FIXTURE/Sparkle.framework/Versions/B"
: >"$SIGN_FIXTURE/Sparkle.framework/Versions/B/Autoupdate"
assert_fail lifecycle-nested-sign-failure bash -c '
  source "$1/script/lib/app_lifecycle.sh"
  NMH_SPARKLE_FRAMEWORK="$2/Sparkle.framework"
  codesign_log="$2/codesign-calls.log"
  # Shadow the absolute codesign path; the last argument is the signed target.
  /usr/bin/codesign() {
    local target
    for target; do :; done
    printf "%s\n" "$target" >>"$codesign_log"
    if [[ "$target" == */Autoupdate ]]; then
      echo "codesign shim: refusing $target" >&2
      return 1
    fi
    return 0
  }
  nmh_sign_bundle -
' _ "$ROOT" "$SIGN_FIXTURE"
assert_contains "$SIGN_FIXTURE/codesign-calls.log" "/Versions/B/Autoupdate"
if grep -Fq -- ".app" "$SIGN_FIXTURE/codesign-calls.log"; then
  echo "nmh_sign_bundle must stop at the first failed nested signature, not sign the app wrapper" >&2
  exit 1
fi

BUNDLE="$TMP/Test.app"
mkdir -p "$BUNDLE/Contents"
cat >"$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$EXPECTED_BUNDLE_ID</string>
  <key>CFBundleShortVersionString</key><string>$(cat "$ROOT/VERSION")</string>
  <key>NMHBuildID</key><string>$(cat "$ROOT/VERSION")+test</string>
  <key>LSMinimumSystemVersion</key><string>$EXPECTED_MIN_MACOS</string>
</dict></plist>
PLIST
assert_pass bundle-id-ok "$ROOT/script/release-version-verify.sh" --bundle "$BUNDLE"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.niko-music-hub.app' "$BUNDLE/Contents/Info.plist"
assert_fail bundle-id-placeholder "$ROOT/script/release-version-verify.sh" --bundle "$BUNDLE"
assert_contains "$TMP/bundle-id-placeholder.err" "release identity violation"

echo "== public-tree hygiene =="
assert_pass hygiene "$ROOT/script/public-tree-hygiene.sh"
PUBLIC_TREE="$TMP/public-tree"
mkdir -p "$PUBLIC_TREE/script" "$PUBLIC_TREE/.planning" "$PUBLIC_TREE/docs"
cp "$ROOT/script/public-tree-hygiene.sh" "$PUBLIC_TREE/script/public-tree-hygiene.sh"
chmod +x "$PUBLIC_TREE/script/public-tree-hygiene.sh"
git -C "$PUBLIC_TREE" init -q
git -C "$PUBLIC_TREE" config user.name "Release Test"
git -C "$PUBLIC_TREE" config user.email "release-test@example.invalid"
printf 'local proof: /Users/private-user/Music/project.cpr\n' >"$PUBLIC_TREE/docs/uat.md"
printf 'private planning state\n' >"$PUBLIC_TREE/.planning/STATE.md"
# The fake key is assembled at runtime so this test file never carries a
# credential-shaped string itself.
HYGIENE_FAKE_KEY="AKIA""FAKEFAKEFAKEFAKE"
printf 'notes\naws: %s\n' "$HYGIENE_FAKE_KEY" >"$PUBLIC_TREE/docs/notes.md"
# Current token formats put a '-' or '_' segment right after the prefix.
HYGIENE_FAKE_FORMATS=(
  "sk-ant-""api03-FakeFake_Fake-FakeFakeFakeFake"
  "sk-proj-""FakeFake_Fake-FakeFakeFakeFake"
  "github_pat_""11FAKEFAKEFAKEFAKEFAKE_fakefake"
  "sk_live_""FakeFakeFakeFakeFakeFake"
  "-----BEGIN ENCRYPTED ""PRIVATE KEY-----"
)
printf '%s\n' "${HYGIENE_FAKE_FORMATS[@]}" >>"$PUBLIC_TREE/docs/notes.md"
git -C "$PUBLIC_TREE" add .planning/STATE.md docs/uat.md docs/notes.md
git -C "$PUBLIC_TREE" commit -qm initial
assert_fail hygiene-public-private-state "$PUBLIC_TREE/script/public-tree-hygiene.sh" --public-release
assert_contains "$TMP/hygiene-public-private-state.err" "private planning or agent state"
assert_contains "$TMP/hygiene-public-private-state.err" "real home-directory path"
# A credential hit names file and line, but never echoes the secret itself
# (the report is teed into the release log).
assert_contains "$TMP/hygiene-public-private-state.err" "docs/notes.md:2: credential-shaped string"
assert_not_contains "$TMP/hygiene-public-private-state.err" "$HYGIENE_FAKE_KEY"
for hygiene_line in 3 4 5 6 7; do
  assert_contains "$TMP/hygiene-public-private-state.err" "docs/notes.md:$hygiene_line: credential-shaped string"
done
assert_contains "$TMP/hygiene-public-private-state.err" "docs/uat.md:1: real home-directory path"
assert_not_contains "$TMP/hygiene-public-private-state.err" "/Users/private-user"
HYGIENE_NO_RG_BIN="$TMP/hygiene-no-rg-bin"
mkdir -p "$HYGIENE_NO_RG_BIN"
for tool in bash git dirname find sort; do
  ln -sf "$(command -v "$tool")" "$HYGIENE_NO_RG_BIN/$tool"
done
assert_fail hygiene-missing-rg env PATH="$HYGIENE_NO_RG_BIN" "$ROOT/script/public-tree-hygiene.sh"
assert_contains "$TMP/hygiene-missing-rg.err" "requires ripgrep (rg)"
# NMH_PUBLIC_TREE_STRICT_PLANNING is the environment form of --public-release: a tracked .planning/ file fails.
STRICT_TREE="$TMP/strict-tree"
mkdir -p "$STRICT_TREE/script" "$STRICT_TREE/.planning"
cp "$ROOT/script/public-tree-hygiene.sh" "$STRICT_TREE/script/public-tree-hygiene.sh"
printf 'plans\n' >"$STRICT_TREE/.planning/notes.md"
git -C "$STRICT_TREE" init -q
git -C "$STRICT_TREE" add .planning/notes.md script/public-tree-hygiene.sh
assert_pass hygiene-ordinary-planning bash "$STRICT_TREE/script/public-tree-hygiene.sh"
assert_fail hygiene-strict-planning env NMH_PUBLIC_TREE_STRICT_PLANNING=1 bash "$STRICT_TREE/script/public-tree-hygiene.sh"
assert_contains "$TMP/hygiene-strict-planning.err" ".planning/notes.md: public source tree must not ship private planning or agent state"

echo "== checksum basename validation =="
CHECK_DIR="$TMP/checksum"
mkdir -p "$CHECK_DIR"
printf 'payload' >"$CHECK_DIR/NikoMusicHub-test.dmg"
(cd "$CHECK_DIR" && shasum -a 256 NikoMusicHub-test.dmg >NikoMusicHub-test.dmg.sha256)
if grep -q '/' "$CHECK_DIR/NikoMusicHub-test.dmg.sha256"; then
  echo "checksum file unexpectedly contains a path" >&2
  exit 1
fi

assert_order 'log "local gates"' 'run ci "$ROOT/script/ci.sh"' "$ROOT/script/release-all.sh"
assert_contains "$ROOT/script/release-all.sh" 'run ci "$ROOT/script/ci.sh"'
assert_contains "$ROOT/script/release-all.sh" 'run e2e env NMH_STRICT_UI_E2E=1 "$ROOT/script/e2e_user_smoke.sh"'
# E2E launches use per-process suite env only; cleanup must never touch session-wide launchctl state.
assert_not_contains "$ROOT/script/e2e_user_smoke.sh" 'launchctl'
assert_contains "$ROOT/script/release-all.sh" 'run hygiene "$ROOT/script/public-tree-hygiene.sh" --public-release'
assert_contains "$ROOT/script/release-all.sh" 'require_clean_release_worktree'
assert_contains "$ROOT/script/release-all.sh" 'use ./script/dev.sh run for dirty local development builds'

echo "== release command order stays fail-closed =="
assert_order 'log "build app bundle"' 'log "package dmg"' "$ROOT/script/release-all.sh"
assert_order 'log "package dmg"' 'log "checksums"' "$ROOT/script/release-all.sh"
assert_order 'log "checksums"' 'log "publication"' "$ROOT/script/release-all.sh"
assert_order 'verify_dmg "$DMG" candidate' 'log "publication"' "$ROOT/script/release-all.sh"
assert_order 'log "app signature validation"' 'log "checksums"' "$ROOT/script/release-all.sh"
assert_order 'notarize dmg "$DMG"' 'log "checksums"' "$ROOT/script/release-all.sh"
assert_order 'run secure-timestamps require_secure_timestamps' 'notarize app "$APP_ZIP"' "$ROOT/script/release-all.sh"
assert_order 'run hdiutil-create' '(cd "$RELEASE_DIR" && shasum' "$ROOT/script/release-all.sh"
assert_contains "$ROOT/script/release-all.sh" 'nmh_validate_release_host_architecture'
assert_contains "$ROOT/script/release-all.sh" '--architectures "$RELEASE_ARCHITECTURES"'
assert_contains "$ROOT/script/release-all.sh" '--minimum-macos "$MIN_MACOS_VERSION"'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" 'lipo -archs "$binary"'
assert_contains "$ROOT/script/release-all.sh" 'grep -Fxq "Authority=$NMH_DEVELOPER_ID_APPLICATION"'
assert_contains "$ROOT/script/release-all.sh" '== "$name" ]] || die "checksum file does not name $name"'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" 'NMH_BUILD_CONFIGURATION="${NMH_BUILD_CONFIGURATION:-debug}"'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" 'swift build -c "$NMH_BUILD_CONFIGURATION" --product "$NMH_APP_NAME" --explicit-target-dependency-import-check error'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" 'nmh_running_dist_app_pids'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" 'nmh_stop_app_binary()'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" 'refusing to signal unrelated installed copies'
assert_contains "$ROOT/script/release-all.sh" 'NMH_BUILD_CONFIGURATION=release NMH_SOURCE_COMMIT="$COMMIT"'
assert_contains "$ROOT/script/release-all.sh" 'verify_dmg "$DMG" candidate'
assert_contains "$ROOT/script/release-all.sh" 'verify_dmg "$HOSTED_DIR/$ARTIFACT_NAME" hosted'
assert_contains "$ROOT/script/release-all.sh" 'NMH_EXPECTED_SOURCE_COMMIT="$COMMIT"'
assert_contains "$ROOT/script/release-all.sh" 'NMH_EXPECTED_BUILD_CONFIGURATION=release'
assert_contains "$ROOT/script/release-all.sh" 'nmh_verify_app_bundle "$installed"'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" '"NMHSourceCommit|${NMH_EXPECTED_SOURCE_COMMIT:-}"'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" '"NMHBuildConfiguration|${NMH_EXPECTED_BUILD_CONFIGURATION:-}"'
assert_contains "$ROOT/script/dev.sh" 'NMH_EXPECTED_SOURCE_COMMIT="$NMH_SOURCE_COMMIT"'
# dev.sh install stops only the app at its destination, never the dist app, and only after verification.
assert_order 'nmh_verify_app_bundle "$staged"' 'nmh_stop_app_binary "$app/Contents/MacOS/$NMH_APP_NAME" true' "$ROOT/script/dev.sh"
assert_order 'nmh_stop_app_binary "$app/Contents/MacOS/$NMH_APP_NAME" true' 'swap_into_place "$staged" "$app"' "$ROOT/script/dev.sh"

echo "== remote publication integrity stays fail-closed =="
assert_contains "$ROOT/script/release-all.sh" 'git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}"'
assert_contains "$ROOT/script/release-all.sh" 'remote tag $TAG on origin to resolve exactly to local release commit $COMMIT'
assert_contains "$ROOT/script/release-all.sh" 'run gh-release-create gh release create "$TAG"'
assert_contains "$ROOT/script/release-all.sh" '--verify-tag'
assert_contains "$ROOT/script/release-all.sh" 'verify_hosted_release_contract'
assert_contains "$ROOT/script/release-all.sh" 'actual_name_set != expected_names'
assert_contains "$ROOT/script/release-all.sh" 'asset.get("state") != "uploaded"'
assert_contains "$ROOT/script/release-all.sh" 'cmp -s "$source" "$hosted"'
assert_not_contains "$ROOT/script/release-all.sh" 'gh release view "$TAG" >/dev/null 2>&1 ||'
assert_not_contains "$ROOT/script/release-all.sh" 'gh release upload "$TAG"'
assert_not_contains "$ROOT/script/release-all.sh" '--clobber'
assert_order 'run remote-tag-before-create verify_remote_release_tag' 'run gh-release-create gh release create "$TAG"' "$ROOT/script/release-all.sh"
assert_order 'run gh-release-create gh release create "$TAG"' 'run remote-tag-after-create verify_remote_release_tag' "$ROOT/script/release-all.sh"
assert_order 'run remote-tag-after-create verify_remote_release_tag' 'run hosted-release-contract verify_hosted_release_contract' "$ROOT/script/release-all.sh"
assert_order 'run hosted-release-contract verify_hosted_release_contract' 'run hosted-asset-byte-equality verify_hosted_release_asset_bytes' "$ROOT/script/release-all.sh"

echo "== hardened runtime output variants are accepted =="
for script in "$ROOT/script/release-all.sh"; do
  grep -Fq 'Runtime\ Version' "$script" || {
    echo "missing Runtime Version verifier in $script" >&2
    exit 1
  }
  grep -Fq 'flags=.*runtime' "$script" || {
    echo "missing runtime flags verifier in $script" >&2
    exit 1
  }
done

echo "== public mode rejects ordinary test skipping =="
assert_fail public-skip-tests "$ROOT/script/release-all.sh" --public --dry-run-publish --skip-tests
assert_contains "$TMP/public-skip-tests.err" "usage:"

echo "== public mode fails closed without credentials (clean-prerequisite aware) =="
# The candidate checkout carries uncommitted test edits during development, so the
# pinning clean prerequisite fires before credential checks. Both are fail-closed;
# the clean-fixture credential contract (exact NMH_DEVELOPER_ID_APPLICATION) is
# proven hermetically by Tests/test_release_pipeline_provenance.py orchestration.
if [[ -n "$(git -C "$ROOT" status --porcelain=v1 --untracked-files=all)" ]]; then
  assert_fail public-dirty-blocks-creds "$ROOT/script/release-all.sh" --public --dry-run-publish
  assert_contains "$TMP/public-dirty-blocks-creds.err" "release artifacts require a completely clean working tree"
else
  assert_fail public-missing-creds "$ROOT/script/release-all.sh" --public --dry-run-publish
  assert_contains "$TMP/public-missing-creds.err" "NMH_DEVELOPER_ID_APPLICATION"
fi
# Pinning order stays fail-closed: overrides rejected before pinning, clean
# prerequisite before snapshot, snapshot before gates/build/metadata.
assert_order 'for var in "${PUBLIC_REFUSED_OVERRIDES[@]}"; do' '^require_clean_release_worktree "$LIVE_ROOT"$' "$ROOT/script/release-all.sh"
assert_order '^require_clean_release_worktree "$LIVE_ROOT"$' 'worktree add --detach "$STAGE_SRC" "$COMMIT"' "$ROOT/script/release-all.sh"
assert_order 'worktree add --detach "$STAGE_SRC" "$COMMIT"' 'ROOT="$STAGE_SRC"' "$ROOT/script/release-all.sh"
assert_order 'ROOT="$STAGE_SRC"' 'run ci "$ROOT/script/ci.sh"' "$ROOT/script/release-all.sh"
assert_contains "$ROOT/script/release-all.sh" 'running release-all.sh differs from pinned commit'

echo "== public mode refuses the test stub bundle hook =="
assert_contains "$ROOT/script/release-all.sh" 'NMH_SIGNING_IDENTITY NMH_RELEASE_TEST_MODE)'
assert_fail public-test-mode env NMH_DEVELOPER_ID_APPLICATION=test NMH_NOTARY_PROFILE=test NMH_RELEASE_UAT_EVIDENCE=/dev/null NMH_RELEASE_TEST_MODE=1 "$ROOT/script/release-all.sh" --public --dry-run-publish
assert_contains "$TMP/public-test-mode.err" "NMH_RELEASE_TEST_MODE"

echo "== isolated product build writes snapshot dist, stages release build =="
assert_contains "$ROOT/script/release-all.sh" 'export NMH_DIST_DIR="$ROOT/dist/release-build"'
assert_contains "$ROOT/script/release-all.sh" '/usr/bin/ditto "$NMH_APP_BUNDLE" "$APP"'
assert_not_contains "$ROOT/script/release-all.sh" 'export NMH_DIST_DIR="$RELEASE_DIR'
assert_not_contains "$ROOT/script/release-all.sh" 'NMH_ROOT_DIR="$STAGE_SRC"'

echo "== post-pin preflight reads pinned snapshot, not live checkout =="
assert_contains "$ROOT/script/release-all.sh" 'release_preflight "$ROOT"'
assert_not_contains "$ROOT/script/release-all.sh" 'release_preflight "$LIVE_ROOT"'

echo "== release log in a subdirectory survives the release dir wipe =="
assert_contains "$ROOT/script/release-all.sh" 'mkdir -p "$(dirname "$LOG_FILE")"'

echo "== explicit local-only mode does not publish =="
assert_fail local-publish "$ROOT/script/release-all.sh" --local-only --publish
assert_contains "$TMP/local-publish.err" "local-only release cannot publish"
assert_fail release-output-outside-repo env NMH_RELEASE_DIR="$TMP" "$ROOT/script/release-all.sh" --local-only
assert_contains "$TMP/release-output-outside-repo.err" "release output must be a child"
printf 'intentional dirty-worktree probe\n' >"$DIRTY_PROBE"
assert_fail local-dirty-worktree env NMH_RELEASE_DIR="$ROOT/dist/release-script-test-dirty-$$" "$ROOT/script/release-all.sh" --local-only
assert_contains "$TMP/local-dirty-worktree.err" "release artifacts require a completely clean working tree"
rm -f "$DIRTY_PROBE"

echo "== clean tagged checkout preflight =="
PREFLIGHT_FN="$(awk '/^release_preflight\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$ROOT/script/release-all.sh")"
SWIFT_SELECT_FN="$(awk '/^release_swift_version\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$ROOT/script/release-all.sh")"
release_preflight_of() {
  bash -c "set -euo pipefail; $SWIFT_SELECT_FN; $PREFLIGHT_FN; release_preflight \"\$@\"" _ "$@"
}
PREFLIGHT_REPO="$TMP/preflight-repo"
mkdir -p "$PREFLIGHT_REPO"
git -C "$PREFLIGHT_REPO" init -q
git -C "$PREFLIGHT_REPO" config user.name "Release Test"
git -C "$PREFLIGHT_REPO" config user.email "release-test@example.invalid"
printf '%s\n' "$(cat "$ROOT/VERSION")" >"$PREFLIGHT_REPO/VERSION"
git -C "$PREFLIGHT_REPO" add VERSION
git -C "$PREFLIGHT_REPO" commit -qm initial
# The preflight compares local release tags against origin; give the fixture a
# bare origin that already carries an older release tag at the same object.
PREFLIGHT_ORIGIN="$TMP/preflight-origin.git"
git init -q --bare "$PREFLIGHT_ORIGIN"
git -C "$PREFLIGHT_REPO" remote add origin "$PREFLIGHT_ORIGIN"
git -C "$PREFLIGHT_REPO" tag v0.0.1
git -C "$PREFLIGHT_REPO" push -q origin v0.0.1
git -C "$PREFLIGHT_REPO" tag "v$(cat "$ROOT/VERSION")"
assert_pass preflight-clean release_preflight_of "$PREFLIGHT_REPO"
printf 'dirty\n' >"$PREFLIGHT_REPO/untracked.txt"
assert_fail preflight-dirty release_preflight_of "$PREFLIGHT_REPO"
assert_contains "$TMP/preflight-dirty.err" "completely clean working tree"
rm -f "$PREFLIGHT_REPO/untracked.txt"

echo "== local release tags must mirror origin =="
# A local-only tag anchors history that never went through the public filter.
git -C "$PREFLIGHT_REPO" tag v0.0.2
assert_fail preflight-stray-tag release_preflight_of "$PREFLIGHT_REPO"
assert_contains "$TMP/preflight-stray-tag.err" "local tag v0.0.2"
assert_contains "$TMP/preflight-stray-tag.err" "does not match origin (missing)"
git -C "$PREFLIGHT_REPO" tag -d v0.0.2 >/dev/null
# A tag that exists on both sides but at different objects is just as wrong.
git -C "$PREFLIGHT_REPO" commit -q --allow-empty -m "moves v0.0.1 locally"
git -C "$PREFLIGHT_REPO" tag -f v0.0.1 >/dev/null
assert_fail preflight-moved-tag release_preflight_of "$PREFLIGHT_REPO"
assert_contains "$TMP/preflight-moved-tag.err" "local tag v0.0.1"
git -C "$PREFLIGHT_REPO" tag -f v0.0.1 HEAD~1 >/dev/null
git -C "$PREFLIGHT_REPO" reset -q --hard HEAD~1
git -C "$PREFLIGHT_REPO" tag -f "v$(cat "$ROOT/VERSION")" >/dev/null
assert_pass preflight-mirrored-tags release_preflight_of "$PREFLIGHT_REPO"
# Without an origin nothing can be mirrored, so the preflight must not guess.
git -C "$PREFLIGHT_REPO" remote remove origin
assert_fail preflight-no-origin release_preflight_of "$PREFLIGHT_REPO"
assert_contains "$TMP/preflight-no-origin.err" "could not list release tags on origin"
git -C "$PREFLIGHT_REPO" remote add origin "$PREFLIGHT_ORIGIN"

echo "== publish rehearsal may run before the tag exists, publishing may not =="
git -C "$PREFLIGHT_REPO" tag -d "v$(cat "$ROOT/VERSION")" >/dev/null
assert_fail preflight-untagged release_preflight_of "$PREFLIGHT_REPO"
assert_contains "$TMP/preflight-untagged.err" "to resolve exactly to HEAD"
assert_pass preflight-rehearsal release_preflight_of "$PREFLIGHT_REPO" --allow-missing-tag
assert_contains "$TMP/preflight-rehearsal.out" "not created yet; rehearsal"
git -C "$PREFLIGHT_REPO" tag "v$(cat "$ROOT/VERSION")" HEAD~0 2>/dev/null || true
git -C "$PREFLIGHT_REPO" commit -q --allow-empty -m "moves head past the tag"
assert_fail preflight-stale-tag-rehearsal release_preflight_of "$PREFLIGHT_REPO" --allow-missing-tag
assert_contains "$TMP/preflight-stale-tag-rehearsal.err" "to resolve exactly to HEAD"
grep -Fq -- 'release_preflight "$ROOT" --allow-missing-tag' "$ROOT/script/release-all.sh" || {
  echo "release-all.sh must run the preflight in rehearsal mode for --dry-run-publish" >&2
  exit 1
}
if grep -A1 -F 'if [[ "$PUBLISH" == true ]]; then' "$ROOT/script/release-all.sh" | grep -Fq -- '--allow-missing-tag'; then
  echo "release-all.sh must never allow a missing tag when publishing" >&2
  exit 1
fi

echo "== every Developer ID signature carries a secure timestamp =="
LIFECYCLE="$ROOT/script/lib/app_lifecycle.sh"
grep -Fq -- '--options runtime --timestamp' "$LIFECYCLE" || {
  echo "nmh_sign_bundle must request a secure timestamp for real identities" >&2
  exit 1
}
if [[ "$(grep -c -- '--timestamp=none' "$LIFECYCLE")" != "1" ]]; then
  echo "--timestamp=none may only appear once, in the ad-hoc branch of nmh_sign_bundle" >&2
  exit 1
fi
grep -Fq 'require_secure_timestamps "$APP"' "$ROOT/script/release-all.sh" || {
  echo "public release must assert nested secure timestamps before notarization" >&2
  exit 1
}
grep -Fq 'notarize app "$APP_ZIP"' "$ROOT/script/release-all.sh" || {
  echo "app notarization must go through the retrying notarize helper" >&2
  exit 1
}
grep -Fq 'notarize dmg "$DMG"' "$ROOT/script/release-all.sh" || {
  echo "dmg notarization must go through the retrying notarize helper" >&2
  exit 1
}
grep -Fq 'nmh_console_locked' "$ROOT/script/release-all.sh" || {
  echo "public release must fail fast on a locked console" >&2
  exit 1
}
grep -Fq 'nmh_notary_upload_endpoint_reachable' "$ROOT/script/release-all.sh" || {
  echo "public release must fail fast when the notary upload endpoint is unreachable" >&2
  exit 1
}

echo "== nested code is proven hardened, same-team and entitlement-free before upload =="
SIGNATURE_GATE="$(awk '/^require_secure_timestamps\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$ROOT/script/release-all.sh")"
for needle in 'runtime' 'TeamIdentifier=' '<key>'; do
  grep -Fq -- "$needle" <<<"$SIGNATURE_GATE" || {
    echo "require_secure_timestamps must check '$needle' on every nested component" >&2
    exit 1
  }
done
assert_contains "$ROOT/script/release-all.sh" 'NMH_EXPECTED_APP_ENTITLEMENTS='"'"'{"com.apple.security.device.audio-input":true}'"'"
assert_contains "$ROOT/script/release-all.sh" 'run app-entitlements require_expected_entitlements "$APP"'
assert_order 'run secure-timestamps require_secure_timestamps' 'run app-entitlements require_expected_entitlements' "$ROOT/script/release-all.sh"
assert_order 'run app-entitlements require_expected_entitlements' 'notarize app "$APP_ZIP"' "$ROOT/script/release-all.sh"
assert_contains "$ROOT/script/release-all.sh" 'codesign --force --timestamp --identifier "$BUNDLE_ID.dmg" --sign "$NMH_DEVELOPER_ID_APPLICATION" "$DMG"'
# The recorder's Core Audio tap is the only entitlement the app carries; the
# helpers are signed without --entitlements and without preserved metadata.
if [[ "$(grep -c -- '--entitlements "$NMH_ENTITLEMENTS_PLIST"' "$LIFECYCLE")" != "1" ]]; then
  echo "exactly one codesign call (the app wrapper) may pass --entitlements" >&2
  exit 1
fi
if grep -v '^ *#' "$LIFECYCLE" | grep -Fq -- '--preserve-metadata'; then
  echo "nmh_sign_bundle must not preserve upstream Sparkle metadata (its ad-hoc application-identifier fails notarization)" >&2
  exit 1
fi
for key in com.apple.security.cs.disable-library-validation com.apple.security.cs.allow-unsigned-executable-memory com.apple.security.cs.allow-jit com.apple.security.get-task-allow com.apple.security.app-sandbox; do
  assert_not_contains "$LIFECYCLE" "$key"
done
for key in NSDocumentsFolderUsageDescription NSDesktopFolderUsageDescription NSDownloadsFolderUsageDescription NSRemovableVolumesUsageDescription NSNetworkVolumesUsageDescription NSAudioCaptureUsageDescription NSMicrophoneUsageDescription; do
  assert_contains "$LIFECYCLE" "<key>$key</key>"
done
# macOS asks for the microphone when previews play on an output device that also
# has inputs; the usage text must explain that, not only the recorder.
assert_contains "$LIFECYCLE" 'macOS asks because your sound output also has inputs'
assert_contains "$LIFECYCLE" 'Previews play either way.'

echo "== the build number must advance the live update feed =="
assert_contains "$ROOT/script/release-all.sh" 'LIVE_BUILD_NUMBER="$(nmh_live_feed_max_build_number)"'
assert_contains "$ROOT/script/release-all.sh" 'if (( BUILD_NUMBER <= LIVE_BUILD_NUMBER )); then'
assert_order 'LIVE_BUILD_NUMBER="$(nmh_live_feed_max_build_number)"' 'log "release identity"' "$ROOT/script/release-all.sh"
CURL_STUB="$TMP/curl-stub"
mkdir -p "$CURL_STUB"
cat >"$CURL_STUB/curl" <<'STUB'
#!/usr/bin/env bash
[[ "${CURL_STUB_FAIL:-}" == 1 ]] && exit 22
cat <<'FEED'
<?xml version="1.0" standalone="yes"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
<channel><title>NikoMusicHub</title>
<item><title>0.0.2</title><sparkle:version>368</sparkle:version><sparkle:shortVersionString>0.0.2</sparkle:shortVersionString></item>
<item><title>0.0.1</title><sparkle:version>1201</sparkle:version><sparkle:shortVersionString>0.0.1</sparkle:shortVersionString></item>
</channel></rss>
FEED
STUB
chmod +x "$CURL_STUB/curl"
LIVE_MAX="$(PATH="$CURL_STUB:$PATH" bash -c "source '$ROOT/script/lib/app_lifecycle.sh' --release-env; nmh_live_feed_max_build_number")"
[[ "$LIVE_MAX" == "1201" ]] || {
  echo "nmh_live_feed_max_build_number must return the highest sparkle:version, got '$LIVE_MAX'" >&2
  exit 1
}
if CURL_STUB_FAIL=1 PATH="$CURL_STUB:$PATH" bash -c "set -o pipefail; source '$ROOT/script/lib/app_lifecycle.sh' --release-env; nmh_live_feed_max_build_number" >/dev/null 2>&1; then
  echo "nmh_live_feed_max_build_number must fail when the feed cannot be fetched" >&2
  exit 1
fi
assert_fail public-test-feed env NMH_DEVELOPER_ID_APPLICATION=test NMH_NOTARY_PROFILE=test NMH_RELEASE_UAT_EVIDENCE=/dev/null NMH_UPDATE_FEED_URL=https://example.invalid/appcast.xml "$ROOT/script/release-all.sh" --public --dry-run-publish
assert_contains "$TMP/public-test-feed.err" "public release refuses NMH_UPDATE_FEED_URL"

echo "== notary verdicts are read without pipe races =="
# A `writer | grep -q` pipeline under pipefail can fail with SIGPIPE when grep exits
# early; that turned an Accepted verdict into a failed rehearsal once.
for fn in notarize require_secure_timestamps require_expected_entitlements; do
  if awk "/^$fn\\(\\) \\{/{p=1} p{print} p&&/^}/{exit}" "$ROOT/script/release-all.sh" | grep -v '^ *#' | grep -Eq '\| *grep +-[a-zA-Z]*q'; then
    echo "$fn must not pipe into grep -q (pipefail + SIGPIPE race)" >&2
    exit 1
  fi
done
NOTARY_STUB="$TMP/notary-stub"
mkdir -p "$NOTARY_STUB"
cat >"$NOTARY_STUB/xcrun" <<'STUB'
#!/usr/bin/env bash
# Mimics `notarytool submit --wait` with a verbose Accepted transcript.
for i in $(seq 1 400); do echo "  progress line $i"; done
echo "  id: 00000000-0000-0000-0000-000000000000"
echo "  status: Accepted"
STUB
chmod +x "$NOTARY_STUB/xcrun"
NOTARIZE_FN="$(awk '/^notarize\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$ROOT/script/release-all.sh")"
for i in $(seq 1 25); do
  if ! PATH="$NOTARY_STUB:$PATH" bash -c "set -euo pipefail; LOG_FILE=/dev/null; RELEASE_DIR='$TMP'; NMH_NOTARY_PROFILE=stub; $NOTARIZE_FN; notarize app /dev/null" >/dev/null 2>&1; then
    echo "notarize helper rejected an Accepted verdict on run $i" >&2
    exit 1
  fi
done

echo "== a Rejected notary verdict is final and saves Apple's log =="
# notarytool reports both Invalid and Rejected as final verdicts. Either one must
# fail without retrying and must fetch the log so the reason is in the record.
for verdict in Invalid Rejected; do
  VERDICT_STUB="$TMP/notary-stub-$verdict"
  mkdir -p "$VERDICT_STUB"
  cat >"$VERDICT_STUB/xcrun" <<STUB
#!/usr/bin/env bash
# Mimics \`notarytool submit --wait\` with a $verdict verdict and \`notarytool log\`.
echo "\$*" >>"$VERDICT_STUB/calls"
if [[ "\$2" == "log" ]]; then
  echo '{"status":"$verdict"}'
  exit 0
fi
echo "  id: 11111111-1111-1111-1111-111111111111"
echo "  status: $verdict"
exit 0
STUB
  chmod +x "$VERDICT_STUB/xcrun"
  VERDICT_DIR="$TMP/notary-release-$verdict"
  mkdir -p "$VERDICT_DIR"
  if PATH="$VERDICT_STUB:$PATH" bash -c "set -euo pipefail; LOG_FILE=/dev/null; RELEASE_DIR='$VERDICT_DIR'; NMH_NOTARY_PROFILE=stub; sleep() { :; }; $NOTARIZE_FN; notarize app /dev/null" >/dev/null 2>&1; then
    echo "notarize helper accepted a $verdict verdict" >&2
    exit 1
  fi
  if ! grep -q '^notarytool log 11111111-1111-1111-1111-111111111111 ' "$VERDICT_STUB/calls"; then
    echo "notarize helper did not fetch Apple's log for a $verdict verdict" >&2
    exit 1
  fi
  if [[ "$(grep -c '^notarytool submit ' "$VERDICT_STUB/calls")" != "1" ]]; then
    echo "notarize helper retried a final $verdict verdict" >&2
    exit 1
  fi
  [[ -s "$VERDICT_DIR/notary-app-11111111-1111-1111-1111-111111111111.json" ]] || {
    echo "notarize helper did not save Apple's log next to the release output for a $verdict verdict" >&2
    exit 1
  }
done

echo "== throwaway settings suites are forgotten completely, the real domain never =="
SUITE_PROBE="NikoMusicHubE2E.release-script-test.$(uuidgen)"
defaults write "$SUITE_PROBE" probe -int 1
ISOLATED_DOMAIN="$EXPECTED_BUNDLE_ID.isolated.$(printf '%s' "$SUITE_PROBE" | shasum -a 256 | cut -c1-16)"
defaults write "$ISOLATED_DOMAIN" NSOSPLastRootDirectory -string /fixture-only
bash -c "source '$LIFECYCLE'; nmh_forget_settings_suite '$SUITE_PROBE'"
if [[ -e "$HOME/Library/Preferences/$SUITE_PROBE.plist" ]]; then
  echo "nmh_forget_settings_suite left $SUITE_PROBE.plist behind" >&2
  exit 1
fi
if defaults read "$ISOLATED_DOMAIN" >/dev/null 2>&1; then
  echo "nmh_forget_settings_suite left AppKit fixture preferences behind" >&2
  exit 1
fi
assert_fail forget-real-domain bash -c "source '$LIFECYCLE'; nmh_forget_settings_suite com.niko96.NikoMusicHub"
assert_contains "$TMP/forget-real-domain.err" "refusing to forget settings suite"

echo "== dev.sh control flow (lifecycle doubles; no GUI, no real settings) =="
# Exercise the real entrypoint against a stub library in a disposable repository and HOME.
DEV_REPO="$TMP/dev-repo"
DEV_HOME="$TMP/dev-home"
DEV_EVENTS="$TMP/dev-events"
DEV_BIN="$TMP/dev-bin"
mkdir -p "$DEV_REPO/script/lib" "$DEV_HOME" "$DEV_BIN"
cp "$ROOT/script/dev.sh" "$DEV_REPO/script/dev.sh"
cat >"$DEV_REPO/script/lib/app_lifecycle.sh" <<'SH'
NMH_APP_NAME=NikoMusicHub
NMH_CANONICAL_BUNDLE_ID="$NMH_DEV_TEST_BUNDLE_ID"
NMH_MARKETING_VERSION=1.0.0
NMH_BUILD_CONFIGURATION=debug
NMH_APP_BUNDLE="$ROOT_DIR/dist/NikoMusicHub.app"
NMH_APP_BINARY="$NMH_APP_BUNDLE/Contents/MacOS/NikoMusicHub"
event() { echo "$*" >>"$NMH_DEV_TEST_EVENTS"; }
nmh_stop_app() { if [[ -n "${NMH_ISOLATED_APP_BINARY:-}" ]]; then event stop-isolated; else event stop; fi; }
# A real, ad-hoc signed bundle, so the installer's absolute /usr/bin/codesign has something true to check.
nmh_build_bundle() {
  rm -rf "$NMH_APP_BUNDLE"
  mkdir -p "$NMH_APP_BUNDLE/Contents/MacOS" "$NMH_APP_BUNDLE/Contents/Resources"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleExecutable</key><string>NikoMusicHub</string><key>CFBundleIdentifier</key><string>%s</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>\n' \
    "$NMH_CANONICAL_BUNDLE_ID" >"$NMH_APP_BUNDLE/Contents/Info.plist"
  printf 'new' >"$NMH_APP_BUNDLE/Contents/Resources/marker"
  cp /usr/bin/true "$NMH_APP_BINARY"
  /usr/bin/codesign --force --sign - "$NMH_APP_BUNDLE" >/dev/null 2>&1
  # A file added after signing breaks the bundle's seal.
  [[ -z "${NMH_DEV_TEST_BREAK_SIGNATURE:-}" ]] || printf 'unsealed' >"$NMH_APP_BUNDLE/Contents/Resources/added"
  # An unreadable executable makes the real /usr/bin/shasum fail.
  [[ -z "${NMH_DEV_TEST_UNREADABLE_BINARY:-}" ]] || chmod 000 "$NMH_APP_BINARY"
  # dev.sh then hits an unbound variable on its own verification line, after its cleanup trap is set.
  [[ -z "${NMH_DEV_TEST_UNBOUND:-}" ]] || unset NMH_BUILD_CONFIGURATION
  event "build ${NMH_BUILD_ID:-}"
}
nmh_prepare_isolated_app() {
  [[ "$1" == NikoMusicHubDev.* ]]
  NMH_ISOLATED_APP_BUNDLE="$ROOT_DIR/dist/isolated-apps/copy/NikoMusicHub.app"
  NMH_ISOLATED_APP_BINARY="$NMH_ISOLATED_APP_BUNDLE/Contents/MacOS/NikoMusicHub"
  mkdir -p "$(dirname "$NMH_ISOLATED_APP_BINARY")"
  printf '#!/usr/bin/env bash\necho "launch suite=$NIKO_MUSIC_HUB_SETTINGS_SUITE" >>"$NMH_DEV_TEST_EVENTS"\n' >"$NMH_ISOLATED_APP_BINARY"
  chmod +x "$NMH_ISOLATED_APP_BINARY"
  event prepare
}
nmh_forget_settings_suite() { [[ "$1" == NikoMusicHubDev.* ]] && event forget; }
/usr/bin/open() { event "open $*"; }
# An install pins the build to this checkout's HEAD and to the real SHA-256 of the staged executable.
nmh_verify_app_bundle() {
  if [[ -n "${NMH_EXPECTED_BUILD_ID:-}" ]]; then
    local head digest
    head="$(git -C "$ROOT_DIR" rev-parse HEAD)"
    digest="$(/usr/bin/shasum -a 256 "$1/Contents/MacOS/NikoMusicHub")"
    [[ "$NMH_EXPECTED_BUILD_ID" == "1.0.0+${head:0:12}"* && "$NMH_EXPECTED_SOURCE_COMMIT" == "$head" &&
      "$NMH_SOURCE_COMMIT" == "$head" && "$NMH_EXPECTED_BINARY_SHA256" == "${digest%% *}" ]] || {
      echo "stub verifier: expected build '$NMH_EXPECTED_BUILD_ID' commit '$NMH_EXPECTED_SOURCE_COMMIT' sha '$NMH_EXPECTED_BINARY_SHA256'" >&2
      return 1
    }
  fi
  event "verify $(cat "$1/Contents/Resources/marker")"
  return "${NMH_DEV_TEST_VERIFY_STATUS:-0}"
}
nmh_stop_app_binary() {
  event stop-installed
  # A foreign bundle that appears at the destination during the build must still be refused.
  if [[ -n "${NMH_DEV_TEST_PLANT_FOREIGN:-}" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.example.Evil' "${1%/Contents/MacOS/*}/Contents/Info.plist"
  fi
}
SH
# PATH wrappers that lie: a codesign that accepts every bundle and a shasum that prints a wrong digest. The
# installer must use the absolute system tools, so neither may change an outcome below.
printf '#!/usr/bin/env bash\nexit 0\n' >"$DEV_BIN/codesign"
printf '#!/usr/bin/env bash\nprintf "%%064d  %%s\\n" 0 "${@: -1}"\n' >"$DEV_BIN/shasum"
chmod +x "$DEV_BIN/codesign" "$DEV_BIN/shasum"
git -C "$DEV_REPO" init -q
git -C "$DEV_REPO" config user.name "Release Test"
git -C "$DEV_REPO" config user.email "release-test@example.invalid"
git -C "$DEV_REPO" add script
git -C "$DEV_REPO" commit -qm fixture
dev_sh() {
  local name="$1" expect="$2"
  shift 2
  : >"$DEV_EVENTS"
  "assert_$expect" "$name" env -u NIKO_MUSIC_HUB_SETTINGS_SUITE HOME="$DEV_HOME" PATH="$DEV_BIN:$PATH" \
    NMH_DEV_TEST_EVENTS="$DEV_EVENTS" NMH_DEV_TEST_BUNDLE_ID="$EXPECTED_BUNDLE_ID" "$@"
}
dev_events() { sed -E 's/NikoMusicHubDev\.[0-9A-Fa-f-]+/NikoMusicHubDev.ID/; s/^build 1\.0\.0\+[0-9a-f]+$/build/' "$DEV_EVENTS"; }

# `run` defaults to the isolated copy with a fresh suite, and removes both when the app quits.
dev_sh dev-run-isolated pass bash "$DEV_REPO/script/dev.sh" run
[[ "$(dev_events)" == $'stop\nbuild \nprepare\nlaunch suite=NikoMusicHubDev.ID\nstop-isolated\nforget' ]] || {
  echo "dev.sh run must build, launch the isolated copy with its own suite, then stop it and forget the suite:" >&2
  cat "$DEV_EVENTS" >&2
  exit 1
}
[[ ! -e "$DEV_REPO/dist/isolated-apps/copy" ]] || { echo "dev.sh run must remove its isolated copy" >&2; exit 1; }
# Only `--real-defaults` opens the canonical bundle, and it launches no isolated copy.
dev_sh dev-run-real-defaults pass bash "$DEV_REPO/script/dev.sh" run --real-defaults
[[ "$(dev_events)" == $'stop\nbuild \nopen -n '*/dev-repo/dist/NikoMusicHub.app ]] || {
  echo "dev.sh run --real-defaults must open only the canonical bundle:" >&2
  cat "$DEV_EVENTS" >&2
  exit 1
}
# Invalid commands must not stop or rebuild an app.
dev_sh dev-run-invalid fail bash "$DEV_REPO/script/dev.sh" run --not-a-mode
[[ ! -s "$DEV_EVENTS" ]]
dev_sh dev-invalid fail bash "$DEV_REPO/script/dev.sh" not-a-command
[[ ! -s "$DEV_EVENTS" ]]

echo "== dev.sh install destination guard stays fail-closed =="
# Each refusal happens before the build.
dev_sh install-nonapp fail bash "$DEV_REPO/script/dev.sh" install --app-path "$TMP/not-an-app-dir"
assert_contains "$TMP/install-nonapp.err" "must be a .app bundle"
dev_sh install-relative-app fail bash "$DEV_REPO/script/dev.sh" install --app-path "relative/Name.app"
assert_contains "$TMP/install-relative-app.err" "must be absolute"
LINK_TARGET="$TMP/link-target"
mkdir -p "$LINK_TARGET"
ln -sfn "$LINK_TARGET" "$TMP/Link.app"
dev_sh install-symlink-dest fail bash "$DEV_REPO/script/dev.sh" install --app-path "$TMP/Link.app"
assert_contains "$TMP/install-symlink-dest.err" "must not be a symlink"
[[ -L "$TMP/Link.app" ]]
WRONG_BUNDLE_DIR="$TMP/Wrong.app"
mkdir -p "$WRONG_BUNDLE_DIR/Contents"
cat >"$WRONG_BUNDLE_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.example.Wrong</string>
</dict></plist>
PLIST
dev_sh install-wrong-bundle fail bash "$DEV_REPO/script/dev.sh" install --app-path "$WRONG_BUNDLE_DIR"
assert_contains "$TMP/install-wrong-bundle.err" "does not match canonical"
[[ ! -s "$DEV_EVENTS" ]] || { echo "a refused destination must stop the install before the build" >&2; cat "$DEV_EVENTS" >&2; exit 1; }
[[ -f "$WRONG_BUNDLE_DIR/Contents/Info.plist" ]]

echo "== dev.sh install verifies before it swaps and keeps the prior app on failure =="
INSTALL_DIR="$TMP/install-dest"
INSTALLED_APP="$INSTALL_DIR/NikoMusicHub.app"
reset_installed_app() {
  rm -rf "$INSTALL_DIR"
  mkdir -p "$INSTALLED_APP/Contents"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string></dict></plist>\n' \
    "$EXPECTED_BUNDLE_ID" >"$INSTALLED_APP/Contents/Info.plist"
  mkdir -p "$INSTALLED_APP/Contents/Resources"
  printf 'old' >"$INSTALLED_APP/Contents/Resources/marker"
}
installed_left_untouched() {
  [[ "$(cat "$INSTALLED_APP/Contents/Resources/marker")" == old ]] || { echo "$1 must leave the installed app as it was" >&2; exit 1; }
  [[ -z "$(find "$INSTALL_DIR" -maxdepth 1 -name '.nmh-install.*')" ]] || { echo "$1 must remove its staging folder" >&2; exit 1; }
}
reset_installed_app
dev_sh install-verify-fails fail env NMH_DEV_TEST_VERIFY_STATUS=1 bash "$DEV_REPO/script/dev.sh" install --app-path "$INSTALLED_APP"
installed_left_untouched "a failed verification"
[[ "$(dev_events)" == $'build\nverify new' ]] || { echo "a failed verification must stop the install before the installed app is touched:" >&2; cat "$DEV_EVENTS" >&2; exit 1; }
# A broken signature is refused although the codesign on PATH says yes.
reset_installed_app
dev_sh install-broken-signature fail env NMH_DEV_TEST_BREAK_SIGNATURE=1 bash "$DEV_REPO/script/dev.sh" install --app-path "$INSTALLED_APP"
installed_left_untouched "a broken signature"
[[ "$(dev_events)" == $'build\nverify new' ]] || { echo "a broken signature must stop the install before the installed app is touched:" >&2; cat "$DEV_EVENTS" >&2; exit 1; }
# A fatal shell error after staging fails the install: the cleanup trap must not turn it into exit 0.
reset_installed_app
dev_sh install-fatal-error fail env NMH_DEV_TEST_UNBOUND=1 bash "$DEV_REPO/script/dev.sh" install --app-path "$INSTALLED_APP"
installed_left_untouched "a fatal shell error"
# A hash that cannot be computed stops the install before anything is staged.
reset_installed_app
dev_sh install-hash-fails fail env NMH_DEV_TEST_UNREADABLE_BINARY=1 bash "$DEV_REPO/script/dev.sh" install --app-path "$INSTALLED_APP"
installed_left_untouched "a failed binary hash"
[[ "$(dev_events)" == build ]] || { echo "a failed binary hash must stop the install before staging and verification:" >&2; cat "$DEV_EVENTS" >&2; exit 1; }
reset_installed_app
dev_sh install-foreign-before-swap fail env NMH_DEV_TEST_PLANT_FOREIGN=1 bash "$DEV_REPO/script/dev.sh" install --app-path "$INSTALLED_APP"
assert_contains "$TMP/install-foreign-before-swap.err" "does not match canonical"
installed_left_untouched "a destination that turned foreign before the swap"
reset_installed_app
# A stale NMH_SOURCE_COMMIT or NMH_BUILD_ID in the environment is ignored: the stub verifier requires HEAD.
dev_sh install-replace pass env NMH_SOURCE_COMMIT=0000000000000000000000000000000000000000 NMH_BUILD_ID=1.0.0+stale \
  bash "$DEV_REPO/script/dev.sh" install --app-path "$INSTALLED_APP"
[[ "$(cat "$INSTALLED_APP/Contents/Resources/marker")" == new ]] || { echo "dev.sh install must swap the new app in" >&2; exit 1; }
[[ "$(dev_events)" == $'build\nverify new\nstop-installed' ]] || {
  echo "dev.sh install must build, verify the staged copy, then stop the installed app:" >&2
  cat "$DEV_EVENTS" >&2
  exit 1
}
[[ -z "$(find "$INSTALL_DIR" -maxdepth 1 -name '.nmh-install.*')" ]] || { echo "dev.sh install must remove the prior app's staging folder" >&2; exit 1; }
rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
dev_sh install-first pass bash "$DEV_REPO/script/dev.sh" install --app-path "$INSTALLED_APP"
[[ "$(cat "$INSTALLED_APP/Contents/Resources/marker")" == new ]] || { echo "dev.sh install must install into an empty destination" >&2; exit 1; }
# Two different dirty trees at one HEAD get two build IDs: the ID carries a fingerprint of the inputs' content.
dirty_build_id() {
  dev_sh "install-dirty-$1" pass bash "$DEV_REPO/script/dev.sh" install --app-path "$INSTALLED_APP"
  sed -n 's/^build //p' "$DEV_EVENTS"
}
mkdir -p "$DEV_REPO/Sources"
printf 'let a = 1\n' >"$DEV_REPO/Sources/a.swift"
DIRTY_ID_A="$(dirty_build_id a)"
printf 'let a = 2\n' >"$DEV_REPO/Sources/a.swift"
DIRTY_ID_B="$(dirty_build_id b)"
DEV_HEAD_SHORT="$(git -C "$DEV_REPO" rev-parse --short=12 HEAD)"
for dirty_id in "$DIRTY_ID_A" "$DIRTY_ID_B"; do
  [[ "$dirty_id" =~ ^1\.0\.0\+${DEV_HEAD_SHORT}\.dirty\.[0-9a-f]{16}$ ]] || { echo "a dirty build ID needs VERSION+HEAD.dirty.<fingerprint>: '$dirty_id'" >&2; exit 1; }
done
[[ "$DIRTY_ID_A" != "$DIRTY_ID_B" ]] || { echo "two different dirty trees at one HEAD share the build ID $DIRTY_ID_A" >&2; exit 1; }
rm -f "$DEV_REPO/Sources/a.swift"
# A relative verify-installed path names the app in the caller's folder, not in the repository.
VERIFY_CWD="$TMP/verify-cwd"
mkdir -p "$VERIFY_CWD"
/usr/bin/ditto "$DEV_REPO/dist/NikoMusicHub.app" "$VERIFY_CWD/Candidate.app"
(cd "$VERIFY_CWD" && dev_sh verify-relative pass bash "$DEV_REPO/script/dev.sh" verify-installed ./Candidate.app)
[[ "$(dev_events)" == "verify new" ]] || { echo "dev.sh verify-installed must check ./Candidate.app in the caller's folder:" >&2; cat "$DEV_EVENTS" "$TMP/verify-relative.err" >&2; exit 1; }
(cd "$VERIFY_CWD" && dev_sh verify-relative-missing fail bash "$DEV_REPO/script/dev.sh" verify-installed ./Missing.app)

echo "== the bundle verifier refuses an empty or malformed expected binary hash =="
for bad_hash in "" "not-a-sha256" "0123"; do
  assert_fail verify-bad-hash env NMH_EXPECTED_BINARY_SHA256="$bad_hash" \
    bash -c "source '$LIFECYCLE' --release-env; nmh_verify_app_bundle '$TMP/no-such.app'"
  assert_contains "$TMP/verify-bad-hash.err" "expected binary hash is not a SHA-256"
done

echo "== release notes are current-section only =="
NOTES="$TMP/release-notes.md"
NOTES_FN="$(awk '/^extract_release_notes\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$ROOT/script/release-all.sh")"
assert_pass release-notes bash -c "set -euo pipefail; source '$ROOT/script/lib/app_lifecycle.sh' --release-env; ROOT='$ROOT'; VERSION=\"\$(nmh_release_version)\"; $NOTES_FN; extract_release_notes '$NOTES'"

# Both markers are derived from CHANGELOG.md rather than hard-coded, so this
# keeps proving the boundary behavior after every version bump instead of
# pinning one release's wording and silently going stale at the next bump.
NOTES_VERSION="$(nmh_release_version)"
CURRENT_SECTION="$(awk -v version="$NOTES_VERSION" '
  $0 ~ "^## " version " - " { active = 1; next }
  active && /^## / { exit }
  active { print }
' "$ROOT/CHANGELOG.md")"
CURRENT_BULLET="$(printf '%s\n' "$CURRENT_SECTION" | grep -E '^- ' | head -n 1)"
# The last bullet in the file belongs to the oldest section, so it is the entry
# furthest from the current release that extraction must never reach.
OLDER_BULLET="$(grep -E '^- ' "$ROOT/CHANGELOG.md" | tail -n 1)"

if [[ -z "$CURRENT_BULLET" ]]; then
  echo "CHANGELOG.md has no bullet for $NOTES_VERSION; release-note extraction cannot be verified" >&2
  exit 1
fi
if [[ -z "$OLDER_BULLET" ]] || printf '%s\n' "$CURRENT_SECTION" | grep -Fq -- "$OLDER_BULLET"; then
  echo "CHANGELOG.md needs an older release section whose wording differs from $NOTES_VERSION" >&2
  exit 1
fi

# Present: the current section was extracted, and the notes are not empty.
assert_contains "$NOTES" "$CURRENT_BULLET"
# Absent: extraction stopped at the section boundary. An extractor that stripped
# headings but kept reading past them would still leak this older bullet.
assert_not_contains "$NOTES" "$OLDER_BULLET"
if grep -Eq '^## ' "$NOTES"; then
  echo "release notes unexpectedly contain a version heading" >&2
  exit 1
fi
if grep -Fq '# Changelog' "$NOTES"; then
  echo "release notes unexpectedly contain the whole changelog" >&2
  exit 1
fi

echo "== update feed binds the candidate bundle =="
assert_contains "$ROOT/script/validate-update-feed.py" "CFBundleShortVersionString"
assert_contains "$ROOT/script/validate-update-feed.py" "CFBundleVersion"
assert_contains "$ROOT/script/validate-update-feed.py" "exactly one arm64"
assert_contains "$ROOT/script/validate-update-feed.py" "exactly one full enclosure"
assert_contains "$ROOT/script/validate-update-feed.py" "deltaFrom"
assert_not_contains "$ROOT/script/validate-update-feed.py" 'if len(expected_architectures) == 1:'
assert_not_contains "$ROOT/script/validate-update-feed.py" "feed_signed={'yes' if match else 'no'}"
FEED_DIR="$TMP/feed"
FEED_GOOD="$TMP/feed-good"
FEED_VERSION="9.9.9"
FEED_BUILD="4242"
FEED_MIN_MACOS="14.2"
FEED_URL="https://example.invalid/NikoMusicHub-$FEED_VERSION.dmg"
/usr/bin/python3 - "$FEED_DIR" "$FEED_VERSION" "$FEED_BUILD" "$FEED_MIN_MACOS" "$FEED_URL" <<'PY'
import base64
import plistlib
import sys
import xml.etree.ElementTree as ElementTree
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519

feed_dir, version, build, minimum_macos, enclosure_url = sys.argv[1:6]
root = Path(feed_dir)
root.mkdir(parents=True, exist_ok=True)

private_key = ed25519.Ed25519PrivateKey.generate()
public_key = base64.b64encode(
    private_key.public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw
    )
).decode("ascii")

artifact = root / "update.bin"
artifact.write_bytes(b"feed-fixture-artifact-bytes")
signature = base64.b64encode(private_key.sign(artifact.read_bytes())).decode("ascii")

app = root / "Fixture.app"
(app / "Contents").mkdir(parents=True, exist_ok=True)
with (app / "Contents" / "Info.plist").open("wb") as handle:
    plistlib.dump(
        {
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "SUFeedURL": "https://example.invalid/appcast.xml",
            "SUPublicEDKey": public_key,
        },
        handle,
    )

ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ElementTree.register_namespace("sparkle", ns)
rss = ElementTree.Element("rss", {"version": "2.0"})
channel = ElementTree.SubElement(rss, "channel")
ElementTree.SubElement(channel, "title").text = "Fixture"
item = ElementTree.SubElement(channel, "item")
ElementTree.SubElement(item, "title").text = version
ElementTree.SubElement(item, "description").text = "Fixture notes."
ElementTree.SubElement(item, f"{{{ns}}}shortVersionString").text = version
ElementTree.SubElement(item, f"{{{ns}}}version").text = build
ElementTree.SubElement(item, f"{{{ns}}}minimumSystemVersion").text = minimum_macos
ElementTree.SubElement(item, f"{{{ns}}}hardwareRequirements").text = "arm64"
enclosure = ElementTree.SubElement(item, "enclosure")
enclosure.set("url", enclosure_url)
enclosure.set("length", str(len(artifact.read_bytes())))
enclosure.set(f"{{{ns}}}edSignature", signature)
ElementTree.ElementTree(rss).write(root / "appcast.xml", xml_declaration=True)
PY
rm -rf "$FEED_GOOD"
cp -r "$FEED_DIR" "$FEED_GOOD"
restore_feed() {
  rm -rf "$FEED_DIR"
  cp -r "$FEED_GOOD" "$FEED_DIR"
}
feed_args() {
  printf '%s\n' "$ROOT/script/validate-update-feed.py" \
    --appcast "$FEED_DIR/appcast.xml" \
    --artifact "$FEED_DIR/update.bin" \
    --app "$FEED_DIR/Fixture.app" \
    --version "$FEED_VERSION" \
    --build-number "$FEED_BUILD" \
    --minimum-macos "$FEED_MIN_MACOS" \
    --architectures "arm64" \
    --expected-enclosure-url "$FEED_URL"
}
assert_pass feed-valid /usr/bin/python3 $(feed_args)
/usr/bin/python3 - "$FEED_DIR/Fixture.app/Contents/Info.plist" <<'PY'
import plistlib
import sys
from pathlib import Path
path = Path(sys.argv[1])
with path.open("rb") as handle:
    info = plistlib.load(handle)
info["CFBundleVersion"] = "4241"
with path.open("wb") as handle:
    plistlib.dump(info, handle)
PY
assert_fail feed-stale-bundle-build /usr/bin/python3 $(feed_args)
assert_contains "$TMP/feed-stale-bundle-build.err" "CFBundleVersion"
restore_feed
/usr/bin/python3 - "$FEED_DIR/Fixture.app/Contents/Info.plist" <<'PY'
import plistlib
import sys
from pathlib import Path
path = Path(sys.argv[1])
with path.open("rb") as handle:
    info = plistlib.load(handle)
info["CFBundleShortVersionString"] = "9.9.8"
with path.open("wb") as handle:
    plistlib.dump(info, handle)
PY
assert_fail feed-bundle-short-mismatch /usr/bin/python3 $(feed_args)
assert_contains "$TMP/feed-bundle-short-mismatch.err" "CFBundleShortVersionString"
restore_feed
/usr/bin/python3 - "$FEED_DIR/appcast.xml" <<'PY'
import sys
import xml.etree.ElementTree as ElementTree
from pathlib import Path
path = Path(sys.argv[1])
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ElementTree.register_namespace("sparkle", ns)
tree = ElementTree.parse(path)
item = tree.getroot().find("./channel/item")
item.find(f"{{{ns}}}version").text = "4241"
tree.write(path, xml_declaration=True)
PY
assert_fail feed-stale-sparkle-version /usr/bin/python3 $(feed_args)
assert_contains "$TMP/feed-stale-sparkle-version.err" "sparkle:version"
restore_feed
assert_fail feed-zero-architectures /usr/bin/python3 "$ROOT/script/validate-update-feed.py" \
  --appcast "$FEED_DIR/appcast.xml" \
  --artifact "$FEED_DIR/update.bin" \
  --app "$FEED_DIR/Fixture.app" \
  --version "$FEED_VERSION" \
  --build-number "$FEED_BUILD" \
  --minimum-macos "$FEED_MIN_MACOS" \
  --architectures "" \
  --expected-enclosure-url "$FEED_URL"
assert_contains "$TMP/feed-zero-architectures.err" "exactly one arm64"
assert_fail feed-multiple-architectures /usr/bin/python3 "$ROOT/script/validate-update-feed.py" \
  --appcast "$FEED_DIR/appcast.xml" \
  --artifact "$FEED_DIR/update.bin" \
  --app "$FEED_DIR/Fixture.app" \
  --version "$FEED_VERSION" \
  --build-number "$FEED_BUILD" \
  --minimum-macos "$FEED_MIN_MACOS" \
  --architectures "arm64 x86_64" \
  --expected-enclosure-url "$FEED_URL"
assert_contains "$TMP/feed-multiple-architectures.err" "exactly one arm64"
/usr/bin/python3 - "$FEED_DIR/appcast.xml" <<'PY'
import sys
import xml.etree.ElementTree as ElementTree
from pathlib import Path
path = Path(sys.argv[1])
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ElementTree.register_namespace("sparkle", ns)
tree = ElementTree.parse(path)
item = tree.getroot().find("./channel/item")
item.find(f"{{{ns}}}hardwareRequirements").text = "x86_64"
tree.write(path, xml_declaration=True)
PY
assert_fail feed-wrong-hardware /usr/bin/python3 $(feed_args)
assert_contains "$TMP/feed-wrong-hardware.err" "hardwareRequirements"
restore_feed
/usr/bin/python3 - "$FEED_DIR/appcast.xml" <<'PY'
import copy
import sys
import xml.etree.ElementTree as ElementTree
from pathlib import Path
path = Path(sys.argv[1])
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ElementTree.register_namespace("sparkle", ns)
tree = ElementTree.parse(path)
item = tree.getroot().find("./channel/item")
item.append(copy.deepcopy(item.find("enclosure")))
tree.write(path, xml_declaration=True)
PY
assert_fail feed-extra-enclosure /usr/bin/python3 $(feed_args)
assert_contains "$TMP/feed-extra-enclosure.err" "exactly one full enclosure"
restore_feed
/usr/bin/python3 - "$FEED_DIR/appcast.xml" <<'PY'
import sys
import xml.etree.ElementTree as ElementTree
from pathlib import Path
path = Path(sys.argv[1])
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ElementTree.register_namespace("sparkle", ns)
tree = ElementTree.parse(path)
item = tree.getroot().find("./channel/item")
item.find("enclosure").set(f"{{{ns}}}deltaFrom", "4241")
tree.write(path, xml_declaration=True)
PY
assert_fail feed-delta-enclosure /usr/bin/python3 $(feed_args)
assert_contains "$TMP/feed-delta-enclosure.err" "deltaFrom"
restore_feed

echo "== public preflight proves its tools before lengthy gates =="
PREFLIGHT_TOOLS="$(grep -F 'for tool in git rg swift' <<<"$PREFLIGHT_FN")"
for tool in git rg swift xcrun codesign hdiutil plutil spctl ditto curl shasum lipo /usr/libexec/PlistBuddy /usr/bin/python3; do
  grep -Fqw -- "$tool" <<<"$PREFLIGHT_TOOLS" || { echo "release_preflight must require $tool" >&2; exit 1; }
done
grep -Fq 'for tool in notarytool stapler; do' <<<"$PREFLIGHT_FN" || { echo "release_preflight must find notarytool and stapler via xcrun" >&2; exit 1; }
grep -Fq 'xcrun --find "$tool"' <<<"$PREFLIGHT_FN" || { echo "release_preflight must find notarytool and stapler via xcrun" >&2; exit 1; }
assert_contains "$ROOT/script/release-all.sh" "swift --version"
assert_contains "$ROOT/script/release-all.sh" "Swift 6"
assert_contains "$ROOT/script/release-all.sh" 'if [[ -n "${DEVELOPER_DIR:-}" ]]'
assert_contains "$ROOT/script/release-all.sh" 'DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift --version'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" 'DEVELOPER_DIR="$DEVELOPER_DIR" swift "$@"'
assert_contains "$ROOT/script/lib/app_lifecycle.sh" 'DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift "$@"'
grep -Fq "cryptography" <<<"$PREFLIGHT_FN" || { echo "release_preflight must require the cryptography module" >&2; exit 1; }
for needle in "command -v gh" "generate_appcast" ".build/artifacts"; do
  if grep -Fq -- "$needle" <<<"$PREFLIGHT_FN"; then echo "release_preflight must not check '$needle'" >&2; exit 1; fi
done
SWIFT_STUB_BIN="$TMP/preflight-swift-bin"
SWIFT_STUB_RECORD="$TMP/preflight-swift-developer-dir"
mkdir -p "$SWIFT_STUB_BIN"
cat >"$SWIFT_STUB_BIN/swift" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${DEVELOPER_DIR:-}" >"$NMH_SWIFT_STUB_RECORD"
echo "Swift version 6.99.0"
STUB
chmod +x "$SWIFT_STUB_BIN/swift"
PATH="$SWIFT_STUB_BIN:$PATH" DEVELOPER_DIR="$TMP/SelectedDeveloper" NMH_SWIFT_STUB_RECORD="$SWIFT_STUB_RECORD" \
  bash -c "set -euo pipefail; $SWIFT_SELECT_FN; release_swift_version" >"$TMP/preflight-swift.out"
[[ "$(cat "$SWIFT_STUB_RECORD")" == "$TMP/SelectedDeveloper" ]] || {
  echo "release preflight did not propagate DEVELOPER_DIR to the selected Swift compiler" >&2
  exit 1
}
assert_contains "$TMP/preflight-swift.out" "Swift version 6.99.0"
NO_RG_BIN="$TMP/preflight-no-rg-bin"
mkdir -p "$NO_RG_BIN"
ln -sf "$(command -v git)" "$NO_RG_BIN/git"
ln -sf "$(command -v awk)" "$NO_RG_BIN/awk"
ln -sf "$(command -v bash)" "$NO_RG_BIN/bash"
assert_fail preflight-missing-rg env PATH="$NO_RG_BIN" bash -c "$SWIFT_SELECT_FN; $PREFLIGHT_FN; release_preflight '$PREFLIGHT_REPO'"
assert_contains "$TMP/preflight-missing-rg.err" "missing required tool 'rg'"

echo "== public release refuses test-feed key files =="
assert_contains "$ROOT/script/release-all.sh" "NMH_SPARKLE_PRIVATE_KEY_FILE"
assert_contains "$ROOT/script/release-all.sh" "test feeds only"
assert_contains "$ROOT/script/release-all.sh" '--ed-key-file "$NMH_SPARKLE_PRIVATE_KEY_FILE"'
assert_fail public-private-key-file env NMH_DEVELOPER_ID_APPLICATION=test NMH_NOTARY_PROFILE=test NMH_RELEASE_UAT_EVIDENCE=/dev/null NMH_SPARKLE_PRIVATE_KEY_FILE=/tmp/nmh-test-key-file "$ROOT/script/release-all.sh" --public --dry-run-publish
assert_contains "$TMP/public-private-key-file.err" "NMH_SPARKLE_PRIVATE_KEY_FILE"

echo "== local-only feeds never fall back to Keychain signing =="
assert_contains "$ROOT/script/release-all.sh" 'elif [[ "$MODE" == "local-only" && -z "${NMH_SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then'
assert_contains "$ROOT/script/release-all.sh" "update feed skipped; set NMH_SPARKLE_PRIVATE_KEY_FILE to a throwaway private key"
assert_contains "$ROOT/script/release-all.sh" 'key_options=(--account "${NMH_SPARKLE_KEY_ACCOUNT:-ed25519}")'
assert_order 'elif [[ "$MODE" == "local-only" && -z "${NMH_SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then' 'run update-feed generate_update_feed "$DMG" "$RELEASE_NOTES" "$APP"' "$ROOT/script/release-all.sh"
GENERATE_UPDATE_FEED_FN="$(awk '/^generate_update_feed\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$ROOT/script/release-all.sh")"
KEYCHAIN_PROBE="$TMP/local-feed-keychain-probe"
assert_fail local-feed-missing-test-key bash -c "set -euo pipefail
$GENERATE_UPDATE_FEED_FN
find_generate_appcast() { touch '$KEYCHAIN_PROBE'; return 1; }
MODE=local-only
RELEASE_DIR='$TMP'
unset NMH_SPARKLE_PRIVATE_KEY_FILE
generate_update_feed /dev/null /dev/null /dev/null"
assert_contains "$TMP/local-feed-missing-test-key.err" "local-only update feed generation requires NMH_SPARKLE_PRIVATE_KEY_FILE"
[[ ! -e "$KEYCHAIN_PROBE" ]] || {
  echo "local-only feed attempted to resolve the signing tool without an explicit test key" >&2
  exit 1
}

echo "release script regression tests passed."
