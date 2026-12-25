#!/usr/bin/python3
"""Release tooling tests: release-all.sh, the update-feed validator, dev.sh, app_lifecycle.sh, the hygiene and
version checks.

Black-box and hermetic. Every test runs in its own temp sandbox with its own HOME, TMPDIR and PATH. PATH holds
stubs for every outside effect (gh, curl, codesign, xcrun with notarytool and stapler, hdiutil, spctl, lipo,
swift, defaults) and a git wrapper that refuses any fetch, push, clone or ls-remote to a remote outside the
sandbox; GIT_ALLOW_PROTOCOL=file also stops git itself before it connects anywhere. Each test fails if any call
tried to leave the sandbox. release-all.sh runs from a disposable fixture repository with byte copies of the real
release scripts and a bare origin inside the sandbox; only the Swift build, the gates and the feed tools are
fixture stubs. No network, no Keychain, no real signing: only ad-hoc codesign of fixture bundles.

Run: /usr/bin/python3 Tests/test_release_tooling.py
Every test has its own sandbox, so this runs them side by side. With any argument (-v, a test name) plain unittest
runs them one after another.
(Not -I: /usr/bin/python3 finds the `cryptography` module of the feed validator in the user site-packages.)
"""

from __future__ import annotations

import base64
import concurrent.futures
import copy
import hashlib
import json
import os
import plistlib
import re
import shlex
import shutil
import site
import subprocess
import sys
import tempfile
import time
import types
import unittest
import urllib.parse
import xml.etree.ElementTree as ElementTree
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519

ROOT = Path(__file__).resolve().parents[1]
RELEASE_ALL = ROOT / "script/release-all.sh"
LIB = ROOT / "script/lib/app_lifecycle.sh"
VERSION = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
BUNDLE_ID = (ROOT / "BUNDLE_ID").read_text(encoding="utf-8").strip()
SNAPSHOT_KEY = "".join((ROOT / "SPARKLE_PUBLIC_ED_KEY").read_text(encoding="utf-8").split())
MIN_MACOS = re.search(r'\.macOS\("([0-9.]+)"\)', (ROOT / "Package.swift").read_text(encoding="utf-8")).group(1)
ALT_KEY = base64.b64encode(bytes(32)).decode("ascii")
IDENTITY = "Developer ID Application: Release Test (TEAM)"
REPOSITORY = "https://github.com/Niko96-dotcom/niko-music-hub"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"
REAL_GIT = shutil.which("git") or "/usr/bin/git"
REAL_RG = shutil.which("rg")
USER_BASE = site.getuserbase()
# Everything that would change a public build's identity, inputs, key, feed, signing or output.
PUBLIC_REFUSED_OVERRIDES = (
    "NMH_VERSION_FILE", "NMH_BUNDLE_ID_FILE", "NMH_PACKAGE_FILE", "NMH_RELEASE_ARCHITECTURES_FILE",
    "NMH_SPARKLE_PUBLIC_ED_KEY", "NMH_SPARKLE_PUBLIC_ED_KEY_FILE", "NMH_SPARKLE_PRIVATE_KEY_FILE",
    "NMH_UPDATE_FEED_URL", "NMH_BUNDLE_ID", "NMH_APP_NAME", "NMH_MARKETING_VERSION", "NMH_BUILD_VERSION",
    "NMH_SOURCE_COMMIT", "NMH_BUILD_ID", "NMH_BUILD_CONFIGURATION", "NMH_MIN_SYSTEM_VERSION", "NMH_DIST_DIR",
    "NMH_SIGNING_IDENTITY", "NMH_RELEASE_TEST_MODE",
)
ElementTree.register_namespace("sparkle", SPARKLE_NS)

# MARK: PATH stubs

# Replaces a DMG and writes a matching checksum file, so only a carried digest can tell.
SWAP_DMG_SH = r'''swap_dmg() {
  printf 'replaced-after-verification' >"$1"
  (cd "$(dirname "$1")" && /usr/bin/shasum -a 256 "$(basename "$1")" >"$(basename "$1").sha256")
  echo "dmg-swapped $1" >>"$NMHT_CALLS"
}
'''

GIT_WRAPPER = r'''#!/bin/bash
# Test git: logs the remote of every network subcommand and refuses each remote outside the sandbox.
args=("$@") dir=. i=0
while (( i < ${#args[@]} )); do
  case "${args[i]}" in
    -C) dir="${args[i+1]}"; i=$((i + 2)) ;;
    -c) i=$((i + 2)) ;;
    -*) i=$((i + 1)) ;;
    *) break ;;
  esac
done
sub="${args[i]:-}"
case "$sub" in
  ls-remote|fetch|pull|push|clone)
    remote="" j=$((i + 1))
    while (( j < ${#args[@]} )); do
      case "${args[j]}" in -*) ;; *) remote="${args[j]}"; break ;; esac
      j=$((j + 1))
    done
    if ! url="$(@REAL_GIT@ -C "$dir" config --get "remote.${remote:-origin}.url" 2>/dev/null)"; then
      url="$remote"
      # A remote name without a URL makes git fail locally; it cannot reach anything.
      [[ "$url" == */* || "$url" == *:* ]] || url="unconfigured:${remote:-origin}"
    fi
    echo "git-remote $sub $url :: $*" >>"$NMHT_CALLS"
    case "$url" in
      "$NMHT_SANDBOX"/*|"file://$NMHT_SANDBOX"/*|unconfigured:*) ;;
      *)
        echo "git-refused $sub $url :: $*" >>"$NMHT_CALLS"
        echo "test git: refusing $sub to '$url' outside the sandbox" >&2
        exit 97
        ;;
    esac
    # Replaces the validated DMG during the remote tag check that runs right before the upload.
    if [[ "$*" == "ls-remote --tags origin refs/tags/"*"^{}" && -n "${NMHT_SWAP_DMG:-}" && -f "$NMHT_SWAP_DMG" ]]; then
      printf 'replaced-after-validation' >"$NMHT_SWAP_DMG"
      echo "dmg-swapped" >>"$NMHT_CALLS"
    fi
    ;;
esac
exec @REAL_GIT@ "$@"
'''

GH_STUB = r'''#!/bin/bash
echo "gh $*" >>"$NMHT_CALLS"
case "${1:-} ${2:-}" in
  "release create")
    [[ -n "${NMHT_HOSTED:-}" ]] || { echo "test gh: no hosted release configured" >&2; exit 1; }
    mkdir -p "$NMHT_HOSTED"
    shift 3
    for asset in "$@"; do [[ "$asset" != --* ]] || break; cp "$asset" "$NMHT_HOSTED/"; done
    ;;
  "release view")
    exec /usr/bin/python3 -I - "$NMHT_HOSTED" "$3" "${NMHT_GH_VIEW:-exact}" <<'PY'
import json, os, sys
hosted, tag, mode = sys.argv[1:4]
assets = [{"name": n, "state": "uploaded", "size": os.path.getsize(os.path.join(hosted, n))} for n in sorted(os.listdir(hosted))]
if mode == "extra-asset":
    assets.append({"name": "stray.txt", "state": "uploaded", "size": 1})
if mode == "not-uploaded":
    assets[0]["state"] = "starter"
print(json.dumps({"tagName": tag, "isDraft": False, "isPrerelease": False, "assets": assets}))
PY
    ;;
  "release download")
    shift 3
    dir=""
    while (( $# )); do
      case "$1" in --dir) dir="$2"; shift 2 ;; --pattern) cp "$NMHT_HOSTED/$2" "$dir/"; shift 2 ;; *) shift ;; esac
    done
    [[ -z "${NMHT_GH_TAMPER:-}" ]] || printf 'tampered' >>"$dir/$NMHT_GH_TAMPER"
    ;;
esac
exit 0
'''

CURL_STUB = r'''#!/bin/bash
echo "curl $*" >>"$NMHT_CALLS"
if [[ "$*" == *--write-out* ]]; then printf '%s' "${NMHT_NOTARY_HTTP:-403}"; exit 0; fi
[[ -z "${NMHT_CURL_FAIL:-}" ]] || exit 22
# The live-feed request runs in the pinned checkout: change one of its files meanwhile.
if [[ -n "${NMHT_MUTATE_PINNED_ON_FEED:-}" ]]; then
  mkdir -p "$(dirname "$PWD/$NMHT_MUTATE_PINNED_ON_FEED")"
  printf '# changed during the live-feed request\n' >>"$PWD/$NMHT_MUTATE_PINNED_ON_FEED"
  echo "pinned-mutated $PWD/$NMHT_MUTATE_PINNED_ON_FEED" >>"$NMHT_CALLS"
fi
printf '<?xml version="1.0" standalone="yes"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel><title>NikoMusicHub</title>\n'
for build in ${NMHT_LIVE_BUILDS:-1}; do printf '<item><sparkle:version>%s</sparkle:version></item>\n' "$build"; done
printf '</channel></rss>\n'
'''

PIPELINE_TOOLS = {
    "hdiutil": r'''#!/bin/bash
echo "hdiutil $*" >>"$NMHT_CALLS"
case "${1:-}" in
  create) printf 'fixture-dmg-bytes' >"${@: -1}" ;;
  attach)
    [[ -z "${NMHT_ATTACH_FAIL:-}" ]] || { echo "test hdiutil: attach failing on request" >&2; exit 1; }
    mount="" prev=""
    for arg in "$@"; do [[ "$prev" != -mountpoint ]] || mount="$arg"; prev="$arg"; done
    cp -R "$NMHT_RELEASE_DIR/build/NikoMusicHub.app" "$mount/NikoMusicHub.app"
    ;;
  detach) ;;
  *) echo "test hdiutil: unhandled $*" >&2; exit 1 ;;
esac
''',
    "codesign": r'''#!/bin/bash
echo "codesign $*" >>"$NMHT_CALLS"
target="${@: -1}"
if [[ "$*" == *--entitlements* ]]; then
  [[ "$target" == */NikoMusicHub.app ]] || exit 0
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/>%s</dict></plist>\n' "${NMHT_EXTRA_ENTITLEMENT:-}"
  exit 0
fi
if [[ "$*" == *-dv* ]]; then
  printf 'CodeDirectory v=20400 size=1 flags=0x10000(runtime) hashes=1\nAuthority=%s\n' "${NMHT_AUTHORITY:-Developer ID Application: Release Test (TEAM)}"
  [[ -n "${NMHT_NO_TIMESTAMP:-}" ]] || echo "Timestamp=2026-07-13T12:00:00Z"
  printf 'TeamIdentifier=TEAM\nRuntime Version=14.2.0\n'
fi
exit 0
''',
    "xcrun": r'''#!/bin/bash
echo "xcrun $*" >>"$NMHT_CALLS"
case "$*" in
  --find*) [[ -z "${NMHT_XCRUN_FIND_FAIL:-}" ]] || exit 1; echo "/fixture/$2" ;;
  "notarytool history"*) [[ -z "${NMHT_NOTARY_HISTORY_FAIL:-}" ]] || exit 1 ;;
  "notarytool submit"*)
    for i in $(seq 1 400); do echo "  progress line $i"; done
    printf '  id: 11111111-1111-1111-1111-111111111111\n  status: %s\n' "${NMHT_NOTARY_VERDICT:-Accepted}"
    ;;
  "notarytool log"*) printf '{"status":"%s"}\n' "${NMHT_NOTARY_VERDICT:-Accepted}" ;;
esac
exit 0
''',
    # The DMG's Gatekeeper check is the last step of its verification.
    "spctl": '#!/bin/bash\necho "spctl $*" >>"$NMHT_CALLS"\n' + SWAP_DMG_SH +
             '[[ -z "${NMHT_SWAP_AT_SPCTL:-}" || "${@: -1}" != "$NMHT_SWAP_AT_SPCTL" ]] || swap_dmg "$NMHT_SWAP_AT_SPCTL"\n',
    "lipo": '#!/bin/bash\necho "lipo $*" >>"$NMHT_CALLS"\n[[ "${1:-}" != -archs ]] || echo arm64\n',
    "swift": '#!/bin/bash\necho "swift $* DEVELOPER_DIR=${DEVELOPER_DIR:-}" >>"$NMHT_CALLS"\n'
             '[[ "$*" != *--version* ]] || echo "Swift version ${NMHT_SWIFT_VERSION:-6.99.0}"\n',
}
UNAME_X86 = '#!/bin/bash\n[[ "${1:-}" != -m ]] || { echo x86_64; exit 0; }\nexec /usr/bin/uname "$@"\n'

# MARK: release-all.sh fixture

