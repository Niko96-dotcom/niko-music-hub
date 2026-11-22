#!/usr/bin/env python3
"""Behavioral pipeline provenance tests: the actual release-all.sh in a fixture.

Runs script/release-all.sh against a disposable fixture Git repository with
stubbed side effects. Proves:

- The pinned exact commit executes from a detached worktree; concurrent live
  mutations (VERSION, HEAD, untracked files, the scripts themselves) cannot
  enter the gates, the build or the release metadata.
- Public mode refuses the Sparkle public-key overrides and the test hook before
  anything is built or published, and missing credentials fail closed with the
  pinned worktree cleaned up.
- A public dry run goes through signing, notarization, the DMG and feed steps
  with stubbed tools and never publishes.

Hermetic, local-only safe: fake Developer ID names, no network, no keychain,
no signing/notary/publication. A stubbed gh marks any call.

Run:
  python3 -m unittest discover -s Tests -p 'test_release_pipeline_provenance.py'
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import pathlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]

REAL_VERSION = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
REAL_BUNDLE_ID = (ROOT / "BUNDLE_ID").read_text(encoding="utf-8").strip()
REAL_SNAPSHOT_KEY = (ROOT / "SPARKLE_PUBLIC_ED_KEY").read_text(encoding="utf-8").strip()
ALT_KEY = base64.b64encode(bytes(32)).decode("ascii")

TEST_IDENTITY = "Developer ID Application: Release Test (TEAM)"


def clean_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in (
        "NMH_DEVELOPER_ID_APPLICATION",
        "NMH_NOTARY_PROFILE",
        "NMH_RELEASE_UAT_EVIDENCE",
        "NMH_VERSION_FILE",
        "NMH_BUNDLE_ID_FILE",
        "NMH_PACKAGE_FILE",
        "NMH_RELEASE_ARCHITECTURES_FILE",
        "NMH_SPARKLE_PUBLIC_ED_KEY",
        "NMH_SPARKLE_PUBLIC_ED_KEY_FILE",
        "NMH_BUNDLE_ID",
        "NMH_APP_NAME",
        "NMH_MARKETING_VERSION",
        "NMH_BUILD_VERSION",
        "NMH_SOURCE_COMMIT",
        "NMH_BUILD_ID",
        "NMH_BUILD_CONFIGURATION",
        "NMH_MIN_SYSTEM_VERSION",
        "NMH_DIST_DIR",
        "NMH_RELEASE_TEST_MODE",
    ):
        env.pop(key, None)
    return env


def run_cmd(args: list[str], env_extra: dict[str, str] | None = None):
    env = clean_env()
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env
    )


def sha_file(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def git(repo: pathlib.Path, *args: str) -> str:
    result = run_cmd(["git", "-C", str(repo)] + list(args))
    assert result.returncode == 0, f"git {args} failed: {result.stderr}"
    return result.stdout.strip()


class PipelineOrchestrationTests(unittest.TestCase):
    """Behavioral orchestration: run the actual release-all.sh in a fixture.

    Each fixture is a disposable tiny Git repo containing the actual current
    release scripts (byte-identical copies of the real tree for release-all;
    app_lifecycle starts with the real bytes) plus fixture-only stubs for heavy
    stages (ci/e2e/release/tsan), feed tooling, PATH doubles for
    network/signing/bundle tools, and a committed fixture-only
    app_lifecycle build stub. The stub keeps the real source-time checks
    (NMH_ROOT_DIR derived from BASH_SOURCE, dist beneath <pinned>/dist) and the
    real update-key resolver, and only fakes the heavy Swift compile/sign.
    All other stubs live solely in fixture PATH/scripts (temp dirs, never in
    the production tree) and the tests assert real signing/network are never
    touched.
    """

    def assert_no_production_stubs(self) -> None:
        for rel in ("script/ci.sh", "script/e2e_user_smoke.sh", "script/release-all.sh",
                    "script/lib/app_lifecycle.sh"):
            text = (ROOT / rel).read_text(encoding="utf-8", errors="replace")
            self.assertNotIn("NMH_ORCH_", text, msg=f"production {rel} must not contain test-only stubs")
            self.assertNotIn("FIXTURE-ONLY BUILD STUB", text, msg=f"production {rel} must not contain fixture build stub")

    def assert_actual_scripts_copied(self, fixture: pathlib.Path) -> None:
        # app_lifecycle.sh carries the release constants; the fixture only appends its build stub.
        real_lifecycle = (ROOT / "script/lib/app_lifecycle.sh").read_bytes()
        self.assertTrue((fixture / "script/lib/app_lifecycle.sh").read_bytes().startswith(real_lifecycle),
                        msg="fixture script/lib/app_lifecycle.sh must start with the actual current library")
        for rel in ("script/release-all.sh",):
            real = ROOT / rel
            copied = fixture / rel
            self.assertTrue(copied.is_file(), msg=f"fixture missing {rel}")
            self.assertEqual(
                hashlib.sha256(real.read_bytes()).hexdigest(),
                hashlib.sha256(copied.read_bytes()).hexdigest(),
                msg=f"fixture {rel} must be byte-identical to actual current script",
            )

    def build_fixture(self, base: pathlib.Path) -> dict:
        """Create tiny git fixture with actual scripts + fixture-only stubs."""
        self.assert_no_production_stubs()
        fixture = base.resolve() / "orch-fixture"
        fixture.mkdir(parents=True)
        run_cmd(["git", "-C", str(fixture), "init", "-q"])
        run_cmd(["git", "-C", str(fixture), "config", "user.name", "Orch Test"])
        run_cmd(["git", "-C", str(fixture), "config", "user.email", "orch-test@example.invalid"])
        # Actual current release scripts + canonical files (copied, never invented).
        # .gitignore is genuine production hygiene: it keeps private dist/ and
        # .build/ untracked so public preflight/clean checks stay green.
        real_files = [
            ".gitignore",
            "VERSION",
            "BUNDLE_ID",
            "RELEASE_ARCHITECTURES",
            "Package.swift",
            "SPARKLE_PUBLIC_ED_KEY",
            "CHANGELOG.md",
            "Package.resolved",
            "THIRD_PARTY_NOTICES.md",
            "LICENSE",
            "script/release-all.sh",
            "script/release-version-verify.sh",
            "script/public-tree-hygiene.sh",
            "script/lib/app_lifecycle.sh",
        ]
        for rel in real_files:
            src = ROOT / rel
            self.assertTrue(src.is_file(), msg=f"real tree missing {rel}")
            dst = fixture / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(str(src), str(dst))
        # Make scripts executable (copied mode may lose +x on some filesystems).
        for rel in [
            "script/release-all.sh",
            "script/release-version-verify.sh",
            "script/public-tree-hygiene.sh",
        ]:
            (fixture / rel).chmod(0o755)
        # Fixture-only gate stubs (committed only inside fixture, never production).
        (fixture / "script" / "ci.sh").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'snap_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"\n'
            '# Materialize the pinned .build tool from the tracked normal-path stub\n'
            '# source only during the stub gate. The .build output itself stays\n'
            '# untracked/ignored (genuine .gitignore) so real public-tree hygiene\n'
            '# (git ls-files) never sees build output. Do not weaken real hygiene.\n'
            'stub_src="$snap_root/script/fixture-generate-appcast-stub.sh"\n'
            'dst="$snap_root/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"\n'
            'if [[ -f "$stub_src" && ! -x "$dst" ]]; then\n'
            '  mkdir -p "$(dirname "$dst")"\n'
            '  cp "$stub_src" "$dst"\n'
            '  chmod +x "$dst"\n'
            'fi\n'
            'echo "gate-ci snapshot_root=$snap_root" >>"${NMH_ORCH_GATE_LOG:?}"\n'
            'git -C "$snap_root" rev-parse HEAD >>"${NMH_ORCH_GATE_LOG:?}"\n'
            'cat "$snap_root/VERSION" >>"${NMH_ORCH_GATE_LOG:?}"\n'
            'if [[ -n "${NMH_ORCH_FAIL_GATE:-}" ]]; then echo "gate-ci failing on request" >&2; exit 1; fi\n'
            'mode="${NMH_ORCH_MUTATE_MODE:-none}"\n'
            'if [[ "$mode" == "live-version-and-head" ]]; then\n'
            '  printf \'0.0.0-evil\\n\' >"${NMH_ORCH_LIVE_ROOT:?}/VERSION"\n'
            '  printf \'evil\\n\' >"${NMH_ORCH_LIVE_ROOT}/untracked-evil.txt"\n'
            '  git -C "$NMH_ORCH_LIVE_ROOT" commit --allow-empty -qm "evil head move"\n'
            '  printf \'# evil concurrent orchestrator mutation\\n\' >>"${NMH_ORCH_LIVE_ROOT}/script/release-all.sh"\n'
            '  printf \'# evil concurrent lifecycle mutation\\n\' >>"${NMH_ORCH_LIVE_ROOT}/script/lib/app_lifecycle.sh"\n'
            'fi\n'
            'exit 0\n',
            encoding="utf-8",
        )
        for name in ("e2e_user_smoke.sh",):
            (fixture / "script" / name).write_text(
                '#!/usr/bin/env bash\nset -euo pipefail\n'
                'snap_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"\n'
                f'echo "gate-{name} snapshot_root=$snap_root" >>"${{NMH_ORCH_GATE_LOG:?}}"\n'
                'exit 0\n',
                encoding="utf-8",
            )
        for name in ("ci.sh", "e2e_user_smoke.sh"):
            (fixture / "script" / name).chmod(0o755)
        # Fixture-only feed validator stub (test-mode bundle lacks SU keys;
        # real validator is proven by Tests/test_release_scripts.sh feed cases).
        (fixture / "script" / "validate-update-feed.py").write_text(
            '#!/usr/bin/env python3\nimport os, sys, pathlib\n'
            'log = pathlib.Path(os.environ.get("NMH_ORCH_GATE_LOG", "/tmp/nonexistent-orch-gate.log"))\n'
            'try:\n'
            '  log.parent.mkdir(parents=True, exist_ok=True)\n'
            '  log.open("a").write(f"validate-update-feed-stub argv={sys.argv[1:]}\\n")\n'
            'except Exception:\n'
            '  pass\n'
            'print("update feed validated (fixture stub)")\n',
            encoding="utf-8",
        )
        (fixture / "script" / "validate-update-feed.py").chmod(0o755)
        # Fixture-only generate_appcast stub source in the normal tracked test path
        # (script/, never .build/). The pinned snapshot .build copy is materialized
        # only during the stub gate above, so genuine .gitignore keeps it untracked
        # and real public-tree hygiene (git ls-files) stays green.
        (fixture / "script" / "fixture-generate-appcast-stub.sh").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "generate_appcast $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'out=""\nprev=""\nfor arg in "$@"; do\n'
            '  if [[ "$prev" == "-o" ]]; then out="$arg"; fi\n'
            '  prev="$arg"\n'
            'done\n'
            '[[ -n "$out" ]] || { echo "generate_appcast stub: missing -o" >&2; exit 1; }\n'
            'mkdir -p "$(dirname "$out")"\n'
            'printf \'<rss version="2.0"><channel><title>Fixture</title></channel></rss>\\n\' >"$out"\n',
            encoding="utf-8",
        )
        (fixture / "script" / "fixture-generate-appcast-stub.sh").chmod(0o755)
        # Fixture-only app_lifecycle build stub (committed only inside fixture,
        # never production): the real file prefix above already ran its
        # source-time checks (NMH_ROOT_DIR from BASH_SOURCE, NMH_DIST_DIR
        # beneath <snapshot>/dist, bundle-id). Only the heavy Swift
        # compile/sign is faked so the production non-TEST_MODE branch can run
        # hermetically; it still writes the private snapshot dist with pinned
        # metadata and logs the actual sourced snapshot root/dist for
        # assertions. No new public escape hook is introduced.
        with (fixture / "script" / "lib" / "app_lifecycle.sh").open("a", encoding="utf-8") as handle:
            handle.write(
                '\n# FIXTURE-ONLY BUILD STUB (never in production).\n'
                '# Real lifecycle checks above have already run; reaching here proves\n'
                '# NMH_DIST_DIR is beneath the pinned snapshot dist.\n'
                'if [[ -n "${NMH_ORCH_ALT_RESOLVED_KEY:-}" ]]; then\n'
                '  nmh_sparkle_public_ed_key() { printf \'%s\\n\' "$NMH_ORCH_ALT_RESOLVED_KEY"; }\n'
                'fi\n'
                'nmh_build_bundle() {\n'
                '  /usr/bin/shasum -a 256 "${BASH_SOURCE[0]}" >>"${NMH_ORCH_GATE_LOG:?}.lifecycle-sha"\n'
                '  echo "fixture-build snapshot_root=$NMH_ROOT_DIR dist=$NMH_DIST_DIR source=${BASH_SOURCE[0]}" >>"${NMH_ORCH_GATE_LOG:?}"\n'
                '  case "$NMH_DIST_DIR" in\n'
                '    "$NMH_ROOT_DIR"/dist/*) ;;\n'
                '    *) echo "fixture-build: dist not beneath snapshot dist: $NMH_DIST_DIR not under $NMH_ROOT_DIR/dist" >&2; return 1 ;;\n'
                '  esac\n'
                '  case "$NMH_ROOT_DIR" in\n'
                '    *pinned-source*) ;;\n'
                '    *) echo "fixture-build: root is not the pinned snapshot: $NMH_ROOT_DIR" >&2; return 1 ;;\n'
                '  esac\n'
                '  nmh_resolve_update_configuration || return 1\n'
                '  local app="$NMH_DIST_DIR/$NMH_APP_NAME.app"\n'
                '  rm -rf "$app"\n'
                '  mkdir -p "$app/Contents/MacOS"\n'
                '  printf \'#!/usr/bin/env bash\\necho NikoMusicHub %s\\n\' "$NMH_BUILD_ID" >"$app/Contents/MacOS/$NMH_APP_NAME"\n'
                '  chmod +x "$app/Contents/MacOS/$NMH_APP_NAME"\n'
                '  cat >"$app/Contents/Info.plist" <<PLIST\n'
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
                '<plist version="1.0"><dict>\n'
                '  <key>CFBundleExecutable</key><string>NikoMusicHub</string>\n'
                '  <key>CFBundleIdentifier</key><string>$NMH_BUNDLE_ID</string>\n'
                '  <key>CFBundleName</key><string>Niko Music Hub</string>\n'
                '  <key>CFBundlePackageType</key><string>APPL</string>\n'
                '  <key>CFBundleShortVersionString</key><string>$NMH_MARKETING_VERSION</string>\n'
                '  <key>CFBundleVersion</key><string>$NMH_BUILD_VERSION</string>\n'
                '  <key>NMHBuildID</key><string>$NMH_BUILD_ID</string>\n'
                '  <key>NMHBuildConfiguration</key><string>$NMH_BUILD_CONFIGURATION</string>\n'
                '  <key>NMHSourceCommit</key><string>$NMH_SOURCE_COMMIT</string>\n'
                '  <key>LSMinimumSystemVersion</key><string>$NMH_MIN_SYSTEM_VERSION</string>\n'
                '$NMH_SPARKLE_PLIST_FRAGMENT\n'
                '</dict></plist>\n'
                'PLIST\n'
                '}\n'
            )
        run_cmd(["git", "-C", str(fixture), "add", "."])
        run_cmd(["git", "-C", str(fixture), "commit", "-qm", "fixture pinned"])
        # Second commit so build-number (rev-list count) is 2; live-feed stub returns 1.
        run_cmd(["git", "-C", str(fixture), "commit", "-q", "--allow-empty", "-m", "fixture second"])
        pinned = git(fixture, "rev-parse", "HEAD")
        # Bare origin so preflight ls-remote succeeds; dry-run allows missing tag.
        origin = base / "orch-origin.git"
        run_cmd(["git", "init", "-q", "--bare", str(origin)])
        run_cmd(["git", "-C", str(fixture), "remote", "add", "origin", str(origin)])
        self.assert_actual_scripts_copied(fixture)
        return {"fixture": fixture, "pinned": pinned, "origin": origin}

    def make_stub_bin(self, base: pathlib.Path) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path, pathlib.Path]:
        stub_bin = base / "stub-bin"
        stub_bin.mkdir(parents=True, exist_ok=True)
        gate_log = base / "gate.log"
        tool_log = base / "tool.log"
        gh_marker = base / "gh-was-called"
        gate_log.write_text("", encoding="utf-8")
        tool_log.write_text("", encoding="utf-8")
        (stub_bin / "hdiutil").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "hdiutil $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'if [[ "${1:-}" == "create" ]]; then\n'
            '  dmg="${@: -1}"\nmkdir -p "$(dirname "$dmg")"\n'
            '  printf \'fixture-dmg-bytes\' >"$dmg"\n  exit 0\nfi\n'
            'if [[ "${1:-}" == "attach" ]]; then\n'
            '  artifact="${2:-}"\n  mountpoint=""\n  prev=""\n'
            '  for arg in "$@"; do if [[ "$prev" == "-mountpoint" ]]; then mountpoint="$arg"; fi; prev="$arg"; done\n'
            '  [[ -n "$mountpoint" && -n "$artifact" ]] || { echo "hdiutil stub: missing mountpoint/artifact" >&2; exit 1; }\n'
            '  mkdir -p "$mountpoint"\n'
            '  dmg_dir="$(cd "$(dirname "$artifact")" && pwd)"\n'
            '  app="$dmg_dir/build/NikoMusicHub.app"\n'
            '  [[ -d "$app" ]] || { echo "hdiutil stub: built app missing at $app" >&2; exit 1; }\n'
            '  rm -rf "$mountpoint/NikoMusicHub.app"\n  cp -R "$app" "$mountpoint/NikoMusicHub.app"\n  exit 0\nfi\n'
            'if [[ "${1:-}" == "detach" ]]; then exit 0; fi\n'
            'echo "hdiutil stub: unhandled $*" >&2; exit 1\n',
            encoding="utf-8",
        )
        (stub_bin / "lipo").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "lipo $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'if [[ "${1:-}" == "-archs" ]]; then printf \'arm64\\n\'; exit 0; fi\n'
            'exit 0\n',
            encoding="utf-8",
        )
        (stub_bin / "codesign").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "codesign $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'if [[ "$*" == *"--entitlements"* ]]; then\n'
            '  target="${@: -1}"\n'
            '  if [[ "$target" == *"/NikoMusicHub.app" ]]; then\n'
            '    cat <<\'PLIST\'\n<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            '<plist version="1.0"><dict>\n<key>com.apple.security.device.audio-input</key>\n<true/>\n</dict></plist>\nPLIST\n'
            '    exit 0\n  else\n    printf \'\'; exit 0\n  fi\nfi\n'
            'if [[ "$*" == *"-dvv"* || "$*" == *"-dv"* ]]; then\n'
            '  cat <<\'SIG\'\nExecutable=/fixture/NikoMusicHub\nIdentifier=com.niko96.NikoMusicHub\n'
            'Format=app bundle with Mach-O thin (arm64)\nCodeDirectory v=20400 size=12345 flags=0x10000(runtime) hashes=abc\n'
            'Authority=Developer ID Application: Release Test (TEAM)\nTimestamp=2026-07-13T12:00:00Z\nTeamIdentifier=TEAM\nRuntime Version=14.2.0\nSIG\n'
            '  exit 0\nfi\n'
            'exit 0\n',
            encoding="utf-8",
        )
        (stub_bin / "xcrun").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "xcrun $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'if [[ "${1:-}" == "--find" ]]; then printf \'/tmp/fixture-%s\\n\' "${2:-tool}"; exit 0; fi\n'
            'if [[ "$*" == *"notarytool history"* ]]; then exit 0; fi\n'
            'if [[ "$*" == *"notarytool submit"* ]]; then\n'
            '  for i in 1 2 3 4 5; do echo "  progress line $i"; done\n'
            '  echo "  id: 00000000-0000-0000-0000-000000000000"\n  echo "  status: Accepted"\n  exit 0\nfi\n'
            'if [[ "$*" == *"notarytool log"* ]]; then printf \'{"status":"Accepted"}\\n\'; exit 0; fi\n'
            'if [[ "$*" == *"stapler"* ]]; then exit 0; fi\n'
            'exit 0\n',
            encoding="utf-8",
        )
        (stub_bin / "spctl").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "spctl $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'exit 0\n',
            encoding="utf-8",
        )
        (stub_bin / "curl").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "curl $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'if [[ "$*" == *"--write-out"* ]]; then printf \'403\'; exit 0; fi\n'
            'cat <<\'FEED\'\n<?xml version="1.0" standalone="yes"?>'
            '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">\n'
            '<channel><title>NikoMusicHub</title>\n'
            '<item><title>0.0.1</title><sparkle:version>1</sparkle:version>'
            '<sparkle:shortVersionString>0.0.1</sparkle:shortVersionString></item>\n'
            '</channel></rss>\nFEED\n',
            encoding="utf-8",
        )
        (stub_bin / "swift").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "swift $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'if [[ "$*" == *"--version"* ]]; then echo "Swift version 6.99.0"; exit 0; fi\n'
            'exit 0\n',
            encoding="utf-8",
        )
        (stub_bin / "gh").write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\n'
            'echo "gh $*" >>"${NMH_ORCH_TOOL_LOG:?}"\n'
            'if [[ -n "${NMH_ORCH_GH_MARKER:-}" ]]; then touch "$NMH_ORCH_GH_MARKER"; fi\n'
            'if [[ "${1:-} ${2:-}" == "release create" ]]; then touch "${NMH_ORCH_GH_MARKER:?}.release-create"; fi\n'
            'exit 0\n',
            encoding="utf-8",
        )
        for name in ("hdiutil", "lipo", "codesign", "xcrun", "spctl", "curl", "swift", "gh"):
            (stub_bin / name).chmod(0o755)
        return stub_bin, gate_log, tool_log, gh_marker

    def orch_env(self, stub_bin: pathlib.Path, gate_log: pathlib.Path, tool_log: pathlib.Path,
                 gh_marker: pathlib.Path, fixture: pathlib.Path, extra: dict | None = None) -> dict:
        env = clean_env()
        env["PATH"] = f"{stub_bin}{os.pathsep}{env.get('PATH', '/usr/bin:/bin')}"
        # Production branch is invoked: NMH_RELEASE_TEST_MODE is never set here
        # (public mode refuses it; local-only production uses the fixture
        # lifecycle stub below, not the TEST_MODE shortcut).
        env.pop("NMH_RELEASE_TEST_MODE", None)
        env["NMH_RELEASE_DIR"] = str(fixture / "dist" / "release")
        env["NMH_ORCH_GATE_LOG"] = str(gate_log)
        env["NMH_ORCH_TOOL_LOG"] = str(tool_log)
        env["NMH_ORCH_GH_MARKER"] = str(gh_marker)
        env["NMH_ORCH_LIVE_ROOT"] = str(fixture)
        env["NMH_ORCH_MUTATE_MODE"] = "none"
        if extra:
            env.update(extra)
        # Never leak real signing/network credentials into orchestration.
        for key in ("NMH_DEVELOPER_ID_APPLICATION", "NMH_NOTARY_PROFILE", "NMH_RELEASE_UAT_EVIDENCE",
                    "NMH_UPDATE_FEED_URL", "NMH_SPARKLE_PRIVATE_KEY_FILE",
                    "NMH_SPARKLE_PUBLIC_ED_KEY", "NMH_SPARKLE_PUBLIC_ED_KEY_FILE"):
            if extra is None or key not in (extra or {}):
                env.pop(key, None)
        return env

    def test_orchestration_localonly_pinned_ignores_live_mutation(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            base = pathlib.Path(raw)
            built = self.build_fixture(base)
            fixture, pinned = built["fixture"], built["pinned"]
            stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
            short = git(fixture, "rev-parse", "--short=12", "HEAD")
            build_id = f"{REAL_VERSION}+{short}"
            env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture,
                                extra={"NMH_ORCH_MUTATE_MODE": "live-version-and-head"})
            result = subprocess.run(
                ["bash", str(fixture / "script" / "release-all.sh"), "--local-only"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env, timeout=180,
            )
            self.assertEqual(result.returncode, 0, msg=f"stdout={result.stdout[-4000:]}\nstderr={result.stderr[-4000:]}")
            # Production branch ran: TEST_MODE was never set, so the stub bundle
            # shortcut was not taken; the fixture lifecycle build stub ran instead.
            self.assertNotIn("NMH_RELEASE_TEST_MODE", str(env))
            # Live was mutated after snapshot/gate start (VERSION/HEAD/source).
            self.assertEqual((fixture / "VERSION").read_text(encoding="utf-8").strip(), "0.0.0-evil")
            self.assertTrue((fixture / "untracked-evil.txt").is_file())
            self.assertNotEqual(git(fixture, "rev-parse", "HEAD"), pinned)
            self.assertIn("evil concurrent lifecycle mutation", (fixture / "script" / "lib" / "app_lifecycle.sh").read_text(encoding="utf-8"))
            # Gates ran from the pinned snapshot, not live.
            gate_text = gate_log.read_text(encoding="utf-8")
            self.assertIn("gate-ci snapshot_root=", gate_text)
            self.assertIn("pinned-source", gate_text)
            for line in gate_text.splitlines():
                if line.startswith("gate-ci snapshot_root="):
                    snap = line.split("=", 1)[1].strip()
                    self.assertIn("pinned-source", snap)
                    self.assertNotEqual(snap, str(fixture))
            # Real lifecycle checks ran against the pinned root/output: the
            # fixture build stub sources the actual pinned pipeline (same
            # release-all/env/snapshot bytes) and enforces dist beneath
            # <snapshot>/dist from the snapshot root.
            self.assertIn("fixture-build snapshot_root=", gate_text)
            for line in gate_text.splitlines():
                if line.startswith("fixture-build snapshot_root="):
                    self.assertIn("pinned-source", line)
                    self.assertIn("dist=", line)
                    self.assertIn("pinned-source/dist/release-build", line)
                    self.assertNotIn("0.0.0-evil", line)
            # Snapshot lifecycle source is pinned: live evil did not enter it.
            # The snapshot path is the gate-ci root (pinned-source).
            snap_roots = [l.split("=", 1)[1].strip() for l in gate_text.splitlines() if l.startswith("gate-ci snapshot_root=")]
            self.assertTrue(snap_roots)
            snap_lifecycle = pathlib.Path(snap_roots[0]) / "script" / "lib" / "app_lifecycle.sh"
            # Cleanup intentionally removes the snapshot before return. Compare
            # the digest captured while its build function was actually running.
            self.assertFalse(snap_lifecycle.exists())
            observed_lifecycle_sha = pathlib.Path(str(gate_log) + ".lifecycle-sha").read_text().split()[0]
            pinned_lifecycle = subprocess.check_output([
                "git", "-C", str(fixture), "show", f"{pinned}:script/lib/app_lifecycle.sh"
            ])
            self.assertEqual(observed_lifecycle_sha, hashlib.sha256(pinned_lifecycle).hexdigest())
            self.assertNotIn(b"evil concurrent lifecycle mutation", pinned_lifecycle)
            self.assertIn(b"output directory must stay beneath", pinned_lifecycle)
            # Build/metadata/validators used pinned bytes, not live evil.
            release_dir = fixture / "dist" / "release"
            release_log = (release_dir / "release.log").read_text(encoding="utf-8")
            self.assertIn(f"version={REAL_VERSION}\n", release_log)
            self.assertIn(f"commit={pinned}\n", release_log)
            self.assertIn(f"build_id={build_id}\n", release_log)
            self.assertNotIn("0.0.0-evil", release_log)
            self.assertEqual(len(list(release_dir.glob(f"NikoMusicHub-{REAL_VERSION}+{short}.LOCAL-ONLY-UNSIGNED.dmg"))), 1)
            # No live .build entered the artifact path; bundle came from the
            # pinned snapshot dist via the production branch (staged into
            # RELEASE_DIR/build), never the TEST_MODE shortcut.
            self.assertFalse((fixture / ".build" / "NikoMusicHub").exists())
            # Never touched real signing/network: local-only must not call them.
            tool_text = tool_log.read_text(encoding="utf-8")
            self.assertIn("hdiutil create", tool_text)
            self.assertIn("lipo -archs", tool_text)
            self.assertNotIn("codesign --force --timestamp --identifier", tool_text)
            self.assertNotIn("\n gh ", "\n " + tool_text)
            self.assertFalse(gh_marker.exists())
            # Local-only publishes nothing.
            self.assertFalse(any(p.suffix == ".dmg" and "hosted" in p.name for p in release_dir.rglob("*")))

    def test_orchestration_public_dry_run_signs_notarizes_and_never_publishes(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            base = pathlib.Path(raw)
            built = self.build_fixture(base)
            fixture, pinned = built["fixture"], built["pinned"]
            stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
            env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture, extra={
                "NMH_DEVELOPER_ID_APPLICATION": TEST_IDENTITY,
                "NMH_NOTARY_PROFILE": "orch-test-profile",
            })
            result = subprocess.run(
                ["bash", str(fixture / "script" / "release-all.sh"), "--public", "--dry-run-publish"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env, timeout=240,
            )
            self.assertEqual(result.returncode, 0, msg=f"stdout={result.stdout[-5000:]}\nstderr={result.stderr[-5000:]}")
            self.assertIn("not created yet; rehearsal", result.stdout + result.stderr)
            # Production branch ran without the TEST_MODE shortcut.
            self.assertNotIn("NMH_RELEASE_TEST_MODE", str(env))
            gate_text = gate_log.read_text(encoding="utf-8")
            self.assertIn("fixture-build snapshot_root=", gate_text)
            self.assertIn("pinned-source/dist/release-build", gate_text)
            release_dir = fixture / "dist" / "release"
            self.assertIn(f"commit={pinned}\n", (release_dir / "release.log").read_text(encoding="utf-8"))
            self.assertTrue((release_dir / f"NikoMusicHub-{REAL_VERSION}.dmg").is_file())
            self.assertTrue((release_dir / "appcast.xml").is_file())
            # Stubs prove pinned execution; dry-run never publishes.
            self.assertFalse(gh_marker.exists())
            tool_text = tool_log.read_text(encoding="utf-8")
            self.assertIn("curl", tool_text)
            self.assertIn("codesign", tool_text)
            self.assertIn(TEST_IDENTITY, tool_text)

    def test_orchestration_public_key_override_rejects_before_publication(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            base = pathlib.Path(raw)
            built = self.build_fixture(base)
            fixture = built["fixture"]
            stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
            for key, needle in (
                ({"NMH_SPARKLE_PUBLIC_ED_KEY": ALT_KEY}, "NMH_SPARKLE_PUBLIC_ED_KEY"),
                ({"NMH_SPARKLE_PUBLIC_ED_KEY_FILE": "/tmp/alt-key"}, "NMH_SPARKLE_PUBLIC_ED_KEY_FILE"),
                ({"NMH_RELEASE_TEST_MODE": "1"}, "NMH_RELEASE_TEST_MODE"),
                ({"NMH_VERSION_FILE": "/tmp/evil-VERSION"}, "NMH_VERSION_FILE"),
                ({"NMH_BUNDLE_ID_FILE": "/tmp/evil-BUNDLE_ID"}, "NMH_BUNDLE_ID_FILE"),
            ):
                extra = {
                    "NMH_DEVELOPER_ID_APPLICATION": TEST_IDENTITY,
                    "NMH_NOTARY_PROFILE": "orch-test-profile",
                }
                extra.update(key)
                env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture, extra=extra)
                result = subprocess.run(
                    ["bash", str(fixture / "script" / "release-all.sh"), "--public", "--dry-run-publish"],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env, timeout=120,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(needle, result.stderr)
                self.assertFalse(gh_marker.exists())
                release_dir = fixture / "dist" / "release"
                # Rejected before artifact publication: no DMG was published.
                if release_dir.exists():
                    self.assertEqual(list(release_dir.glob("*.dmg")), [])

    def test_orchestration_missing_credentials_fails_closed_with_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            base = pathlib.Path(raw)
            built = self.build_fixture(base)
            fixture = built["fixture"]
            stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
            env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture, extra={})
            result = subprocess.run(
                ["bash", str(fixture / "script" / "release-all.sh"), "--public", "--dry-run-publish"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env, timeout=120,
            )
            # Capture stdout/stderr for coordinator diagnosis of actual bash/PATH/env;
            # do not guess the fatal-expansion status (minimal /bin/bash repro is 127).
            self.assertNotEqual(
                result.returncode,
                0,
                msg=f"stdout={result.stdout[-4000:]}\nstderr={result.stderr[-4000:]}",
            )
            self.assertIn(
                "NMH_DEVELOPER_ID_APPLICATION",
                result.stderr,
                msg=f"stdout={result.stdout[-4000:]}\nstderr={result.stderr[-4000:]}",
            )
            self.assertFalse(gh_marker.exists())
            # Bounded cleanup even on failure: no pinned worktree is left behind.
            parent = fixture / "dist"
            leftovers = list(parent.glob("*.provenance-*")) + list(parent.glob("*pinned-source*"))
            self.assertNotIn("pinned-source", git(fixture, "worktree", "list"))
            self.assertEqual(leftovers, [])


    def public_extra(self, more: dict | None = None) -> dict:
        extra = {"NMH_DEVELOPER_ID_APPLICATION": TEST_IDENTITY, "NMH_NOTARY_PROFILE": "orch-test-profile"}
        extra.update(more or {})
        return extra

    def run_release(self, fixture: pathlib.Path, env: dict, *args: str, timeout: int = 240):
        return subprocess.run(
            ["bash", str(fixture / "script" / "release-all.sh"), *args],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env, timeout=timeout,
        )

    def assert_no_pinned_worktree(self, fixture: pathlib.Path) -> None:
        self.assertNotIn("pinned-source", git(fixture, "worktree", "list"))
        self.assertEqual(list((fixture / "dist").glob("*pinned-source*")), [])

    def test_orchestration_localonly_keeps_source_and_key_overrides(self) -> None:
        # Old test_source_override_rejection_preserves_local_use: the overrides public refuses stay usable locally.
        with tempfile.TemporaryDirectory() as raw:
            base = pathlib.Path(raw)
            built = self.build_fixture(base)
            fixture = built["fixture"]
            stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
            version_file = base / "override-VERSION"
            bundle_file = base / "override-BUNDLE_ID"
            version_file.write_text(f"{REAL_VERSION}\n", encoding="utf-8")
            bundle_file.write_text(f"{REAL_BUNDLE_ID}\n", encoding="utf-8")
            env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture, extra={
                "NMH_VERSION_FILE": str(version_file),
                "NMH_BUNDLE_ID_FILE": str(bundle_file),
                "NMH_SPARKLE_PUBLIC_ED_KEY": ALT_KEY,
            })
            result = self.run_release(fixture, env, "--local-only")
            self.assertEqual(result.returncode, 0, msg=f"stdout={result.stdout[-4000:]}\nstderr={result.stderr[-4000:]}")
            self.assertFalse(gh_marker.exists())
            self.assert_no_pinned_worktree(fixture)

    def test_orchestration_public_resolved_key_mismatch_refuses_before_publication(self) -> None:
        # Old test_public_key_override_rejects_before_publication (continuity half): a resolver that yields
        # another key than the pinned commit's SPARKLE_PUBLIC_ED_KEY is refused before any DMG exists.
        with tempfile.TemporaryDirectory() as raw:
            base = pathlib.Path(raw)
            built = self.build_fixture(base)
            fixture = built["fixture"]
            stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
            self.assertNotEqual(ALT_KEY, REAL_SNAPSHOT_KEY)
            env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture,
                                extra=self.public_extra({"NMH_ORCH_ALT_RESOLVED_KEY": ALT_KEY}))
            result = self.run_release(fixture, env, "--public", "--dry-run-publish")
            self.assertNotEqual(result.returncode, 0, msg=result.stdout[-4000:])
            self.assertIn(f"bundle SUPublicEDKey '{ALT_KEY}' is not SPARKLE_PUBLIC_ED_KEY", result.stderr)
            self.assertFalse(gh_marker.exists())
            release_dir = fixture / "dist" / "release"
            self.assertEqual(list(release_dir.glob("*.dmg")), [])
            self.assertNotIn("codesign --force --timestamp --identifier", tool_log.read_text(encoding="utf-8"))
            self.assert_no_pinned_worktree(fixture)

    def test_orchestration_failure_after_pin_removes_the_pinned_worktree(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            base = pathlib.Path(raw)
            built = self.build_fixture(base)
            fixture = built["fixture"]
            stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
            env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture, extra={"NMH_ORCH_FAIL_GATE": "1"})
            result = self.run_release(fixture, env, "--local-only")
            self.assertNotEqual(result.returncode, 0, msg=result.stdout[-4000:])
            self.assertIn("gate-ci failing on request", result.stdout + result.stderr)
            # The gate ran inside the pinned worktree, so the failure came after the pin.
            self.assertIn("pinned-source", gate_log.read_text(encoding="utf-8"))
            self.assert_no_pinned_worktree(fixture)
            self.assertEqual(list((fixture / "dist" / "release").glob("*.dmg")), [])

    def test_orchestration_checkout_filter_refuses_before_metadata_is_read(self) -> None:
        # A smudge filter changes the pinned checkout's bytes while `git status` stays clean.
        for target, evil_smudge in (
            ("SPARKLE_PUBLIC_ED_KEY", f"cat >/dev/null; printf '%s\\n' {ALT_KEY}"),
            ("script/ci.sh", "cat; printf '# smudged\\n'"),
        ):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as raw:
                base = pathlib.Path(raw)
                built = self.build_fixture(base)
                fixture, pinned = built["fixture"], built["pinned"]
                stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
                blob = base / "target-blob"
                blob.write_bytes(subprocess.check_output(["git", "-C", str(fixture), "cat-file", "blob", f"{pinned}:{target}"]))
                attributes = base / "attributes"
                attributes.write_text(f"{target} filter=evil\n", encoding="utf-8")
                git(fixture, "config", "filter.evil.smudge", evil_smudge)
                git(fixture, "config", "filter.evil.clean", f"cat >/dev/null; cat {shlex.quote(str(blob))}")
                git(fixture, "config", "core.attributesFile", str(attributes))
                # The premise: a fresh worktree gets other bytes and still reports clean.
                probe = base / "probe-worktree"
                git(fixture, "worktree", "add", "--detach", str(probe), pinned)
                self.assertNotEqual((probe / target).read_bytes(), blob.read_bytes())
                self.assertEqual(git(probe, "status", "--porcelain=v1", "--untracked-files=all"), "")
                git(fixture, "worktree", "remove", "--force", str(probe))
                self.assertEqual(git(fixture, "status", "--porcelain=v1", "--untracked-files=all"), "")
                env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture, extra=self.public_extra())
                result = self.run_release(fixture, env, "--public", "--dry-run-publish")
                self.assertNotEqual(result.returncode, 0, msg=result.stdout[-4000:])
                self.assertIn(f"pinned {target} differs from the blob of {pinned}", result.stderr)
                # Refused before any metadata was read: no identity printed, no gate, no release output.
                self.assertNotIn("release identity", result.stdout)
                self.assertNotIn("preflight", result.stdout + result.stderr)
                self.assertEqual(gate_log.read_text(encoding="utf-8"), "")
                self.assertFalse((fixture / "dist" / "release").exists())
                self.assertFalse(gh_marker.exists())
                self.assert_no_pinned_worktree(fixture)

    def test_orchestration_publish_refuses_a_dmg_replaced_after_validation(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            base = pathlib.Path(raw)
            built = self.build_fixture(base)
            fixture = built["fixture"]
            stub_bin, gate_log, tool_log, gh_marker = self.make_stub_bin(base)
            git(fixture, "tag", f"v{REAL_VERSION}")
            git(fixture, "push", "-q", "origin", f"refs/tags/v{REAL_VERSION}")
            dmg = fixture / "dist" / "release" / f"NikoMusicHub-{REAL_VERSION}.dmg"
            # A git double that replaces the validated DMG during the remote tag check right before the upload
            # (the earlier tag check runs before the DMG exists).
            real_git = shutil.which("git")
            self.assertIsNotNone(real_git)
            swap_bin = base / "swap-bin"
            swap_bin.mkdir()
            (swap_bin / "git").write_text(
                '#!/bin/bash\n'
                'if [[ "$*" == "ls-remote --tags origin refs/tags/"*"^{}" && -f "$NMH_ORCH_SWAP_DMG" ]]; then\n'
                '  printf \'replaced-after-validation\' >"$NMH_ORCH_SWAP_DMG"\n'
                '  echo swapped >>"${NMH_ORCH_TOOL_LOG:?}"\n'
                'fi\n'
                f'exec {shlex.quote(real_git)} "$@"\n',
                encoding="utf-8",
            )
            (swap_bin / "git").chmod(0o755)
            env = self.orch_env(stub_bin, gate_log, tool_log, gh_marker, fixture,
                                extra=self.public_extra({"NMH_ORCH_SWAP_DMG": str(dmg)}))
            env["PATH"] = f"{swap_bin}{os.pathsep}{env['PATH']}"
            result = self.run_release(fixture, env, "--public", "--publish")
            self.assertNotEqual(result.returncode, 0, msg=f"stdout={result.stdout[-4000:]}\nstderr={result.stderr[-4000:]}")
            self.assertIn("swapped", tool_log.read_text(encoding="utf-8"), msg=f"stdout={result.stdout[-3000:]}\nstderr={result.stderr[-3000:]}")
            self.assertIn(f"{dmg} changed after validation", result.stderr)
            # gh ran for its auth check, never for the upload.
            self.assertTrue(gh_marker.exists())
            self.assertFalse(pathlib.Path(f"{gh_marker}.release-create").exists())
            self.assertNotIn("gh release create", tool_log.read_text(encoding="utf-8"))
            self.assert_no_pinned_worktree(fixture)


if __name__ == "__main__":
    unittest.main()
