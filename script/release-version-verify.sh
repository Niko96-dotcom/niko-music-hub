#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/app_lifecycle.sh
source "$ROOT/script/lib/app_lifecycle.sh" --release-env

BUNDLE_PATH=""
PREVIOUS_VERSION="${NMH_PREVIOUS_VERSION:-}"

usage() {
  cat >&2 <<'USAGE'
usage: script/release-version-verify.sh [--bundle path] [--previous-version x.y.z]

Verifies VERSION is the canonical app release version and optionally blocks stale
previous-version literals outside the historical paths excluded below.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle)
      BUNDLE_PATH="${2:-}"
      [[ -n "$BUNDLE_PATH" ]] || { usage; exit 2; }
      shift 2
      ;;
    --previous-version)
      PREVIOUS_VERSION="${2:-}"
      [[ -n "$PREVIOUS_VERSION" ]] || { usage; exit 2; }
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

VERSION="$(nmh_release_version)"
BUNDLE_ID="$(nmh_bundle_id)"
MIN_MACOS_VERSION="$(nmh_release_min_macos_version)"
RELEASE_ARCHITECTURES="$(nmh_release_architectures)"

for commercial_file in LICENSE THIRD_PARTY_NOTICES.md; do
  if [[ ! -f "$ROOT/$commercial_file" ]]; then
    echo "release commercial record missing: $commercial_file" >&2
    exit 1
  fi
done
# The shipped Sparkle notice names the exact pinned and resolved version.
SPARKLE_RESOLVED="$(/usr/bin/python3 -I -c 'import json,sys; print(next(p["state"]["version"] for p in json.load(open(sys.argv[1]))["pins"] if p["identity"] == "sparkle"))' "$ROOT/Package.resolved")"
SPARKLE_PINNED="$(sed -nE 's#.*sparkle-project/Sparkle", exact: "([^"]+)".*#\1#p' "$ROOT/Package.swift")"
if [[ -z "$SPARKLE_RESOLVED" || "$SPARKLE_PINNED" != "$SPARKLE_RESOLVED" ]] \
    || ! grep -Fq "bundles [Sparkle](https://github.com/sparkle-project/Sparkle) for signed in-app updates. \`Package.swift\` pins version $SPARKLE_RESOLVED," "$ROOT/THIRD_PARTY_NOTICES.md" \
    || ! grep -Fq "Sparkle/blob/$SPARKLE_RESOLVED/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md"; then
  echo "release notice violation: THIRD_PARTY_NOTICES.md must name Sparkle $SPARKLE_RESOLVED (Package.resolved; Package.swift exact: ${SPARKLE_PINNED:-none})" >&2
  exit 1
fi
# Escape ERE metacharacters so the dots in x.y.z match only literal dots.
VERSION_ERE="$(printf '%s' "$VERSION" | sed 's/[][\.*^$+?(){}|/]/\\&/g')"
CHANGELOG_HEADING="$(grep -E "^## ${VERSION_ERE} - [0-9]{4}-[0-9]{2}-[0-9]{2}$" "$ROOT/CHANGELOG.md" || true)"
if [[ -z "$CHANGELOG_HEADING" ]]; then
  echo "release version violation: CHANGELOG.md needs a dated '## $VERSION - YYYY-MM-DD' heading" >&2
  exit 1
fi
if grep -Eq "^## ${VERSION_ERE} - Unreleased$" "$ROOT/CHANGELOG.md"; then
  echo "release version violation: CHANGELOG.md still marks $VERSION as Unreleased" >&2
  exit 1
fi

if rg -n 'NMH_MARKETING_VERSION="\$\{NMH_MARKETING_VERSION:-[0-9]' "$ROOT/script" >/dev/null; then
  echo "release version violation: app lifecycle scripts must not hard-code marketing version defaults" >&2
  exit 1
fi

if [[ -n "$BUNDLE_PATH" ]]; then
  INFO_PLIST="$BUNDLE_PATH/Contents/Info.plist"
  if [[ ! -f "$INFO_PLIST" ]]; then
    echo "release version violation: bundle Info.plist missing at $INFO_PLIST" >&2
    exit 1
  fi
  BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")"
  if [[ "$BUNDLE_VERSION" != "$VERSION" ]]; then
    echo "release version violation: bundle has CFBundleShortVersionString=$BUNDLE_VERSION but VERSION=$VERSION" >&2
    exit 1
  fi
  ACTUAL_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO_PLIST")"
  if [[ "$ACTUAL_BUNDLE_ID" != "$BUNDLE_ID" ]]; then
    echo "release identity violation: bundle has CFBundleIdentifier=$ACTUAL_BUNDLE_ID but BUNDLE_ID=$BUNDLE_ID" >&2
    exit 1
  fi
  BUILD_ID="$(/usr/libexec/PlistBuddy -c 'Print :NMHBuildID' "$INFO_PLIST" 2>/dev/null || true)"
  if [[ -z "$BUILD_ID" || "$BUILD_ID" != "$VERSION"+* ]]; then
    echo "release version violation: bundle NMHBuildID '$BUILD_ID' does not start with $VERSION+" >&2
    exit 1
  fi
  BUNDLE_MIN_MACOS_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$INFO_PLIST" 2>/dev/null || true)"
  if [[ "$BUNDLE_MIN_MACOS_VERSION" != "$MIN_MACOS_VERSION" ]]; then
    echo "release platform violation: bundle has LSMinimumSystemVersion=$BUNDLE_MIN_MACOS_VERSION but Package.swift requires $MIN_MACOS_VERSION" >&2
    exit 1
  fi
fi

if [[ -n "$PREVIOUS_VERSION" ]]; then
  # git grep exits 1 for "no match"; anything above 1 is a real error and
  # must not be read as zero violations.
  GREP_STATUS=0
  # Excluded: historical changelog, test and fixture strings, the settings upgrade-path note,
  # and the accepted chrome decision record.
  STALE_HITS="$(git -C "$ROOT" grep -n -F "$PREVIOUS_VERSION" -- . ':!CHANGELOG.md' ':!Tests' ':!Fixtures' ':!Sources/NikoMusicHubKit/AppCore/Settings/AppSettings.swift' ':!docs/decisions/018-codex-chrome-material.md')" || GREP_STATUS=$?
  if [[ "$GREP_STATUS" -gt 1 ]]; then
    echo "release version violation: git grep for previous version $PREVIOUS_VERSION failed (exit $GREP_STATUS)" >&2
    exit 1
  fi
  VIOLATIONS=()
  while IFS= read -r hit; do
    [[ -z "$hit" ]] || VIOLATIONS+=("$hit")
  done <<<"$STALE_HITS"

  if [[ ${#VIOLATIONS[@]} -gt 0 ]]; then
    echo "release version violation: previous version $PREVIOUS_VERSION appears outside allowlist:" >&2
    printf '  %s\n' "${VIOLATIONS[@]}" >&2
    exit 1
  fi
fi

echo "release identity ok: VERSION=$VERSION BUNDLE_ID=$BUNDLE_ID architectures=$RELEASE_ARCHITECTURES minimum_macos=$MIN_MACOS_VERSION"