RELEASE_FILES = (
    ".gitignore", "VERSION", "BUNDLE_ID", "RELEASE_ARCHITECTURES", "Package.swift", "Package.resolved",
    "SPARKLE_PUBLIC_ED_KEY", "CHANGELOG.md", "THIRD_PARTY_NOTICES.md", "LICENSE", "script/release-all.sh",
    "script/release-version-verify.sh", "script/public-tree-hygiene.sh", "script/lib/app_lifecycle.sh",
)
FIXTURE_FILES = {
    "script/ci.sh": r'''#!/usr/bin/env bash
# FIXTURE-ONLY gate: records where it ran and leaves the pinned generate_appcast in the untracked .build.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tool="$root/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
mkdir -p "$(dirname "$tool")"
cp "$root/script/fixture-generate-appcast.sh" "$tool"
chmod +x "$tool"
echo "gate-ci args=$* root=$root head=$(git -C "$root" rev-parse HEAD) version=$(cat "$root/VERSION")" >>"$NMHT_CALLS"
[[ -z "${NMHT_FAIL_GATE:-}" ]] || { echo "gate-ci failing on request" >&2; exit 1; }
if [[ $# -eq 0 && -n "${NMHT_MUTATE_LIVE:-}" ]]; then
  printf '0.0.0-evil\n' >"$NMHT_MUTATE_LIVE/VERSION"
  printf 'evil\n' >"$NMHT_MUTATE_LIVE/untracked-evil.txt"
  git -C "$NMHT_MUTATE_LIVE" commit --allow-empty -qm "evil head move"
  printf '# evil concurrent orchestrator mutation\n' >>"$NMHT_MUTATE_LIVE/script/release-all.sh"
  printf '# evil concurrent lifecycle mutation\n' >>"$NMHT_MUTATE_LIVE/script/lib/app_lifecycle.sh"
fi
''',
    "script/e2e_user_smoke.sh": '#!/usr/bin/env bash\n# FIXTURE-ONLY gate.\n'
                                'root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"\n'
                                'echo "gate-e2e strict=${NMH_STRICT_UI_E2E:-} root=$root" >>"$NMHT_CALLS"\n'
                                '[[ -z "${NMHT_MUTATE_PINNED_IN_GATE:-}" ]] || '
                                'printf "# changed by a gate\\n" >>"$root/$NMHT_MUTATE_PINNED_IN_GATE"\n',
    "script/validate-update-feed.py": '#!/usr/bin/env python3\n'
                                      '# FIXTURE-ONLY: the fixture app carries the real public key, whose private half is not here.\n'
                                      'import os, sys\n'
                                      'with open(os.environ["NMHT_CALLS"], "a", encoding="utf-8") as log:\n'
                                      '    log.write("validate-update-feed " + " ".join(sys.argv[1:]) + "\\n")\n'
                                      'swap = os.environ.get("NMHT_SWAP_AT_VALIDATE")\n'
                                      'if swap and os.path.isfile(swap):\n'
                                      '    import subprocess\n'
                                      '    subprocess.run(["/bin/bash", "-c", os.environ["NMHT_SWAP_DMG_SH"] + \'swap_dmg "$1"\', "bash", swap], check=True)\n'
                                      'print("update feed validated (fixture stub)")\n',
    "script/fixture-generate-appcast.sh": r'''#!/usr/bin/env bash
# FIXTURE-ONLY generate_appcast: records its arguments and writes an empty feed to -o.
set -euo pipefail
echo "generate_appcast $*" >>"$NMHT_CALLS"
out="" prev=""
for arg in "$@"; do [[ "$prev" != -o ]] || out="$arg"; prev="$arg"; done
# Replace a DMG while the feed is being signed: the release output's, or the copy being signed ("workspace").
if [[ -n "${NMHT_SWAP_AT_FEED:-}" ]]; then
  eval "$NMHT_SWAP_DMG_SH"
  target="$NMHT_SWAP_AT_FEED"
  [[ "$target" != workspace ]] || target="$(ls "${@: -1}"/*.dmg)"
  swap_dmg "$target"
fi
printf '<rss version="2.0"><channel><title>Fixture</title></channel></rss>\n' >"$out"
''',
}
FIXTURE_BUILD_STUB = r'''
# FIXTURE-ONLY BUILD STUB (never in production): the real checks above already ran; only the Swift build and
# its signing are faked. It records where it ran and with which inputs.
if [[ -n "${NMHT_RESOLVED_KEY:-}" ]]; then nmh_sparkle_public_ed_key() { printf '%s\n' "$NMHT_RESOLVED_KEY"; }; fi
nmh_build_bundle() {
  echo "fixture-build root=$NMH_ROOT_DIR dist=$NMH_DIST_DIR config=$NMH_BUILD_CONFIGURATION commit=$NMH_SOURCE_COMMIT lifecycle_sha=$(/usr/bin/shasum -a 256 "${BASH_SOURCE[0]}" | cut -d' ' -f1) signing=$NMH_SIGNING_IDENTITY" >>"$NMHT_CALLS"
  nmh_resolve_update_configuration || return 1
  local app="$NMH_DIST_DIR/$NMH_APP_NAME.app"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS"
  printf '#!/bin/sh\necho %s\n' "$NMH_BUILD_ID" >"$app/Contents/MacOS/$NMH_APP_NAME"
  chmod +x "$app/Contents/MacOS/$NMH_APP_NAME"
  cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>NikoMusicHub</string>
  <key>CFBundleIdentifier</key><string>$NMH_BUNDLE_ID</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$NMH_MARKETING_VERSION</string>
  <key>CFBundleVersion</key><string>$NMH_BUILD_VERSION</string>
  <key>NMHBuildID</key><string>$NMH_BUILD_ID</string>
  <key>NMHBuildConfiguration</key><string>$NMH_BUILD_CONFIGURATION</string>
  <key>NMHSourceCommit</key><string>$NMH_SOURCE_COMMIT</string>
  <key>LSMinimumSystemVersion</key><string>$NMH_MIN_SYSTEM_VERSION</string>
$NMH_SPARKLE_PLIST_FRAGMENT
</dict></plist>
PLIST
}
'''
BUILD_LINE = re.compile(r"fixture-build root=(\S+) dist=(\S+) config=(\S+) commit=(\S+) lifecycle_sha=(\S+) signing=(.*)$")


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def tail(result) -> str:
    return f"exit {result.returncode}\n--- stdout\n{result.stdout[-4000:]}\n--- stderr\n{result.stderr[-4000:]}"


def shell_function(path: Path, name: str) -> str:
    """The text of one top-level shell function, from `name() {` to its closing `}`."""
    match = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", path.read_text(encoding="utf-8"), re.S | re.M)
    assert match, f"{name} not found in {path}"
    return match.group(0)


class SandboxTestCase(unittest.TestCase):
    """A temp HOME, TMPDIR and PATH per test; every git, gh and curl call goes through a logging stub."""

    TOOLS: dict = {}

    def setUp(self) -> None:
        self.base = Path(tempfile.mkdtemp(prefix="nmh-release-tooling.")).resolve()
        self.addCleanup(shutil.rmtree, self.base, ignore_errors=True)
        self.bin, self.home, self.tmp = (self.base / name for name in ("bin", "home", "tmp"))
        for folder in (self.bin, self.home, self.tmp):
            folder.mkdir()
        self.calls = self.base / "calls.log"
        self.calls.write_text("", encoding="utf-8")
        self.assertIsNotNone(REAL_RG, "the release scripts need ripgrep (rg) on PATH")
        self.tool("git", GIT_WRAPPER.replace("@REAL_GIT@", shlex.quote(REAL_GIT)))
        self.tool("gh", GH_STUB)
        self.tool("curl", CURL_STUB)
        (self.bin / "rg").symlink_to(REAL_RG)
        for name, body in self.TOOLS.items():
            self.tool(name, body)
        self.addCleanup(self.assert_stayed_in_sandbox)

    def tool(self, name: str, body: str | None) -> None:
        path = self.bin / name
        if path.is_symlink() or path.exists():
            path.unlink()
        if body is not None:
            path.write_text(body, encoding="utf-8")
            path.chmod(0o755)

    def env(self, extra: dict) -> dict:
        env = {
            "PATH": f"{self.bin}:{SYSTEM_PATH}", "HOME": str(self.home), "TMPDIR": str(self.tmp),
            "PYTHONUSERBASE": USER_BASE, "PYTHONDONTWRITEBYTECODE": "1", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
            "NMHT_CALLS": str(self.calls), "NMHT_SANDBOX": str(self.base), "NMHT_SWAP_DMG_SH": SWAP_DMG_SH,
            "GIT_ALLOW_PROTOCOL": "file", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "Release Test", "GIT_AUTHOR_EMAIL": "release-test@example.invalid",
            "GIT_COMMITTER_NAME": "Release Test", "GIT_COMMITTER_EMAIL": "release-test@example.invalid",
        }
        env.update({key: str(value) for key, value in extra.items()})
        return env

    def run_cmd(self, args, cwd=None, timeout=240, **extra):
        return subprocess.run([str(arg) for arg in args], cwd=cwd, env=self.env(extra), capture_output=True,
                              text=True, timeout=timeout)

    def bash(self, script: str, *args, **extra):
        return self.run_cmd(["/bin/bash", "-c", script, "bash", *args], **extra)

    def git(self, repo, *args) -> str:
        result = self.run_cmd(["git", "-C", repo, *args])
        self.assertEqual(result.returncode, 0, f"git {args}: {result.stderr}")
        return result.stdout.strip()

    def log(self) -> str:
        return self.calls.read_text(encoding="utf-8")

    def call_lines(self, prefix: str) -> list:
        return [line for line in self.log().splitlines() if line.startswith(prefix)]

    def assert_stayed_in_sandbox(self) -> None:
        for line in self.log().splitlines():
            self.assertFalse(line.startswith("git-refused "), f"a git call tried to leave the sandbox: {line}")
            if line.startswith("git-remote "):
                url = line.split(" ")[2]
                self.assertTrue(url.startswith((str(self.base), f"file://{self.base}", "unconfigured:")), line)

    def reset_calls(self) -> None:
        self.assert_stayed_in_sandbox()
        self.calls.write_text("", encoding="utf-8")

    def assert_ok(self, result) -> None:
        self.assertEqual(result.returncode, 0, tail(result))

    def assert_fails(self, result, *needles: str) -> None:
        self.assertNotEqual(result.returncode, 0, tail(result))
        for needle in needles:
            self.assertIn(needle, result.stdout + result.stderr, tail(result))

    def assert_in_order(self, text: str, needles) -> None:
        position = -1
        for needle in needles:
            found = text.find(needle, position + 1)
            self.assertGreater(found, position, f"expected {needle!r} after position {position} in:\n{text[-6000:]}")
            position = found


# MARK: release-all.sh


class ReleaseAllTests(SandboxTestCase):
    TOOLS = PIPELINE_TOOLS

    def release_fixture(self, name: str = "repo") -> Path:
        repo = self.base / name
        for rel in RELEASE_FILES:
            (repo / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / rel, repo / rel)
        for rel, body in FIXTURE_FILES.items():
            (repo / rel).write_text(body, encoding="utf-8")
            (repo / rel).chmod(0o755)
        with (repo / "script/lib/app_lifecycle.sh").open("a", encoding="utf-8") as handle:
            handle.write(FIXTURE_BUILD_STUB)
        self.assertEqual(sha256((repo / "script/release-all.sh").read_bytes()), sha256(RELEASE_ALL.read_bytes()))
        self.assertTrue((repo / "script/lib/app_lifecycle.sh").read_bytes().startswith(LIB.read_bytes()))
        self.git(repo, "init", "-q")
        self.git(repo, "add", ".")
        self.git(repo, "commit", "-qm", "fixture pinned")
        # Two commits: the build number is 2, one above the stubbed live feed.
        self.git(repo, "commit", "-q", "--allow-empty", "-m", "fixture second")
        origin = self.base / f"{name}-origin.git"
        self.git(self.base, "init", "-q", "--bare", origin)
        self.git(repo, "remote", "add", "origin", origin)
        self.repo, self.release_dir = repo, repo / "dist" / "release"
        self.pinned = self.git(repo, "rev-parse", "HEAD")
        return repo

    def commit_change(self, rel: str, text: str) -> None:
        (self.repo / rel).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / rel).write_text(text, encoding="utf-8")
        self.git(self.repo, "add", "-f", rel)
        self.git(self.repo, "commit", "-qm", f"change {rel}")
        self.pinned = self.git(self.repo, "rev-parse", "HEAD")

    def release(self, *args: str, **extra):
        env = {"NMH_RELEASE_DIR": self.release_dir, "NMHT_RELEASE_DIR": self.release_dir}
        if "--public" in args:
            env.update(NMH_DEVELOPER_ID_APPLICATION=IDENTITY, NMH_NOTARY_PROFILE="test-profile")
        env.update(extra)
        return self.run_cmd([self.repo / "script/release-all.sh", *args], **env)

    def dmg(self) -> Path:
        return self.release_dir / f"NikoMusicHub-{VERSION}.dmg"

    def assert_nothing_left(self, uploaded: bool = False) -> None:
        """No pinned worktree outlives a run, and nothing was uploaded unless the upload itself is the subject."""
        self.assertNotIn("pinned-source", self.git(self.repo, "worktree", "list"))
        self.assertEqual(list((self.repo / "dist").glob("*pinned-source*")), [])
        if not uploaded:
            self.assertEqual(self.call_lines("gh release create"), [])

    def assert_refused_before_the_gates(self, result, *needles: str) -> None:
        self.assert_fails(result, *needles)
        self.assertEqual(self.call_lines("gate-"), [])
        self.assertEqual(self.call_lines("fixture-build"), [])
        self.assertEqual(list(self.release_dir.glob("*.dmg")), [])
        self.assert_nothing_left()

    def test_local_only_builds_the_pinned_commit_whatever_happens_to_the_live_checkout(self) -> None:
        self.release_fixture()
        result = self.release("--local-only", NMHT_MUTATE_LIVE=self.repo)
        self.assert_ok(result)
        # The first gate moved the live checkout on: VERSION, HEAD, an untracked file and both scripts.
        self.assertEqual((self.repo / "VERSION").read_text(encoding="utf-8").strip(), "0.0.0-evil")
        self.assertTrue((self.repo / "untracked-evil.txt").is_file())
        self.assertNotEqual(self.git(self.repo, "rev-parse", "HEAD"), self.pinned)
        gates = self.call_lines("gate-")
        self.assertEqual([gate.split(" root=")[0] for gate in gates],
                         ["gate-ci args=", "gate-e2e strict=1", "gate-ci args=--release", "gate-ci args=--tsan"])
        for gate in gates:
            self.assertIn(".pinned-source", gate)
        for gate in self.call_lines("gate-ci "):
            self.assertIn(f"head={self.pinned} version={VERSION}", gate)
        (build,) = self.call_lines("fixture-build ")
        root, dist, config, commit, lifecycle_sha, signing = BUILD_LINE.match(build).groups()
        self.assertTrue(root.endswith(".pinned-source"), build)
        self.assertEqual((dist, config, commit, signing), (f"{root}/dist/release-build", "release", self.pinned, "-"))
        self.assertFalse(Path(root).exists(), "the pinned worktree must be removed")
        pinned_lifecycle = subprocess.run(["git", "-C", str(self.repo), "show", f"{self.pinned}:script/lib/app_lifecycle.sh"],
                                          env=self.env({}), capture_output=True, check=True).stdout
        self.assertEqual(lifecycle_sha, sha256(pinned_lifecycle))
        self.assertNotIn(b"evil", pinned_lifecycle)
        release_log = (self.release_dir / "release.log").read_text(encoding="utf-8")
        for line in (f"version={VERSION}", f"commit={self.pinned}", f"build_id={VERSION}+{self.pinned[:12]}", "mode=local-only"):
            self.assertIn(f"\n{line}\n", release_log)
        self.assertNotIn("0.0.0-evil", release_log)
        self.assertEqual([path.name for path in self.release_dir.glob("*.dmg")],
                         [f"NikoMusicHub-{VERSION}+{self.pinned[:12]}.LOCAL-ONLY-UNSIGNED.dmg"])
        # Local-only signs with no identity, notarizes nothing, never resolves the Keychain feed key, publishes nothing.
        self.assertIn("hdiutil create", self.log())
        self.assertIn("lipo -archs", self.log())
        for absent in ("codesign --force", "--sign", "notarytool", "stapler", "generate_appcast", "validate-update-feed"):
            self.assertNotIn(absent, self.log())
        self.assertEqual(self.call_lines("gh "), [])
        self.assertIn("update feed skipped; set NMH_SPARKLE_PRIVATE_KEY_FILE", release_log)
        self.assertIn("LOCAL-ONLY: nothing published", release_log)
        self.assert_nothing_left()

    def test_public_dry_run_signs_notarizes_and_staples_before_the_feed_and_publishes_nothing(self) -> None:
        self.release_fixture()
        result = self.release("--public", "--dry-run-publish")
        self.assert_ok(result)
        self.assertIn(f"tag=v{VERSION} (not created yet; rehearsal)", result.stdout)
        self.assertIn("build number 2 advances the live feed (1)", result.stdout)
        self.assertIn("installed release ok", result.stdout)
        self.assertEqual([gate.split(" root=")[0] for gate in self.call_lines("gate-")],
                         ["gate-ci args=", "gate-e2e strict=1", "gate-ci args=--release", "gate-ci args=--tsan"])
        (build,) = self.call_lines("fixture-build ")
        _, dist, config, commit, _, signing = BUILD_LINE.match(build).groups()
        self.assertTrue(dist.endswith(".pinned-source/dist/release-build"), build)
        self.assertEqual((config, commit, signing), ("release", self.pinned, IDENTITY))
        dmg, app = self.dmg(), self.release_dir / "build/NikoMusicHub.app"
        # Tool order: nested-signature proof, app notarization and staple, then the DMG is signed, notarized and
        # stapled, checked as a person installs it, and only then is the feed generated and validated.
        self.assert_in_order(self.log(), [
            "fixture-build ", f"codesign -dvv {app}\n",
            f"xcrun notarytool submit {self.release_dir}/NikoMusicHub-{VERSION}-app-notary.zip --keychain-profile test-profile --wait",
            f"xcrun stapler staple {app}\n", "hdiutil create",
            f"codesign --force --timestamp --identifier {BUNDLE_ID}.dmg --sign {IDENTITY} {dmg}\n",
            f"xcrun notarytool submit {dmg}", f"xcrun stapler staple {dmg}\n", f"hdiutil attach {dmg}",
            "generate_appcast --account ed25519 --download-url-prefix", "validate-update-feed ",
        ])
        release_log = (self.release_dir / "release.log").read_text(encoding="utf-8")
        self.assert_in_order(release_log, [
            "== release identity ==", "== version, release notes and public-tree hygiene ==",
            "/script/release-version-verify.sh\n", "/script/public-tree-hygiene.sh --public-release\n",
            "== local gates ==", "== build app bundle ==",
            "== app signature validation ==", "+ require_secure_timestamps ", "+ require_expected_entitlements ",
            "== notarize and staple app ==", "== package dmg ==", "== notarize and staple dmg ==", "== checksums ==",
            "== candidate artifact verified", "== update feed ==", "+ generate_update_feed ", "== publication ==",
            "DRY-RUN: publication skipped",
        ])
        self.assertEqual((self.release_dir / f"{dmg.name}.sha256").read_text(encoding="utf-8").splitlines(),
                         [f"{sha256(dmg.read_bytes())}  {dmg.name}"])
        self.assertTrue((self.release_dir / "appcast.xml").is_file())
        (validate,) = self.call_lines("validate-update-feed ")
        for pair in (("--version", VERSION), ("--build-number", "2"), ("--minimum-macos", MIN_MACOS),
                     ("--architectures", "arm64"),
                     ("--expected-enclosure-url", f"{REPOSITORY}/releases/download/v{VERSION}/{dmg.name}")):
            self.assertIn(" ".join(pair), validate)
        self.assertNotIn("--ed-key-file", self.log())
        # The release notes are the current CHANGELOG section only.
        notes = (self.release_dir / f"NikoMusicHub-{VERSION}-release-notes.md").read_text(encoding="utf-8")
        changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
        section = changelog.split(f"\n## {VERSION} - ", 1)[1].split("\n## ", 1)[0]
        current = next(line for line in section.splitlines() if line.startswith("- "))
        oldest = [line for line in changelog.splitlines() if line.startswith("- ")][-1]
        self.assertNotIn(oldest, section, "CHANGELOG.md needs an older section worded unlike the current one")
        self.assertIn(current, notes)
        self.assertNotIn(oldest, notes)
        self.assertFalse(re.search(r"^#", notes, re.M), "release notes must hold no heading")
        self.assertEqual(self.call_lines("gh "), [])
        self.assert_nothing_left()

    def test_public_refuses_every_identity_and_input_override_before_pinning(self) -> None:
        self.release_fixture()
        for var in PUBLIC_REFUSED_OVERRIDES:
            with self.subTest(var=var):
                result = self.release("--public", "--dry-run-publish", **{var: self.base / "override"})
                self.assert_refused_before_the_gates(result, f"public release refuses {var};")
        # Git environment that would show git another repository, index, object store or config.
        for var in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                    "GIT_COMMON_DIR", "GIT_REPLACE_REF_BASE", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_COUNT",
                    "GIT_CONFIG_PARAMETERS"):
            with self.subTest(var=var):
                self.reset_calls()
                result = self.release("--public", "--dry-run-publish", **{var: self.base / "override"})
                self.assert_refused_before_the_gates(result, f"public release refuses {var}; git must read")
                self.assertEqual(self.call_lines("git-remote"), [])
        # The refusal comes first, even ahead of the clean-tree check.
        (self.repo / "untracked.txt").write_text("dirty\n", encoding="utf-8")
        result = self.release("--public", "--dry-run-publish", NMH_RELEASE_TEST_MODE=1)
        self.assert_refused_before_the_gates(result, "public release refuses NMH_RELEASE_TEST_MODE;")
        self.assertNotIn("clean working tree", result.stderr)

    def test_public_refuses_a_bad_environment_before_the_gates(self) -> None:
        def tag(*args):
            return lambda: self.git(self.repo, "tag", *args)

        def run_all(*steps):
            return lambda: [step() for step in steps]

        push = lambda *refs: lambda: self.git(self.repo, "push", "-q", "origin", *refs)  # noqa: E731
        dry, publish = ("--public", "--dry-run-publish"), ("--public", "--publish")
        rows = [
            ("no identity", dry, {"NMH_DEVELOPER_ID_APPLICATION": ""}, {}, None,
             ("public release requires NMH_DEVELOPER_ID_APPLICATION",)),
            ("not a Developer ID", dry, {"NMH_DEVELOPER_ID_APPLICATION": "Apple Development: Release Test (TEAM)"}, {},
             None, ("must be a 'Developer ID Application: ...' identity",)),
            ("no notary profile", dry, {"NMH_NOTARY_PROFILE": ""}, {}, None, ("public release requires NMH_NOTARY_PROFILE",)),
            ("foreign host architecture", dry, {}, {"uname": UNAME_X86}, None,
             ("does not include host architecture 'x86_64'",)),
            ("no ripgrep", dry, {}, {"rg": None}, None, ("missing required tool 'rg'",)),
            ("no notarytool", dry, {"NMHT_XCRUN_FIND_FAIL": 1}, {}, None, ("requires notarytool via xcrun",)),
            ("Swift 5", dry, {"NMHT_SWIFT_VERSION": "5.10"}, {}, None, ("requires Swift 6.x",)),
            ("stray local tag", dry, {}, {}, tag("v0.0.2"), ("local tag v0.0.2", "does not match origin (missing)")),
            ("moved local tag", dry, {}, {}, run_all(tag("v0.0.1", "HEAD~1"), push("v0.0.1"), tag("-f", "v0.0.1")),
             ("local tag v0.0.1", "does not match origin")),
            ("no origin", dry, {}, {}, lambda: self.git(self.repo, "remote", "remove", "origin"),
             ("could not list release tags on origin",)),
            ("rehearsal with a stale tag", dry, {}, {}, tag(f"v{VERSION}", "HEAD~1"),
             (f"public release requires tag v{VERSION} to resolve exactly to HEAD",)),
            ("publish without the tag", publish, {}, {}, None,
             (f"public release requires tag v{VERSION} to resolve exactly to HEAD",)),
            ("publish, tag only local", publish, {}, {}, tag(f"v{VERSION}"),
             (f"requires remote tag v{VERSION} on origin to resolve exactly to local release commit", "got missing")),
            ("publish, remote tag elsewhere", publish, {}, {},
             run_all(tag(f"v{VERSION}", "HEAD~1"), push(f"v{VERSION}"), tag("-f", f"v{VERSION}")),
             (f"requires remote tag v{VERSION} on origin to resolve exactly to local release commit",)),
            ("notary host unreachable", dry, {"NMHT_NOTARY_HTTP": "000"}, {}, None,
             ("notary upload endpoint https://notary-submissions-prod.s3.amazonaws.com/ is unreachable",)),
            ("notary credentials", dry, {"NMHT_NOTARY_HISTORY_FAIL": 1}, {}, None,
             ("notary credentials for keychain profile test-profile do not work",)),
            ("live feed unreachable", dry, {"NMHT_CURL_FAIL": 1}, {}, None, ("could not read the live update feed",)),
            ("build number not above the live feed", dry, {"NMHT_LIVE_BUILDS": "1 2"}, {}, None,
             ("CFBundleVersion 2 does not exceed the published sparkle:version 2",)),
        ]
        for index, (label, args, env, tools, prepare, needles) in enumerate(rows):
            with self.subTest(label):
                self.release_fixture(f"repo{index}")
                self.reset_calls()
                for name, body in tools.items():
                    self.tool(name, body)
                if prepare:
                    prepare()
                try:
                    self.assert_refused_before_the_gates(self.release(*args, **env), *needles)
                finally:
                    self.tool("uname", None)
                    if not (self.bin / "rg").is_symlink():
                        (self.bin / "rg").symlink_to(REAL_RG)

    def test_public_refuses_a_bad_build_before_the_dmg(self) -> None:
        rows = [
            # The fixture's key override exists only after the full lifecycle is sourced, so the early key check still
            # sees the commit's key and only the built bundle carries the other one.
            ("bundle key differs from the commit", {"NMHT_RESOLVED_KEY": ALT_KEY},
             f"bundle SUPublicEDKey '{ALT_KEY}' is not SPARKLE_PUBLIC_ED_KEY '{SNAPSHOT_KEY}'"),
            ("another signing identity", {"NMHT_AUTHORITY": "Developer ID Application: Someone Else (OTHER)"},
             f"signature authority is not {IDENTITY}"),
            ("no secure timestamp", {"NMHT_NO_TIMESTAMP": 1}, "signature without a secure timestamp"),
            ("entitlements drifted", {"NMHT_EXTRA_ENTITLEMENT": "<key>com.apple.security.get-task-allow</key><true/>"},
             "app entitlements drifted"),
            ("notary verdict Rejected", {"NMHT_NOTARY_VERDICT": "Rejected"}, "notarization of app rejected"),
            ("notary verdict Invalid", {"NMHT_NOTARY_VERDICT": "Invalid"}, "notarization of app rejected"),
        ]
        for index, (label, env, needle) in enumerate(rows):
            with self.subTest(label):
                self.release_fixture(f"repo{index}")
                self.reset_calls()
                self.assert_fails(self.release("--public", "--dry-run-publish", **env), needle)
                self.assertEqual(len(self.call_lines("fixture-build")), 1)
                for absent in ("hdiutil create", "codesign --force", "generate_appcast"):
                    self.assertNotIn(absent, self.log())
                self.assertEqual(list(self.release_dir.glob("*.dmg")), [])
                self.assert_nothing_left()
                if "NMHT_NOTARY_VERDICT" in env:
                    # A final verdict is not retried, and Apple's log is kept next to the release output.
                    self.assertEqual(len(self.call_lines("xcrun notarytool submit")), 1)
                    saved = self.release_dir / "notary-app-11111111-1111-1111-1111-111111111111.json"
                    self.assertIn(env["NMHT_NOTARY_VERDICT"], saved.read_text(encoding="utf-8"))

    def test_a_failed_gate_stops_the_release_before_anything_is_signed(self) -> None:
        self.release_fixture()
        result = self.release("--public", "--dry-run-publish", NMHT_FAIL_GATE=1)
        self.assert_fails(result, "gate-ci failing on request")
        self.assertIn(".pinned-source", self.call_lines("gate-ci ")[0], "the gate runs after the pin")
        for absent in ("fixture-build", "codesign", "notarytool submit", "xcrun stapler", "hdiutil"):
            self.assertNotIn(absent, self.log())
        self.assertEqual(list(self.release_dir.glob("*.dmg")), [])
        self.assert_nothing_left()

    def test_a_checkout_filter_is_refused_before_any_release_metadata_is_read(self) -> None:
        # A smudge filter changes the pinned checkout's bytes while `git status` stays clean.
        for index, (target, smudge) in enumerate((
            ("SPARKLE_PUBLIC_ED_KEY", f"cat >/dev/null; printf '%s\\n' {ALT_KEY}"),
            ("script/ci.sh", "cat; printf '# smudged\\n'"),
        )):
            with self.subTest(target=target):
                self.release_fixture(f"repo{index}")
                self.reset_calls()
                blob = self.base / f"blob{index}"
                blob.write_bytes(subprocess.run(["git", "-C", str(self.repo), "cat-file", "blob", f"{self.pinned}:{target}"],
                                                env=self.env({}), capture_output=True, check=True).stdout)
                attributes = self.base / f"attributes{index}"
                attributes.write_text(f"{target} filter=evil\n", encoding="utf-8")
                self.git(self.repo, "config", "filter.evil.smudge", smudge)
                self.git(self.repo, "config", "filter.evil.clean", f"cat >/dev/null; cat {shlex.quote(str(blob))}")
                self.git(self.repo, "config", "core.attributesFile", attributes)
                # The premise: a fresh worktree gets other bytes and still reports clean.
                probe = self.base / f"probe{index}"
                self.git(self.repo, "worktree", "add", "--detach", probe, self.pinned)
                self.assertNotEqual((probe / target).read_bytes(), blob.read_bytes())
                self.assertEqual(self.git(probe, "status", "--porcelain=v1", "--untracked-files=all"), "")
                self.git(self.repo, "worktree", "remove", "--force", probe)
                result = self.release("--public", "--dry-run-publish")
                self.assert_refused_before_the_gates(result, f"pinned {target} differs from the blob of {self.pinned}")
                self.assertNotIn("release identity", result.stdout)
                self.assertNotIn("preflight", result.stdout + result.stderr)
                self.assertFalse(self.release_dir.exists())

    def test_the_running_script_must_be_the_pinned_one(self) -> None:
        self.release_fixture()
        # `git status` cannot see this edit, so only the live-vs-pinned comparison catches it.
        self.git(self.repo, "update-index", "--assume-unchanged", "script/release-all.sh")
        with (self.repo / "script/release-all.sh").open("a", encoding="utf-8") as handle:
            handle.write("# live edit\n")
        self.assert_refused_before_the_gates(self.release("--local-only"), "running release-all.sh differs from pinned commit")

    def test_a_resolved_key_that_differs_from_the_commit_is_refused_before_the_gates(self) -> None:
        self.release_fixture()
        # A lifecycle whose key resolver answers another key already in the release-env part main sources first.
        lifecycle = (self.repo / "script/lib/app_lifecycle.sh").read_text(encoding="utf-8")
        marker = '[[ "${1:-}" == "--release-env" ]] && return 0\n'
        self.assertEqual(lifecycle.count(marker), 1)
        self.commit_change("script/lib/app_lifecycle.sh", lifecycle.replace(
            marker, f"nmh_sparkle_public_ed_key() {{ printf '%s\\n' {ALT_KEY}; }}\n" + marker))
        result = self.release("--public", "--dry-run-publish")
        self.assert_refused_before_the_gates(
            result, f"public release Sparkle public key mismatch: the resolved key differs from SPARKLE_PUBLIC_ED_KEY of {self.pinned}")
        self.assertNotIn("bundle SUPublicEDKey", result.stderr)
        for absent in ("codesign", "xcrun", "notarytool", "hdiutil", "generate_appcast"):
            self.assertNotIn(absent, self.log())
        self.assertFalse(self.release_dir.exists(), "no release log or output before the refusal")

    def test_replacement_objects_cannot_substitute_the_pinned_tree(self) -> None:
        self.release_fixture()
        # A replacement commit with the same parents and a substitute Package.swift, enabled only in new
        # worktrees: the live checkout turns replacement off, and a post-checkout hook turns it on in the pinned
        # worktree and checks the substitute out there.
        script = r"""set -euo pipefail
cd "$1"
pinned="$(git rev-parse HEAD)"
evil="$(mktemp "$TMPDIR/evil.XXXXXX")"
{ git cat-file blob HEAD:Package.swift; printf '// substituted\n'; } >"$evil"
export GIT_INDEX_FILE="$TMPDIR/evil-index"
git read-tree HEAD
git update-index --cacheinfo "100644,$(git hash-object -w "$evil"),Package.swift"
tree="$(git write-tree)"
unset GIT_INDEX_FILE
commit="$(git cat-file commit HEAD | sed "1s/^tree .*/tree $tree/" | git hash-object -t commit -w --stdin)"
git replace "$pinned" "$commit"
git config extensions.worktreeConfig true
git config core.useReplaceRefs false
cat >.git/hooks/post-checkout <<'HOOK'
#!/bin/bash
unset GIT_NO_REPLACE_OBJECTS GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
git config --worktree core.useReplaceRefs true
git read-tree -u --reset HEAD
HOOK
chmod +x .git/hooks/post-checkout
"""
        self.assert_ok(self.bash(script, self.repo))
        real = subprocess.run(["git", "-C", str(self.repo), "--no-replace-objects", "cat-file", "blob", f"{self.pinned}:Package.swift"],
                              env=self.env({}), capture_output=True, check=True).stdout
        # The premise: HEAD names the commit, the checkout holds the substitute and git calls it clean.
        probe = self.base / "probe"
        self.git(self.repo, "worktree", "add", "--detach", probe, self.pinned)
        self.assertEqual(self.git(probe, "rev-parse", "HEAD"), self.pinned)
        self.assertIn(b"// substituted", (probe / "Package.swift").read_bytes())
        self.assertEqual(self.git(probe, "status", "--porcelain=v1", "--untracked-files=all"), "")
        self.git(self.repo, "worktree", "remove", "--force", probe)
        self.assertEqual(self.git(self.repo, "status", "--porcelain=v1", "--untracked-files=all"), "")
        self.assertNotIn(b"// substituted", real)
        for args in (("--public", "--dry-run-publish"), ("--local-only",)):
            with self.subTest(args=args):
                self.reset_calls()
                result = self.release(*args)
                self.assert_refused_before_the_gates(result, f"pinned Package.swift differs from the blob of {self.pinned}")
                self.assertNotIn("release identity", result.stdout)

    def test_pinned_files_changed_after_the_pin_are_refused_before_the_gates_and_the_build(self) -> None:
        rows = [
            ("a gate script changed during the live-feed request", {"NMHT_MUTATE_PINNED_ON_FEED": "script/ci.sh"},
             "pinned script/ci.sh differs from the blob of", False),
            ("an untracked source added during the live-feed request", {"NMHT_MUTATE_PINNED_ON_FEED": "Sources/Evil.swift"},
             "release artifacts require a completely clean working tree", False),
            ("the lifecycle changed by a gate", {"NMHT_MUTATE_PINNED_IN_GATE": "script/lib/app_lifecycle.sh"},
             "pinned script/lib/app_lifecycle.sh differs from the blob of", True),
        ]
        for index, (label, env, needle, gates_ran) in enumerate(rows):
            with self.subTest(label):
                self.release_fixture(f"repo{index}")
                self.reset_calls()
                result = self.release("--public", "--dry-run-publish", **env)
                self.assert_fails(result, needle)
                gates = [gate.split(" root=")[0] for gate in self.call_lines("gate-")]
                self.assertEqual(gates, ["gate-ci args=", "gate-e2e strict=1", "gate-ci args=--release", "gate-ci args=--tsan"]
                                 if gates_ran else [])
                for absent in ("fixture-build", "codesign", "notarytool submit", "hdiutil", "generate_appcast"):
                    self.assertNotIn(absent, self.log())
                self.assert_nothing_left()

    def test_a_dmg_replaced_after_its_verification_is_neither_signed_into_the_feed_nor_uploaded(self) -> None:
        name = f"NikoMusicHub-{VERSION}.dmg"
        rows = [
            ("replaced at the end of its verification", "NMHT_SWAP_AT_SPCTL", None, f"{name} changed while it was verified", False),
            ("the copy replaced while generate_appcast signs it", "NMHT_SWAP_AT_FEED", "workspace",
             "the DMG changed while generate_appcast signed it", True),
            ("replaced while the feed is generated", "NMHT_SWAP_AT_FEED", None, f"/{name} is not the verified candidate", True),
            ("replaced while the feed validator reads it", "NMHT_SWAP_AT_VALIDATE", None,
             "the DMG or the appcast changed while the feed validator read them", True),
        ]
        for index, (label, var, value, needle, feed_ran) in enumerate(rows):
            with self.subTest(label):
                hosted = self.publish_fixture(f"repo{index}")
                self.reset_calls()
                result = self.release("--public", "--publish", NMHT_HOSTED=hosted, **{var: value or self.dmg()})
                self.assert_fails(result, needle)
                self.assertTrue(self.call_lines("dmg-swapped "), "the swap must have happened")
                self.assertEqual(bool(self.call_lines("generate_appcast ")), feed_ran)
                self.assertEqual([line.split()[1] for line in self.call_lines("gh ")], ["auth"])
                self.assertFalse(hosted.exists())
                self.assert_nothing_left()

    def test_a_failed_attach_with_a_relative_tmpdir_leaves_no_mount_folder(self) -> None:
        self.release_fixture()
        # The DMG is verified from the pinned checkout, so ".." is <repo>/dist there and <base> after cleanup's cd.
        # The script starts in the sandbox, so even bash's here-document files stay inside it.
        result = self.run_cmd([self.repo / "script/release-all.sh", "--local-only"], cwd=self.tmp, TMPDIR="..",
                              NMHT_ATTACH_FAIL=1, NMH_RELEASE_DIR=self.release_dir, NMHT_RELEASE_DIR=self.release_dir)
        self.assert_fails(result, "attach failing on request")
        (attach,) = self.call_lines("hdiutil attach ")
        mount = attach.split(" -mountpoint ")[1].split(" ")[0]
        self.assertTrue(mount.startswith(f"{self.repo}/dist/") and "/nmh-release-mount." in mount, attach)
        self.assertIn(f"hdiutil detach {mount} -quiet -force", self.log())
        self.assertEqual(list(self.base.rglob("nmh-release-mount.*")), [])
        self.assert_nothing_left()

    def publish_fixture(self, name: str) -> Path:
        self.release_fixture(name)
        self.git(self.repo, "tag", "v0.0.1", "HEAD~1")
        self.git(self.repo, "tag", f"v{VERSION}")
        self.git(self.repo, "push", "-q", "origin", "v0.0.1", f"v{VERSION}")
        return self.base / f"{name}-hosted"

    def test_publish_uploads_exactly_the_validated_assets_and_verifies_them_where_they_landed(self) -> None:
        hosted = self.publish_fixture("repo")
        result = self.release("--public", "--publish", NMHT_HOSTED=hosted)
        self.assert_ok(result)
        dmg = self.dmg()
        names = [dmg.name, f"{dmg.name}.sha256", "appcast.xml"]
        self.assertEqual(sorted(path.name for path in hosted.iterdir()), sorted(names))
        for name in names:
            self.assertEqual((hosted / name).read_bytes(), (self.release_dir / name).read_bytes())
        gh = self.call_lines("gh ")
        self.assertEqual([" ".join(line.split()[:3]) for line in gh],
                         ["gh auth status", "gh release create", "gh release view", "gh release download"])
        self.assertTrue(gh[1].startswith(f"gh release create v{VERSION} {dmg} {dmg}.sha256 {self.release_dir}/appcast.xml --verify-tag "))
        self.assertFalse([line for line in gh if " upload" in line or "--clobber" in line])
        tag_check = f":: ls-remote --tags origin refs/tags/v{VERSION} refs/tags/v{VERSION}^{{}}"
        self.assert_in_order(self.log(), [
            tag_check, "fixture-build", tag_check, "gh release create", tag_check,
            f"gh release view v{VERSION} --json tagName,isDraft,isPrerelease,assets", "gh release download",
            f"validate-update-feed --appcast {self.release_dir}/hosted-download/appcast.xml",
            f"hdiutil attach {self.release_dir}/hosted-download/{dmg.name}",
        ])
        self.assertIn(f"hosted GitHub Release contract verified for v{VERSION}: 3 exact assets", result.stdout)
        self.assertIn("== hosted artifact verified", (self.release_dir / "release.log").read_text(encoding="utf-8"))
        self.assert_nothing_left(uploaded=True)

    def test_publish_refuses_assets_that_changed_or_landed_wrong(self) -> None:
        name = f"NikoMusicHub-{VERSION}.dmg"
        rows = [
            ("DMG replaced after validation", lambda: {"NMHT_SWAP_DMG": self.dmg()},
             f"{self.base}/repo0/dist/release/{name} changed after validation", False),
            ("an extra hosted asset", lambda: {"NMHT_GH_VIEW": "extra-asset"}, "unexpected=['stray.txt']", True),
            ("an asset not uploaded", lambda: {"NMHT_GH_VIEW": "not-uploaded"}, "is not an uploaded, non-empty file", True),
            ("hosted bytes differ", lambda: {"NMHT_GH_TAMPER": name}, f"hosted asset differs from candidate: {name}", True),
        ]
        for index, (label, env, needle, uploaded) in enumerate(rows):
            with self.subTest(label):
                hosted = self.publish_fixture(f"repo{index}")
                self.reset_calls()
                self.assert_fails(self.release("--public", "--publish", NMHT_HOSTED=hosted, **env()), needle)
                self.assert_nothing_left(uploaded=uploaded)
                if not uploaded:
                    # gh ran for its auth check only, never for the upload.
                    self.assertIn("dmg-swapped", self.log())
                    self.assertEqual([line.split()[1] for line in self.call_lines("gh ")], ["auth"])

    def test_local_only_keeps_the_source_and_key_overrides_public_refuses(self) -> None:
        self.release_fixture()
        version_file, bundle_file = self.base / "override-VERSION", self.base / "override-BUNDLE_ID"
        version_file.write_text(f"{VERSION}\n", encoding="utf-8")
        bundle_file.write_text(f"{BUNDLE_ID}\n", encoding="utf-8")
        self.assert_ok(self.release("--local-only", NMH_VERSION_FILE=version_file, NMH_BUNDLE_ID_FILE=bundle_file,
                                    NMH_SPARKLE_PUBLIC_ED_KEY=ALT_KEY))
        self.assert_nothing_left()
        # Local-only drops the git environment public refuses: the pin is still this checkout's HEAD.
        other = self.base / "other-repo"
        other.mkdir()
        self.git(other, "init", "-q")
        self.git(other, "commit", "-q", "--allow-empty", "-m", "other")
        self.reset_calls()
        self.assert_ok(self.release("--local-only", GIT_DIR=other / ".git", GIT_INDEX_FILE=self.base / "no-index",
                                    GIT_CONFIG_COUNT=1, GIT_CONFIG_KEY_0="core.useReplaceRefs", GIT_CONFIG_VALUE_0="true"))
        (build,) = self.call_lines("fixture-build ")
        self.assertEqual(BUILD_LINE.match(build).group(4), self.pinned)
        self.assert_nothing_left()

    def test_a_local_feed_is_signed_only_with_an_explicit_throwaway_key(self) -> None:
        self.release_fixture()
        missing = self.base / "missing-key"
        self.assert_fails(self.release("--local-only", NMH_SPARKLE_PRIVATE_KEY_FILE=missing),
                          f"NMH_SPARKLE_PRIVATE_KEY_FILE does not exist: {missing}")
        self.assertNotIn("generate_appcast", self.log())
        self.assert_nothing_left()
        self.reset_calls()
        key_file = self.base / "throwaway-key"
        key_file.write_text("test-only\n", encoding="utf-8")
        nested_log = self.release_dir / "logs/nested/release.log"
        self.assert_ok(self.release("--local-only", NMH_SPARKLE_PRIVATE_KEY_FILE=key_file, NMH_RELEASE_LOG=nested_log))
        (generate,) = self.call_lines("generate_appcast ")
        self.assertTrue(generate.startswith(f"generate_appcast --ed-key-file {key_file} "), generate)
        self.assertNotIn("--account", self.log())
        self.assertEqual(len(self.call_lines("validate-update-feed ")), 1)
        self.assertTrue((self.release_dir / "appcast.xml").is_file())
        self.assertIn("== release identity ==", nested_log.read_text(encoding="utf-8"))
        self.assert_nothing_left()

    def test_release_refuses_bad_arguments_output_trees_and_release_inputs(self) -> None:
        def undated_changelog():
            text = (self.repo / "CHANGELOG.md").read_text(encoding="utf-8")
            text = re.sub(rf"^## {re.escape(VERSION)} - \d{{4}}-\d{{2}}-\d{{2}}$", f"## {VERSION} - Unreleased", text, 1, re.M)
            self.commit_change("CHANGELOG.md", text)

        rows = [
            ("local-only cannot publish", ("--local-only", "--publish"), {}, None, "local-only release cannot publish"),
            ("unknown flag", ("--public", "--dry-run-publish", "--skip-tests"), {}, None, "usage:"),
            ("public without a publish mode", ("--public",), {}, None,
             "public release requires exactly one of --publish or --dry-run-publish"),
            ("output outside dist", ("--local-only",), {"NMH_RELEASE_DIR": self.base / "outside"}, None,
             "release output must be a child of"),
            ("dirty tree", ("--local-only",), {}, lambda: (self.repo / "untracked.txt").write_text("x", encoding="utf-8"),
             "release artifacts require a completely clean working tree, including untracked files; "
             "use ./script/dev.sh run for dirty local development builds"),
            ("undated CHANGELOG section", ("--local-only",), {}, undated_changelog,
             f"CHANGELOG.md needs a dated '## {VERSION} - YYYY-MM-DD' heading"),
            ("private planning state", ("--local-only",), {},
             lambda: self.commit_change(".planning/STATE.md", "private\n"),
             ".planning/STATE.md: public source tree must not ship private planning or agent state"),
        ]
        for index, (label, args, env, prepare, needle) in enumerate(rows):
            with self.subTest(label):
                self.release_fixture(f"repo{index}")
                self.reset_calls()
                if prepare:
                    prepare()
                self.assert_refused_before_the_gates(self.release(*args, **env), needle)
                self.assertFalse((self.base / "outside").exists())


class ReleaseHelperFunctionTests(SandboxTestCase):
    """Helper behavior a whole pipeline run cannot reach: a race, a defense-in-depth guard, a real DEVELOPER_DIR."""

    TOOLS = PIPELINE_TOOLS

    def test_an_accepted_verdict_in_a_long_transcript_is_read_without_a_pipe_race(self) -> None:
        notarize = shell_function(RELEASE_ALL, "notarize")
        for attempt in range(25):
            result = self.bash(f"set -euo pipefail\nLOG_FILE=/dev/null RELEASE_DIR={self.base} NMH_NOTARY_PROFILE=stub\n"
                               f"{notarize}\nnotarize app /dev/null")
            self.assertEqual(result.returncode, 0, f"run {attempt}: {tail(result)}")

    def test_the_pinned_checkout_must_hold_exactly_the_commit_tree(self) -> None:
        functions = 'die() { echo "$*" >&2; exit 1; }\n' + "".join(
            shell_function(RELEASE_ALL, name) for name in ("pin_git", "require_pinned_bytes"))
        rows = [
            ("the commit's own checkout", "", None),
            ("an extra tracked path", "printf 'x\\n' >extra.txt; git add extra.txt",
             "pinned index does not list exactly the files of"),
            ("a missing file", "rm notes.txt", "pinned checkout is missing notes.txt"),
            ("an executable bit the commit lacks", "chmod +x notes.txt", "pinned notes.txt is executable, but"),
            ("a lost executable bit", "chmod -x tool.sh", "pinned tool.sh is not executable, but"),
            ("a changed file", "printf 'changed\\n' >>notes.txt", "pinned notes.txt differs from the blob of"),
            ("an unmerged entry",
             'blob="$(git rev-parse HEAD:notes.txt)"; printf "0 %s\\tnotes.txt\\n100644 %s 1\\tnotes.txt\\n100644 %s 2\\tnotes.txt\\n" '
             '"$(printf 0%.0s {1..40})" "$blob" "$blob" | git update-index --index-info',
             "pinned checkout has an unmerged entry for notes.txt"),
            ("a tracked symlink", "ln -s notes.txt link; git add link; git commit -qm link",
             "tracks link as blob mode 120000; release checkouts hold regular files only"),
            # Replacement objects on, as git uses them by default: the index, the files and every replaced read agree.
            ("a replacement commit",
             'printf "changed\\n" >notes.txt; git add notes.txt; tree="$(git write-tree)"; '
             'git replace HEAD "$(git cat-file commit HEAD | sed "1s/^tree .*/tree $tree/" | git hash-object -t commit -w --stdin)"; '
             '[[ -z "$(git status --porcelain)" ]]',
             "' is not the entry '100644 "),
        ]
        for index, (label, change, needle) in enumerate(rows):
            with self.subTest(label):
                repo = self.base / f"pin{index}"
                repo.mkdir()
                (repo / "VERSION").write_text("1.0.0\n", encoding="utf-8")
                (repo / "notes.txt").write_text("notes\n", encoding="utf-8")
                (repo / "tool.sh").write_text("#!/bin/sh\n", encoding="utf-8")
                (repo / "tool.sh").chmod(0o755)
                self.git(repo, "init", "-q")
                self.git(repo, "add", ".")
                self.git(repo, "commit", "-qm", "pinned")
                result = self.bash(f"set -euo pipefail\ncd {shlex.quote(str(repo))}\n{change}\n"
                                   f'COMMIT="$(git --no-replace-objects rev-parse HEAD)"\n{functions}\n'
                                   f'require_pinned_bytes {shlex.quote(str(repo))}\necho pinned-ok')
                if needle is None:
                    self.assert_ok(result)
                    self.assertIn("pinned-ok", result.stdout)
                else:
                    self.assert_fails(result, needle)
                    self.assertNotIn("pinned-ok", result.stdout)

    def test_the_preflight_asks_the_selected_developer_dir_for_its_swift(self) -> None:
        # Function level: /usr/bin/python3 is an xcrun shim, so a whole run cannot select a made-up DEVELOPER_DIR.
        selected = self.base / "SelectedDeveloper"
        result = self.bash(f"set -euo pipefail\n{shell_function(RELEASE_ALL, 'release_swift_version')}\nrelease_swift_version",
                           DEVELOPER_DIR=selected)
        self.assert_ok(result)
        self.assertIn("Swift version 6.99.0", result.stdout)
        self.assertEqual(self.call_lines("swift "), [f"swift --version DEVELOPER_DIR={selected}"])

    def test_a_local_feed_never_falls_back_to_the_keychain_key(self) -> None:
        probe = self.base / "tool-probe"
        result = self.bash(f"set -euo pipefail\n{shell_function(RELEASE_ALL, 'generate_update_feed')}\n"
                           f"find_generate_appcast() {{ touch {probe}; return 1; }}\n"
                           f"MODE=local-only RELEASE_DIR={self.base}\ngenerate_update_feed /dev/null /dev/null")
        self.assert_fails(result, "local-only update feed generation requires NMH_SPARKLE_PRIVATE_KEY_FILE")
        self.assertFalse(probe.exists(), "the signing tool must not be resolved without an explicit test key")


# MARK: validate-update-feed.py


class UpdateFeedValidatorTests(SandboxTestCase):
    URL = "https://example.invalid/NikoMusicHub-9.9.9.dmg"

    def setUp(self) -> None:
        super().setUp()
        self.key, self.other_key = ed25519.Ed25519PrivateKey.generate(), ed25519.Ed25519PrivateKey.generate()
        self.cases = 0

    @staticmethod
    def public(key) -> str:
        raw = key.public_key().public_bytes(encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw)
        return base64.b64encode(raw).decode("ascii")

    def validate(self, change=lambda case: None):
        case = types.SimpleNamespace(artifact=b"feed-fixture-artifact-bytes", trailer_key=None)
        case.info = {"CFBundleShortVersionString": "9.9.9", "CFBundleVersion": "4242",
                     "SUFeedURL": "https://example.invalid/appcast.xml", "SUPublicEDKey": self.public(self.key)}
        case.args = {"--version": "9.9.9", "--build-number": "4242", "--minimum-macos": "14.2",
                     "--architectures": "arm64", "--expected-enclosure-url": self.URL}
        case.rss = ElementTree.Element("rss", {"version": "2.0"})
        channel = ElementTree.SubElement(case.rss, "channel")
        ElementTree.SubElement(channel, "title").text = "Fixture"
        case.item = ElementTree.SubElement(channel, "item")
        ElementTree.SubElement(case.item, "title").text = "9.9.9"
        ElementTree.SubElement(case.item, "description").text = "Fixture notes."
        for name, text in (("shortVersionString", "9.9.9"), ("version", "4242"), ("minimumSystemVersion", "14.2"),
                           ("hardwareRequirements", "arm64")):
            ElementTree.SubElement(case.item, f"{{{SPARKLE_NS}}}{name}").text = text
        case.enclosure = ElementTree.SubElement(case.item, "enclosure", {
            "url": self.URL, "length": str(len(case.artifact)),
            f"{{{SPARKLE_NS}}}edSignature": base64.b64encode(self.key.sign(case.artifact)).decode("ascii")})
        change(case)
        self.cases += 1
        folder = self.base / f"feed{self.cases}"
        (folder / "Fixture.app/Contents").mkdir(parents=True)
        (folder / "Fixture.app/Contents/Info.plist").write_bytes(plistlib.dumps(case.info))
        (folder / "update.bin").write_bytes(case.artifact)
        feed = ElementTree.tostring(case.rss, encoding="utf-8", xml_declaration=True)
        if case.trailer_key:
            signature = base64.b64encode(case.trailer_key.sign(feed)).decode("ascii")
            feed += f"\n<!-- sparkle-signatures:\nedSignature: {signature}\nlength: {len(feed)}\n-->\n".encode()
        (folder / "appcast.xml").write_bytes(feed)
        args = ["--appcast", folder / "appcast.xml", "--artifact", folder / "update.bin", "--app", folder / "Fixture.app"]
        for option, value in case.args.items():
            args += [option, value]
        return self.run_cmd(["/usr/bin/python3", ROOT / "script/validate-update-feed.py", *args])

    def test_a_feed_the_shipped_app_can_consume_passes(self) -> None:
        signed = {"SURequireSignedFeed": True, "SUVerifyUpdateBeforeExtraction": True}
        for label, change, expected in (
            ("unsigned feed", lambda case: None, "feed_signed=no"),
            ("signed feed", lambda case: (case.info.update(signed), setattr(case, "trailer_key", self.key)), "feed_signed=yes"),
            # A trailer the app does not require is never reported as signed.
            ("unrequired trailer", lambda case: setattr(case, "trailer_key", self.other_key), "feed_signed=unverified"),
        ):
            with self.subTest(label):
                result = self.validate(change)
                self.assert_ok(result)
                self.assertIn(expected, result.stdout)

    def test_a_feed_the_shipped_app_would_reject_fails(self) -> None:
        signed = {"SURequireSignedFeed": True, "SUVerifyUpdateBeforeExtraction": True}

        def sparkle(name, text):
            return lambda case: setattr(case.item.find(f"{{{SPARKLE_NS}}}{name}"), "text", text)

        def arg(option, value):
            return lambda case: case.args.update({option: value})

        def info(**values):
            return lambda case: case.info.update(values)

        rows = [
            ("signed by another key", info(SUPublicEDKey=self.public(self.other_key)),
             "enclosure signature does not verify against the SUPublicEDKey embedded in the candidate app bundle"),
            ("tampered enclosure", lambda case: setattr(case, "artifact", case.artifact.upper()),
             "enclosure signature does not verify"),
            ("wrong length", lambda case: case.enclosure.set("length", str(len(case.artifact) + 1)),
             "appcast enclosure length is"),
            ("wrong enclosure URL", arg("--expected-enclosure-url", "https://example.invalid/other.dmg"),
             "appcast enclosure url is"),
            ("feed URL not HTTPS", info(SUFeedURL="http://example.invalid/appcast.xml"), "SUFeedURL is not HTTPS"),
            ("feed version mismatch", sparkle("shortVersionString", "9.9.8"), "appcast sparkle:shortVersionString is '9.9.8'"),
            ("bundle version mismatch", info(CFBundleShortVersionString="9.9.8"), "candidate bundle CFBundleShortVersionString"),
            ("stale bundle build", info(CFBundleVersion="4241"), "candidate bundle CFBundleVersion"),
            ("stale sparkle:version", sparkle("version", "4241"), "appcast sparkle:version is '4241'"),
            ("no architecture", arg("--architectures", ""), "requires exactly one arm64 architecture"),
            ("two architectures", arg("--architectures", "arm64 x86_64"), "requires exactly one arm64 architecture"),
            ("wrong hardware", sparkle("hardwareRequirements", "x86_64"), "sparkle:hardwareRequirements"),
            ("extra enclosure", lambda case: case.item.append(copy.deepcopy(case.enclosure)), "exactly one full enclosure"),
            ("delta enclosure", lambda case: case.enclosure.set(f"{{{SPARKLE_NS}}}deltaFrom", "4241"), "deltaFrom"),
            ("signed feed required, no trailer", info(**signed), "carries no sparkle-signatures trailer"),
            ("signed feed without verify-before-extraction", info(SURequireSignedFeed=True), "without its prerequisite"),
            ("feed signed by another key", lambda case: (case.info.update(signed), setattr(case, "trailer_key", self.other_key)),
             "appcast feed signature does not verify"),
        ]
        for label, change, needle in rows:
            with self.subTest(label):
                self.assert_fails(self.validate(change), needle)


# MARK: dev.sh

DEV_LIFECYCLE_STUB = r'''NMH_APP_NAME=NikoMusicHub
NMH_CANONICAL_BUNDLE_ID="$NMHT_BUNDLE_ID"
NMH_MARKETING_VERSION=1.0.0
NMH_BUILD_CONFIGURATION=debug
NMH_APP_BUNDLE="$ROOT_DIR/dist/NikoMusicHub.app"
NMH_APP_BINARY="$NMH_APP_BUNDLE/Contents/MacOS/NikoMusicHub"
event() { echo "$*" >>"$NMHT_EVENTS"; }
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
  [[ -z "${NMHT_BREAK_SIGNATURE:-}" ]] || printf 'unsealed' >"$NMH_APP_BUNDLE/Contents/Resources/added"
  # An unreadable executable makes the real /usr/bin/shasum fail.
  [[ -z "${NMHT_UNREADABLE_BINARY:-}" ]] || chmod 000 "$NMH_APP_BINARY"
  # dev.sh then hits an unbound variable on its own verification line, after its cleanup trap is set.
  [[ -z "${NMHT_UNBOUND:-}" ]] || unset NMH_BUILD_CONFIGURATION
  event "build ${NMH_BUILD_ID:-}"
}
# The real name check: a caller-named suite such as NSGlobalDomain passes it.
nmh_prepare_isolated_app() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$1" != "$NMH_CANONICAL_BUNDLE_ID" ]] || return 1
  NMH_ISOLATED_APP_BUNDLE="$ROOT_DIR/dist/isolated-apps/copy/NikoMusicHub.app"
  NMH_ISOLATED_APP_BINARY="$NMH_ISOLATED_APP_BUNDLE/Contents/MacOS/NikoMusicHub"
  mkdir -p "$(dirname "$NMH_ISOLATED_APP_BINARY")"
  printf '#!/usr/bin/env bash\necho "launch suite=$NIKO_MUSIC_HUB_SETTINGS_SUITE logs=${OS_ACTIVITY_DT_MODE:-off}" >>"$NMHT_EVENTS"\nfind "$HOME" -type d >"$NMHT_SANDBOX/dirs-at-launch"\n' >"$NMH_ISOLATED_APP_BINARY"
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
  return "${NMHT_VERIFY_STATUS:-0}"
}
nmh_stop_app_binary() {
  event stop-installed
  # A foreign bundle that appears at the destination during the build must still be refused.
  if [[ -n "${NMHT_PLANT_FOREIGN:-}" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.example.Evil' "${1%/Contents/MacOS/*}/Contents/Info.plist"
  fi
}
'''


class DevShTests(SandboxTestCase):
    """The real dev.sh against a lifecycle double in a disposable repository: no GUI, no real settings."""

    # PATH tools that lie: a codesign that accepts every bundle and a shasum with a wrong digest. The installer
    # uses the absolute system tools, so neither may change an outcome.
    # A defaults that logs instead of writing.
    TOOLS = {"codesign": "#!/bin/bash\nexit 0\n", "shasum": '#!/bin/bash\nprintf "%064d  %s\\n" 0 "${@: -1}"\n',
             "defaults": '#!/bin/bash\necho "defaults $1 $2 $3" >>"$NMHT_EVENTS"\nprintf "%s\\n" "$*" >>"$NMHT_CALLS"\n'}

    def setUp(self) -> None:
        super().setUp()
        self.repo, self.events = self.base / "dev-repo", self.base / "events"
        (self.repo / "script/lib").mkdir(parents=True)
        shutil.copy2(ROOT / "script/dev.sh", self.repo / "script/dev.sh")
        (self.repo / "script/lib/app_lifecycle.sh").write_text(DEV_LIFECYCLE_STUB, encoding="utf-8")
        self.git(self.repo, "init", "-q")
        self.git(self.repo, "add", "script")
        self.git(self.repo, "commit", "-qm", "fixture")
        self.install_dir = self.base / "install-dest"
        self.installed = self.install_dir / "NikoMusicHub.app"

    def dev(self, *args, cwd=None, **env):
        self.events.write_text("", encoding="utf-8")
        return self.run_cmd(["bash", self.repo / "script/dev.sh", *args], cwd=cwd, NMHT_EVENTS=self.events,
                            NMHT_BUNDLE_ID=BUNDLE_ID, **env)

    def event_lines(self) -> list:
        text = re.sub(r"NikoMusicHubDev\.[0-9A-Fa-f-]+", "NikoMusicHubDev.ID", self.events.read_text(encoding="utf-8"))
        return [re.sub(r"^build 1\.0\.0\+[0-9a-f.]+(dirty\.[0-9a-f]+)?$", "build", line) for line in text.splitlines()]

    def reset_installed_app(self) -> None:
        shutil.rmtree(self.install_dir, ignore_errors=True)
        (self.installed / "Contents/Resources").mkdir(parents=True)
        (self.installed / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": BUNDLE_ID}))
        (self.installed / "Contents/Resources/marker").write_text("old", encoding="utf-8")

    def assert_installed_untouched(self) -> None:
        self.assertEqual((self.installed / "Contents/Resources/marker").read_text(encoding="utf-8"), "old")
        self.assertEqual(list(self.install_dir.glob(".nmh-install.*")), [], "the staging folder must be removed")

    def test_run_defaults_to_an_isolated_copy_and_only_real_defaults_opens_the_canonical_bundle(self) -> None:
        self.assert_ok(self.dev("run"))
        self.assertEqual(self.event_lines(),
                         ["stop", "build ", "prepare", "defaults write NikoMusicHubDev.ID nikoMusicHub.settings",
                          "launch suite=NikoMusicHubDev.ID logs=YES", "stop-isolated", "forget"])
        self.assertFalse((self.repo / "dist/isolated-apps/copy").exists(), "dev.sh run must remove its isolated copy")
        self.assert_ok(self.dev("run", "--real-defaults"))
        self.assertEqual(self.event_lines(), ["stop", "build ", f"open -n {self.repo}/dist/NikoMusicHub.app"])
        for args in (("run", "--not-a-mode"), ("not-a-command",)):
            with self.subTest(args=args):
                self.assertNotEqual(self.dev(*args).returncode, 0)
                self.assertEqual(self.event_lines(), [], "an invalid command must not stop or build an app")

    def seeded_output_folders(self) -> list:
        folders = []
        for line in self.call_lines("write "):
            _, suite, key, flag, data = line.split(" ")
            self.assertEqual((key, flag), ("nikoMusicHub.settings", "-data"))
            settings = json.loads(bytes.fromhex(data))
            # Only the output folder: the first-run Set Up depends on the flags, roots and Vault, which stay default.
            self.assertEqual(set(settings), {"outputFolder"})
            url = urllib.parse.urlparse(settings["outputFolder"]["url"])
            self.assertEqual((url.scheme, url.path[-1]), ("file", "/"))
            folders.append((suite, Path(urllib.parse.unquote(url.path))))
        return folders

    def test_an_isolated_run_writes_tool_output_into_its_own_data_folder(self) -> None:
        isolated = self.home / "Library/Application Support/Niko Music Hub/Isolated"
        self.assert_ok(self.dev("run"))
        [(suite, folder)] = self.seeded_output_folders()
        self.assertEqual(folder, isolated / suite / "Output")
        self.assertIn(str(folder), (self.base / "dirs-at-launch").read_text(encoding="utf-8").splitlines(),
                      "the output folder must exist before the launch")
        self.assertFalse((isolated / suite).exists(), "the run's data folder must go with its suite")
        self.calls.write_text("", encoding="utf-8")
        self.assert_ok(self.dev("run", "--real-defaults"))
        self.assertEqual(self.call_lines("write ") + self.call_lines("read "), [], "--real-defaults must seed nothing")

    def test_a_caller_cdpath_cannot_redirect_the_isolated_data_folder(self) -> None:
        # With CDPATH set, a relative `cd Library/…` would pick the decoy's folder before the home's.
        isolated = self.home / "Library/Application Support/Niko Music Hub/Isolated"
        decoy = self.base / "decoy"
        (decoy / "Library/Application Support").mkdir(parents=True)
        self.assert_ok(self.dev("run", CDPATH=str(decoy)))
        [(suite, folder)] = self.seeded_output_folders()
        self.assertEqual(folder, isolated / suite / "Output")
        self.assertEqual(sorted(decoy.rglob("*")), [decoy / "Library", decoy / "Library/Application Support"],
                         "nothing may be created or removed in the CDPATH folder")
        self.assertFalse((isolated / suite).exists(), "the run's data folder must go with its suite")

    def test_a_caller_named_suite_is_never_seeded_or_removed(self) -> None:
        # NSGlobalDomain passes the suite name check; a seed there would land in the person's global preferences.
        isolated = self.home / "Library/Application Support/Niko Music Hub/Isolated"
        for suite in ("NSGlobalDomain", "NikoMusicHubDev.kept"):
            with self.subTest(suite=suite):
                self.calls.write_text("", encoding="utf-8")
                self.assert_ok(self.dev("run", NIKO_MUSIC_HUB_SETTINGS_SUITE=suite))
                self.assertEqual(self.event_lines(), ["stop", "build ", "prepare", f"launch suite={suite} logs=YES", "stop-isolated"],
                                 "a named suite gets no defaults call at all and is not forgotten")
                self.assertEqual(self.call_lines("write ") + self.call_lines("read "), [])
                self.assertFalse(isolated.exists(), "a named-suite run creates no isolated data folder")

    def test_a_symlinked_isolated_folder_stops_the_run_before_the_launch(self) -> None:
        uuid = "12345678-ABCD-4ABC-8DEF-0123456789AB"
        suite = f"NikoMusicHubDev.{uuid}"
        self.tool("uuidgen", f"#!/bin/bash\necho {uuid}\n")
        support, elsewhere = self.home / "Library/Application Support", self.base / "elsewhere"
        hub = support / "Niko Music Hub"
        for label, link, planted in (("Niko Music Hub", hub, elsewhere / "Isolated" / suite),
                                     ("Isolated", hub / "Isolated", elsewhere / suite),
                                     ("suite folder", hub / "Isolated" / suite, elsewhere)):
            with self.subTest(link=label):
                shutil.rmtree(support, ignore_errors=True)
                shutil.rmtree(elsewhere, ignore_errors=True)
                planted.mkdir(parents=True)
                (planted / "marker").write_text("keep", encoding="utf-8")
                link.parent.mkdir(parents=True, exist_ok=True)
                link.symlink_to(elsewhere)
                before = sorted(elsewhere.rglob("*"))
                self.calls.write_text("", encoding="utf-8")
                self.assert_fails(self.dev("run"), "refusing the symlink", "nothing seeded")
                self.assertEqual(self.event_lines(), ["stop", "build ", "prepare", "stop-isolated", "forget"],
                                 "the run must stop before the launch")
                self.assertEqual(self.call_lines("write "), [], "no seed may be written")
                self.assertEqual(sorted(elsewhere.rglob("*")), before, "nothing may be created or removed behind the link")
                self.assertEqual((planted / "marker").read_text(encoding="utf-8"), "keep")
                self.assertTrue(link.is_symlink())

    def test_the_seed_refuses_a_suite_this_run_did_not_generate_and_an_unusable_home(self) -> None:
        for label, uuid, env, needle in (("no UUID", "not-a-uuid", {}, "this run did not generate it"),
                                         ("empty HOME", "12345678-ABCD-4ABC-8DEF-0123456789AB", {"HOME": ""}, "no usable home"),
                                         ("relative HOME", "12345678-ABCD-4ABC-8DEF-0123456789AB", {"HOME": "home"}, "no usable home")):
            with self.subTest(label):
                self.tool("uuidgen", f"#!/bin/bash\necho {uuid}\n")
                self.calls.write_text("", encoding="utf-8")
                self.assert_fails(self.dev("run", cwd=self.base, **env), needle)
                self.assertNotIn("launch", " ".join(self.event_lines()))
                self.assertEqual(self.call_lines("write "), [])
                self.assertEqual(list(self.base.rglob("Isolated")), [], "nothing may be created")

    def test_install_refuses_a_bad_destination_before_the_build(self) -> None:
        (self.base / "link-target").mkdir()
        (self.base / "Link.app").symlink_to(self.base / "link-target")
        (self.base / "Wrong.app/Contents").mkdir(parents=True)
        (self.base / "Wrong.app/Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.example.Wrong"}))
        for path, needle in ((self.base / "not-an-app-dir", "must be a .app bundle"), ("relative/Name.app", "must be absolute"),
                             (self.base / "Link.app", "must not be a symlink"),
                             (self.base / "Wrong.app", "does not match canonical")):
            with self.subTest(path=str(path)):
                self.assert_fails(self.dev("install", "--app-path", path), needle)
                self.assertEqual(self.event_lines(), [])
        self.assertTrue((self.base / "Link.app").is_symlink())
        self.assertTrue((self.base / "Wrong.app/Contents/Info.plist").is_file())

    def test_install_verifies_before_it_swaps_and_keeps_the_prior_app_on_failure(self) -> None:
        for label, env, events, needle in (
            ("failed verification", {"NMHT_VERIFY_STATUS": 1}, ["build", "verify new"], ""),
            ("broken signature", {"NMHT_BREAK_SIGNATURE": 1}, ["build", "verify new"], ""),
            ("fatal shell error after staging", {"NMHT_UNBOUND": 1}, None, ""),
            ("binary hash fails", {"NMHT_UNREADABLE_BINARY": 1}, ["build"], ""),
            ("destination turned foreign before the swap", {"NMHT_PLANT_FOREIGN": 1}, None, "does not match canonical"),
        ):
            with self.subTest(label):
                self.reset_installed_app()
                self.assert_fails(self.dev("install", "--app-path", self.installed, **env), needle)
                self.assert_installed_untouched()
                if events is not None:
                    self.assertEqual(self.event_lines(), events)

    def test_install_swaps_in_a_build_pinned_to_head(self) -> None:
        self.reset_installed_app()
        # A stale NMH_SOURCE_COMMIT or NMH_BUILD_ID is ignored: the stub verifier requires HEAD.
        self.assert_ok(self.dev("install", "--app-path", self.installed, NMH_SOURCE_COMMIT="0" * 40, NMH_BUILD_ID="1.0.0+stale"))
        self.assertEqual((self.installed / "Contents/Resources/marker").read_text(encoding="utf-8"), "new")
        self.assertEqual(self.event_lines(), ["build", "verify new", "stop-installed"])
        self.assertEqual(list(self.install_dir.glob(".nmh-install.*")), [], "the prior app's staging folder must go")
        shutil.rmtree(self.install_dir)
        self.install_dir.mkdir()
        self.assert_ok(self.dev("install", "--app-path", self.installed))
        self.assertEqual((self.installed / "Contents/Resources/marker").read_text(encoding="utf-8"), "new")

    def test_two_dirty_trees_at_one_head_get_two_build_ids(self) -> None:
        self.install_dir.mkdir()
        head = self.git(self.repo, "rev-parse", "--short=12", "HEAD")
        ids = []
        (self.repo / "Sources").mkdir()
        for content in ("let a = 1\n", "let a = 2\n"):
            (self.repo / "Sources/a.swift").write_text(content, encoding="utf-8")
            self.assert_ok(self.dev("install", "--app-path", self.installed))
            ids += [line[len("build "):] for line in self.events.read_text(encoding="utf-8").splitlines() if line.startswith("build ")]
        for build_id in ids:
            self.assertRegex(build_id, rf"^1\.0\.0\+{head}\.dirty\.[0-9a-f]{{16}}$")
        self.assertNotEqual(ids[0], ids[1])

    def test_verify_installed_reads_a_relative_path_from_the_callers_folder(self) -> None:
        self.install_dir.mkdir()
        self.assert_ok(self.dev("install", "--app-path", self.installed))
        caller = self.base / "verify-cwd"
        caller.mkdir()
        subprocess.run(["/usr/bin/ditto", str(self.installed), str(caller / "Candidate.app")], check=True)
        self.assert_ok(self.dev("verify-installed", "./Candidate.app", cwd=caller))
        self.assertEqual(self.event_lines(), ["verify new"])
        self.assertNotEqual(self.dev("verify-installed", "./Missing.app", cwd=caller).returncode, 0)


# MARK: app_lifecycle.sh


class AppLifecycleTests(SandboxTestCase):
    TOOLS = {"lipo": PIPELINE_TOOLS["lipo"], "defaults": '#!/bin/bash\necho "defaults $*" >>"$NMHT_CALLS"\n'}

    def lib(self, script: str, release_env: bool = False, **env):
        return self.bash(f"source {shlex.quote(str(LIB))}{' --release-env' if release_env else ''}\n{script}", **env)

    def test_the_bundle_identity_is_permanent_and_unsafe_overrides_are_refused(self) -> None:
        self.assertEqual(BUNDLE_ID, "com.niko96.NikoMusicHub")
        self.assertEqual(self.lib('echo "$NMH_BUILD_CONFIGURATION"').stdout.strip(), "debug")
        for env, needle in (({"NMH_BUNDLE_ID": "local.niko-music-hub.app"}, "does not match canonical"),
                            ({"NMH_APP_BUNDLE": self.base / "unsafe.app"}, "derived from NMH_DIST_DIR"),
                            ({"NMH_DIST_DIR": self.base / "outside"}, "output directory must stay beneath")):
            with self.subTest(env=env):
                self.assert_fails(self.lib("", **env), needle)

    def test_stop_app_binary_finds_long_paths_and_refuses_relative_ones(self) -> None:
        self.assert_ok(self.lib(f"nmh_stop_app_binary {self.base}/Missing.app/Contents/MacOS/NikoMusicHub true"))
        self.assert_fails(self.lib("nmh_stop_app_binary relative/NikoMusicHub true"), "app binary path must be absolute")
        # A path longer than the 79-column non-tty ps width must still be found.
        folder = self.base / ("long-path-" + "x" * 120) / "LongPath.app/Contents/MacOS"
        folder.mkdir(parents=True)
        binary = folder / "NikoMusicHub"
        shutil.copy("/bin/sleep", binary)
        # macOS kills a copied platform binary at launch unless it is signed again (ad-hoc).
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(binary)], capture_output=True, check=True)
        process = subprocess.Popen([str(binary), "30"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
        try:
            for _ in range(50):
                pids = self.lib(f"nmh_running_app_binary_pids {shlex.quote(str(binary))}").stdout.split()
                if str(process.pid) in pids:
                    break
                time.sleep(0.1)
            self.assertIn(str(process.pid), pids)
        finally:
            process.kill()
            process.wait()

    def sign(self, identity: str, refuse: str = ""):
        framework = self.base / "fixture/Sparkle.framework"
        versions = framework / "Versions/B"
        (versions / "XPCServices/Installer.xpc").mkdir(parents=True, exist_ok=True)
        (versions / "Updater.app").mkdir(exist_ok=True)
        (versions / "Autoupdate").touch()
        calls = self.base / "codesign-calls.log"
        calls.write_text("", encoding="utf-8")
        # Shadows the absolute codesign path (nothing is signed); the last argument is the signed target.
        result = self.bash(
            f"source {shlex.quote(str(LIB))}\n"
            f'/usr/bin/codesign() {{ printf "%s\\n" "$*" >>{calls}; [[ -z "$REFUSE" || "${{@: -1}}" != *"$REFUSE" ]]; }}\n'
            f'nmh_sign_bundle "$1" {self.base}/fixture/NikoMusicHub.app {framework} {self.base}/fixture/app.entitlements',
            identity, REFUSE=refuse)
        return result, calls.read_text(encoding="utf-8").splitlines()

    def test_sign_bundle_signs_inside_out_with_the_right_options(self) -> None:
        targets = ["XPCServices/Installer.xpc", "Updater.app", "Autoupdate", "Versions/B", "NikoMusicHub.app"]
        for identity, options, absent in (("-", "--force --timestamp=none", "--options runtime"),
                                          (IDENTITY, "--force --options runtime --timestamp", "--timestamp=none")):
            with self.subTest(identity=identity):
                result, calls = self.sign(identity)
                self.assert_ok(result)
                self.assertEqual(len(calls), len(targets))
                for call, target in zip(calls, targets):
                    self.assertTrue(call.startswith(f"{options} "), call)
                    self.assertTrue(call.endswith(target), call)
                    self.assertNotIn(absent, call)
                    self.assertNotIn("--preserve-metadata", call)
                # Only the app wrapper carries the entitlements; Sparkle's helpers carry none.
                self.assertEqual([call for call in calls if "--entitlements" in call], calls[-1:])
        # A failed nested signature fails the function at once: the app wrapper is never signed.
        result, calls = self.sign("-", refuse="/Autoupdate")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(calls[-1].endswith("/Versions/B/Autoupdate"), calls)
        self.assertFalse([call for call in calls if call.endswith(".app") and "NikoMusicHub" in call])

    def test_the_app_carries_exactly_the_audio_input_entitlement(self) -> None:
        path = self.base / "app.entitlements"
        self.assert_ok(self.lib(f"nmh_write_entitlements {path}"))
        self.assertEqual(plistlib.loads(path.read_bytes()), {"com.apple.security.device.audio-input": True})

    def test_verify_app_bundle_pins_one_exact_build(self) -> None:
        app = self.base / "Verify.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        binary = app / "Contents/MacOS/NikoMusicHub"
        binary.write_text("#!/bin/sh\n", encoding="utf-8")
        binary.chmod(0o755)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleShortVersionString": VERSION, "CFBundleIdentifier": BUNDLE_ID, "LSMinimumSystemVersion": MIN_MACOS,
            "NMHBuildID": f"{VERSION}+abc", "NMHBuildConfiguration": "release", "NMHSourceCommit": "c" * 40}))
        expected = {"NMH_EXPECTED_BUILD_ID": f"{VERSION}+abc", "NMH_EXPECTED_BUILD_CONFIGURATION": "release",
                    "NMH_EXPECTED_SOURCE_COMMIT": "c" * 40, "NMH_EXPECTED_BINARY_SHA256": sha256(binary.read_bytes())}
        result = self.lib(f"nmh_verify_app_bundle {app}", release_env=True, **expected)
        self.assert_ok(result)
        self.assertIn("installed release ok", result.stdout)
        self.assertIn(f"lipo -archs {binary}", self.log())
        for key, value, needle in (
            ("NMH_EXPECTED_SOURCE_COMMIT", "d" * 40, "installed NMHSourceCommit mismatch"),
            ("NMH_EXPECTED_BUILD_CONFIGURATION", "debug", "installed NMHBuildConfiguration mismatch"),
            ("NMH_EXPECTED_BUILD_ID", f"{VERSION}+other", "installed NMHBuildID mismatch"),
            ("NMH_EXPECTED_BINARY_SHA256", "0" * 64, "installed binary hash mismatch"),
        ):
            with self.subTest(key=key):
                self.assert_fails(self.lib(f"nmh_verify_app_bundle {app}", release_env=True, **{**expected, key: value}), needle)
        # A hash that failed upstream is refused, never read as "no hash check".
        for bad in ("", "not-a-sha256", "0123"):
            with self.subTest(hash=bad):
                self.assert_fails(self.lib(f"nmh_verify_app_bundle {self.base}/no-such.app", release_env=True,
                                           NMH_EXPECTED_BINARY_SHA256=bad), "expected binary hash is not a SHA-256")

    def test_forgetting_a_throwaway_suite_removes_it_completely_and_never_the_real_domain(self) -> None:
        preferences = self.home / "Library/Preferences"
        preferences.mkdir(parents=True)
        suite = "NikoMusicHubE2E.release-tooling-test"
        isolated = f"{BUNDLE_ID}.isolated.{sha256(suite.encode())[:16]}"
        for domain in (suite, isolated, BUNDLE_ID):
            (preferences / f"{domain}.plist").write_text("fixture", encoding="utf-8")
        self.assert_ok(self.lib(f"nmh_forget_settings_suite {suite}"))
        self.assertEqual(self.call_lines("defaults "), [f"defaults delete {suite}", f"defaults delete {isolated}"])
        self.assertFalse((preferences / f"{suite}.plist").exists())
        self.assertFalse((preferences / f"{isolated}.plist").exists())
        self.reset_calls()
        self.assert_fails(self.lib(f"nmh_forget_settings_suite {BUNDLE_ID}"), "refusing to forget settings suite")
        self.assertEqual(self.call_lines("defaults "), [])
        self.assertTrue((preferences / f"{BUNDLE_ID}.plist").is_file())

    def test_the_live_feed_build_number_is_the_highest_published_and_fails_closed(self) -> None:
        result = self.lib("nmh_live_feed_max_build_number", release_env=True, NMHT_LIVE_BUILDS="368 1201")
        self.assert_ok(result)
        self.assertEqual(result.stdout.strip(), "1201")
        self.assertIn(f"{REPOSITORY}/releases/latest/download/appcast.xml", self.call_lines("curl ")[0])
        self.assertNotEqual(self.lib("set -o pipefail; nmh_live_feed_max_build_number", release_env=True,
                                     NMHT_CURL_FAIL=1).returncode, 0)


# MARK: release-version-verify.sh and public-tree-hygiene.sh


class ReleaseVersionVerifyTests(SandboxTestCase):
    VERIFY = ROOT / "script/release-version-verify.sh"

    def test_the_real_tree_passes_and_a_stale_version_or_a_git_error_fails(self) -> None:
        self.assert_ok(self.run_cmd([self.VERIFY]))
        self.assert_fails(self.run_cmd([self.VERIFY, "--previous-version", "1.4"]),
                          "previous version 1.4 appears outside allowlist")
        # A git grep error (exit > 1) fails the check instead of reading as zero hits.
        failing = self.base / "failing-git"
        failing.mkdir()
        (failing / "git").write_text('#!/bin/bash\necho "fatal: fake git error" >&2\nexit 128\n', encoding="utf-8")
        (failing / "git").chmod(0o755)
        self.assert_fails(self.run_cmd([self.VERIFY, "--previous-version", "0.0.0-not-present"],
                                       PATH=f"{failing}:{self.bin}:{SYSTEM_PATH}"),
                          "git grep for previous version 0.0.0-not-present failed (exit 128)")

    def test_a_bundle_must_carry_the_release_identity(self) -> None:
        bundle = self.base / "Test.app"
        (bundle / "Contents").mkdir(parents=True)
        info = {"CFBundleIdentifier": BUNDLE_ID, "CFBundleShortVersionString": VERSION, "NMHBuildID": f"{VERSION}+test",
                "LSMinimumSystemVersion": MIN_MACOS}
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        self.assert_ok(self.run_cmd([self.VERIFY, "--bundle", bundle]))
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({**info, "CFBundleIdentifier": "local.niko-music-hub.app"}))
        self.assert_fails(self.run_cmd([self.VERIFY, "--bundle", bundle]), "release identity violation")

    def test_the_changelog_needs_a_dated_section_for_the_version(self) -> None:
        tree = self.base / "tree"
        for rel in ("VERSION", "BUNDLE_ID", "Package.swift", "Package.resolved", "RELEASE_ARCHITECTURES", "CHANGELOG.md",
                    "LICENSE", "THIRD_PARTY_NOTICES.md", "script/release-version-verify.sh", "script/lib/app_lifecycle.sh"):
            (tree / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / rel, tree / rel)
        changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
        heading = re.compile(rf"^## {re.escape(VERSION)} - \d{{4}}-\d{{2}}-\d{{2}}$", re.M)
        self.assertTrue(heading.search(changelog))
        for label, text, needle in (
            ("undated", heading.sub(f"## {VERSION} - Unreleased", changelog, 1), "needs a dated"),
            ("also Unreleased", f"## {VERSION} - Unreleased\n\n{changelog}", f"still marks {VERSION} as Unreleased"),
        ):
            with self.subTest(label):
                (tree / "CHANGELOG.md").write_text(text, encoding="utf-8")
                self.assert_fails(self.run_cmd([tree / "script/release-version-verify.sh"]), needle)


class PublicTreeHygieneTests(SandboxTestCase):
    HYGIENE = ROOT / "script/public-tree-hygiene.sh"

    def tree(self, files: dict) -> Path:
        tree = self.base / "public-tree"
        (tree / "script").mkdir(parents=True)
        shutil.copy2(self.HYGIENE, tree / "script/public-tree-hygiene.sh")
        for rel, text in files.items():
            (tree / rel).parent.mkdir(parents=True, exist_ok=True)
            (tree / rel).write_text(text, encoding="utf-8")
        self.git(tree, "init", "-q")
        self.git(tree, "add", ".")
        self.git(tree, "commit", "-qm", "initial")
        return tree

    def test_the_real_tree_passes(self) -> None:
        self.assert_ok(self.run_cmd([self.HYGIENE]))

    def test_a_public_release_refuses_planted_secrets_home_paths_and_private_state(self) -> None:
        # The fake credentials are assembled at runtime, so this file never carries a credential-shaped string.
        fakes = ["AKIA" "FAKEFAKEFAKEFAKE", "sk-ant-" "api03-FakeFake_Fake-FakeFakeFakeFake",
                 "sk-proj-" "FakeFake_Fake-FakeFakeFakeFake", "github_pat_" "11FAKEFAKEFAKEFAKEFAKE_fakefake",
                 "sk_live_" "FakeFakeFakeFakeFakeFake", "-----BEGIN ENCRYPTED " "PRIVATE KEY-----"]
        tree = self.tree({"docs/uat.md": "local proof: /Users/private-user/Music/project.cpr\n",
                          ".planning/STATE.md": "private planning state\n",
                          "docs/notes.md": "notes\n" + "\n".join(fakes) + "\n"})
        result = self.run_cmd([tree / "script/public-tree-hygiene.sh", "--public-release"])
        self.assert_fails(result, ".planning/STATE.md: public source tree must not ship private planning or agent state",
                          "docs/uat.md:1: real home-directory path")
        for line in range(2, 2 + len(fakes)):
            self.assertIn(f"docs/notes.md:{line}: credential-shaped string", result.stderr)
        # A hit names file and line but never echoes the secret or the path: the report goes into the release log.
        for leaked in (*fakes, "/Users/private-user"):
            self.assertNotIn(leaked, result.stdout + result.stderr)

    def test_one_scan_names_every_file_whatever_its_name_or_content(self) -> None:
        key = "AKIA" "FAKEFAKEFAKEFAKE"
        tree = self.tree({"a b.txt": f"ok\n{key}\n", "co:lon.md": f"{key}\nok\n{key}\n", "-dash.txt": f"{key}\n",
                          "data.bin": f"\0\n{key}\0\n", "clean.txt": "ok\n"})
        script = tree / "script/public-tree-hygiene.sh"
        result = self.run_cmd([script])
        self.assert_fails(result)
        hits = sorted(line.strip().removesuffix(": credential-shaped string") for line in result.stderr.splitlines()[1:])
        self.assertEqual(hits, ["-dash.txt:1", "a b.txt:2", "co:lon.md:1", "co:lon.md:3", "data.bin:2"])
        for name in ("a b.txt", "co:lon.md", "-dash.txt", "data.bin"):
            (tree / name).write_text("ok\n", encoding="utf-8")
        self.assert_ok(self.run_cmd([script]))
        # A file that cannot be read is a failure, never a clean result.
        (tree / "clean.txt").chmod(0)
        self.assert_fails(self.run_cmd([script]), "scan for credential-shaped string failed", "clean.txt")

    def test_planning_state_is_refused_only_in_strict_mode_and_rg_is_required(self) -> None:
        tree = self.tree({".planning/notes.md": "plans\n"})
        self.assert_ok(self.run_cmd([tree / "script/public-tree-hygiene.sh"]))
        self.assert_fails(self.run_cmd([tree / "script/public-tree-hygiene.sh"], NMH_PUBLIC_TREE_STRICT_PLANNING=1),
                          ".planning/notes.md: public source tree must not ship private planning or agent state")
        no_rg = self.base / "no-rg-bin"
        no_rg.mkdir()
        for tool in ("bash", "dirname", "find", "sort"):
            (no_rg / tool).symlink_to(shutil.which(tool, path=SYSTEM_PATH))
        (no_rg / "git").symlink_to(self.bin / "git")
        self.assert_fails(self.run_cmd([self.HYGIENE], PATH=no_rg), "requires ripgrep (rg)")


# MARK: the gate queue


class GateSlotTests(SandboxTestCase):
    GATE = """#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/gate_slot.sh"
nmh_enter_gate_slot
echo "start $1" >>"$NMHT_CALLS"
for ((i = 0; i < $2 * 20; i++)); do sleep 0.05; done
echo "end $1" >>"$NMHT_CALLS"
exit "$3"
"""

    def setUp(self) -> None:
        super().setUp()
        shutil.copy2(ROOT / "script/lib/gate_slot.sh", self.base / "gate_slot.sh")
        self.gate = self.base / "gate.sh"
        self.gate.write_text(self.GATE, encoding="utf-8")
        self.gate.chmod(0o755)
        self.gate_env = self.env({"NMH_GATE_LOCK": self.base / "gate.lock"})

    def start(self, *args, **extra):
        process = subprocess.Popen([str(self.gate), *args], env={**self.gate_env, **extra}, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True)
        self.addCleanup(process.communicate)
        self.addCleanup(process.kill)
        return process

    def wait_for(self, line: str) -> None:
        deadline = time.monotonic() + 30
        while line not in self.log().splitlines():
            self.assertLess(time.monotonic(), deadline, f"no {line!r} in: {self.log()}")
            time.sleep(0.02)

    def test_a_second_gate_waits_and_each_keeps_its_own_exit_status(self) -> None:
        first = self.start("first", "1", "3")
        self.wait_for("start first")
        second = self.start("second", "0", "0")
        _, message = second.communicate(timeout=60)
        self.assertEqual((first.wait(60), second.returncode), (3, 0))
        self.assertEqual(self.log().splitlines(), ["start first", "end first", "start second", "end second"])
        self.assertRegex(message, r"waiting for another gate on this Mac: pid \d+ in ")

    def test_a_stopped_gate_frees_the_queue_and_off_skips_it(self) -> None:
        first = self.start("first", "20", "0")
        self.wait_for("start first")
        self.assertEqual(self.start("skipped", "0", "0", NMH_GATE_SLOT="off").wait(30), 0)
        first.terminate()
        self.assertNotEqual(first.wait(30), 0)
        self.assertEqual(self.start("second", "0", "0").wait(30), 0)
        self.assertIn("end second", self.log().splitlines())


# MARK: hermeticity and the checks no fixture can reach


class HermeticityTests(SandboxTestCase):
    def test_git_cannot_reach_a_remote_outside_the_sandbox(self) -> None:
        repo = self.base / "repo"
        repo.mkdir()
        self.git(repo, "init", "-q")
        self.git(repo, "remote", "add", "origin", "https://example.invalid/niko-music-hub.git")
        for args in (["-C", repo, "ls-remote", "--tags", "origin"], ["ls-remote", "https://example.invalid/x.git"],
                     ["-C", repo, "push", "origin", "HEAD"], ["clone", "ssh://example.invalid/x", self.base / "clone"]):
            with self.subTest(args=args[-2:]):
                result = self.run_cmd(["git", *args])
                self.assertEqual(result.returncode, 97, tail(result))
                self.assertIn("outside the sandbox", result.stderr)
        self.assertEqual(len(self.call_lines("git-refused ")), 4)
        # GIT_ALLOW_PROTOCOL=file stops even an unwrapped git before it connects.
        result = self.run_cmd([REAL_GIT, "ls-remote", "https://example.invalid/x.git"])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("transport 'https' not allowed", result.stderr)
        self.calls.write_text("", encoding="utf-8")

    def test_scripts_reach_git_gh_and_curl_only_through_path_and_carry_no_test_hooks(self) -> None:
        for path in sorted((ROOT / "script").rglob("*")):
            if path.is_file() and path.suffix in (".sh", ".py"):
                text = path.read_text(encoding="utf-8", errors="replace")
                self.assertIsNone(re.search(r"/(usr/bin|usr/local/bin|opt/homebrew/bin)/(git|gh|curl)\b", text), path)
                self.assertNotIn("NMHT_", text, path)
                self.assertNotIn("FIXTURE-ONLY", text, path)


class SourceContractTests(unittest.TestCase):
    """What no hermetic fixture can reach: real signing output, a locked console, the real Swift build."""

    def test_release_all_keeps_its_unreachable_checks(self) -> None:
        text = RELEASE_ALL.read_text(encoding="utf-8")
        for needle in (
            r"Runtime\ Version", "flags=.*runtime",  # both hardened-runtime spellings of codesign output
            '== "$name" ]] || die "checksum file does not name $name"',
            "! nmh_console_locked || die",  # /usr/sbin/ioreg is absolute, so no stub can lock the console
            'release_preflight "$ROOT" --allow-missing-tag',
        ):
            self.assertIn(needle, text)
        self.assertNotIn('release_preflight "$LIVE_ROOT"', text)
        preflight = shell_function(RELEASE_ALL, "release_preflight")
        self.assertIn("for tool in git rg swift xcrun codesign hdiutil plutil spctl ditto curl shasum lipo "
                      "/usr/libexec/PlistBuddy /usr/bin/python3; do", preflight)
        self.assertIn("import cryptography", preflight)
        for needle in ("command -v gh", "generate_appcast", ".build/artifacts"):
            self.assertNotIn(needle, preflight)
        timestamps = shell_function(RELEASE_ALL, "require_secure_timestamps")
        for needle in ("runtime", "TeamIdentifier=", "<key>"):
            self.assertIn(needle, timestamps)
        # `writer | grep -q` under pipefail can fail with SIGPIPE; it once turned an Accepted verdict into a failure.
        for name in ("notarize", "require_secure_timestamps", "require_expected_entitlements"):
            code = "\n".join(line for line in shell_function(RELEASE_ALL, name).splitlines() if not line.lstrip().startswith("#"))
            self.assertIsNone(re.search(r"\| *grep +-[a-zA-Z]*q", code), name)

    def test_app_lifecycle_keeps_the_real_build_and_privacy_strings(self) -> None:
        text = LIB.read_text(encoding="utf-8")
        for needle in (
            'swift build -c "$NMH_BUILD_CONFIGURATION" --product "$NMH_APP_NAME" --explicit-target-dependency-import-check error',
            'DEVELOPER_DIR="$DEVELOPER_DIR" swift "$@"', 'DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift "$@"',
            "nmh_running_dist_app_pids", "refusing to signal unrelated installed copies",
            # macOS asks for the microphone when previews play on an output device that also has inputs.
            "macOS asks because your sound output also has inputs", "Previews play either way.",
        ):
            self.assertIn(needle, text)
        for key in ("NSDocumentsFolderUsageDescription", "NSDesktopFolderUsageDescription", "NSDownloadsFolderUsageDescription",
                    "NSRemovableVolumesUsageDescription", "NSNetworkVolumesUsageDescription",
                    "NSAudioCaptureUsageDescription", "NSMicrophoneUsageDescription"):
            self.assertIn(f"<key>{key}</key>", text)

    def test_e2e_cleanup_never_touches_session_wide_launchctl_state(self) -> None:
        self.assertNotIn("launchctl", (ROOT / "script/e2e_user_smoke.sh").read_text(encoding="utf-8"))


# MARK: the parallel run


def run_one(class_name: str, method: str) -> tuple:
    """Runs one test in a worker process: its name and its failure reports."""
    result = unittest.TestResult()
    globals()[class_name](method).run(result)
    problems = [report for _, report in result.failures + result.errors]
    if not problems and (result.testsRun != 1 or result.skipped or not result.wasSuccessful()):
        problems = ["the test was skipped, did not run, or passed although it is expected to fail"]
    return f"{class_name}.{method}", problems


def run_all_in_parallel() -> int:
    started = time.monotonic()
    classes = [value for value in globals().values() if isinstance(value, type) and issubclass(value, unittest.TestCase)]
    tests = [(case.__name__, method) for case in classes for method in unittest.defaultTestLoader.getTestCaseNames(case)]
    failed = 0
    # Processes, not threads: a child of one test must not inherit another test's open files.
    with concurrent.futures.ProcessPoolExecutor(max_workers=min(16, os.cpu_count() or 1)) as pool:
        for future in concurrent.futures.as_completed([pool.submit(run_one, *test) for test in tests]):
            name, problems = future.result()
            failed += bool(problems)
            for problem in problems:
                print(f"{'=' * 70}\nFAIL: {name}\n{'-' * 70}\n{problem}", file=sys.stderr)
    print(f"Ran {len(tests)} tests in {time.monotonic() - started:.1f}s")
    print(f"FAILED ({failed} tests)" if failed or not tests else "OK")
    return 1 if failed or not tests else 0


if __name__ == "__main__":
    if len(sys.argv) > 1:
        unittest.main()
    sys.exit(run_all_in_parallel())
