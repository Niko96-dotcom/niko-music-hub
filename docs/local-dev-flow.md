# Local Dev Flow

This is the plain-English workflow for keeping Niko Music Hub easy to run on this Mac. It is safe toward real Cubase/music folders: the automated checks use fixtures, and archive scanning remains read-only by default.

## Best Everyday Flow

In Terminal, run `./script/dev.sh run`.

It stops the old `dist/NikoMusicHub.app`, rebuilds it, and runs a disposable isolated copy of it:
the copy has its own bundle identifier, its own settings suite and its own Application Support
folder, so your real settings and music folders stay untouched. The copy lives under
`dist/isolated-apps/`; AppKit preferences (including folder-picker locations) stay in its test
identity, and Sparkle and startup login-item reconciliation are disabled in isolated runs. Direct
suite launches of the canonical app are refused before SwiftUI creates the application.

The app's stdout and stderr (including `ConsoleDiagnostics`) stream into the terminal. Quit the app
or press Ctrl-C: the script stops the copy, then removes it, its settings suite and its Application
Support data. To keep one settings suite across runs, export `NIKO_MUSIC_HUB_SETTINGS_SUITE` with an
alphanumeric, dot, underscore or hyphen name; the script then leaves that suite and its data in place.

`./script/dev.sh run --real-defaults` is the explicit opt-in to the real app: it rebuilds and opens the
canonical `dist/NikoMusicHub.app` with your real settings.

## When You Want To Know Everything Is Good

In Terminal, run `./script/dev.sh check`.

That runs the full local truth:

1. `./script/ci.sh`
2. `NMH_STRICT_UI_E2E=1 ./script/e2e_user_smoke.sh`

Green means the app compiled without warnings, deterministic tests passed, and the user-style smoke
passed in two isolated copies (a populated archive and a first run), with the real preferences domain
unchanged. The E2E smoke rebuilds and stops the ordinary `dist/NikoMusicHub.app`; finish work in that
development instance before you run the check.

For fixture UI work from your own script, source `script/lib/app_lifecycle.sh`, call
`nmh_prepare_isolated_app "$SUITE"` with a fresh suite name, and launch `"$NMH_ISOLATED_APP_BINARY"`
directly with `NIKO_MUSIC_HUB_SETTINGS_SUITE="$SUITE"`; resolve that exact binary's PID for AX checks
(`nmh_running_dist_app_pids`). The helper ad-hoc signs the copy and leaves the canonical source bundle
unchanged. These fixture copies do not prove release signing, permissions, updates or login behavior.

## Commands

| Command | Use it for |
|---------|------------|
| `./script/dev.sh run` | Build and run a disposable isolated copy; logs in the terminal. |
| `./script/dev.sh run --real-defaults` | Build and open the real app with your real settings. |
| `./script/dev.sh check` | Full local verification before calling work done. |
| `./script/dev.sh install [--app-path PATH]` | Build, verify and swap the app into `/Applications/NikoMusicHub.app` (or `PATH`). |
| `./script/dev.sh verify-installed [APP]` | Check an installed app against this checkout's version, bundle ID and signature. |

`install` refuses a destination that is not an absolute `.app` path, is a symlink, or holds a bundle
with another identifier; it checks that before the build and again right before the swap. It stages the
new bundle next to the destination, verifies the staged copy (version, bundle ID, build ID, source
commit, executable hash, architectures and `codesign --verify`), then swaps it in with one atomic
rename. A failed build, verification or swap leaves the installed app as it was. For a release-shaped
install, run `NMH_BUILD_CONFIGURATION=release NMH_SIGNING_IDENTITY="$NMH_DEVELOPER_ID_APPLICATION" ./script/dev.sh install`.

## Fresh worktree

No package download, helper installation, fixture regeneration, or copied `.build`
directory is needed for a fresh worktree: the synthetic archive fixtures are tracked. Run:

```bash
./script/ci.sh
./script/dev.sh run
```

The latest `./script/ci.sh` result is the check baseline in the
[architecture map](architecture-map.md#check-baseline-2026-11-19). Error messages emitted by
deliberate failure-injection tests are not test failures; inspect test exit status and assertions.

Verification limits and what resolves them:

| Limit | Required tool, access, or information |
|-------|--------------------------------------|
| Real system-audio capture is excluded from default CI. | A usable CoreAudio capture device, macOS Screen & System Audio Recording permission, a known playing signal, and the excluded recorder tests. |
| Live Dropbox/File Provider and external-drive recovery are not covered by these local gates. | An explicitly disposable provider folder/external volume and provider credentials; run the existing opt-in live Vault tests and hash-check a restore. |
| Placeholder CPRs cannot establish that a restored project opens in Cubase. | A valid disposable Cubase project with its media and an installed Cubase host. |
| Downloader network success and real stem-model execution are not certified here. | A permitted test URL/network access and the installed helper/model assets; use the existing opt-in downloader smoke and a disposable stem input/output. |
| UI probes require a logged-in desktop and relevant macOS permissions. | Accessibility access for the invoking terminal/agent; Screen Recording access for screenshots. Strict UI E2E must pass on that Mac. |

## What Not To Worry About

- `dist/`, `.build/`, `DerivedData/`, screenshots, and smoke logs are generated output.
- The local checks may open Niko Music Hub. That is expected.
- Recorder hardware tests are intentionally skipped by `./script/ci.sh` because system-audio capture depends on local macOS permissions and devices.

## What To Ask Codex

Good prompts:

- `run ./script/dev.sh check and fix failures`
- `build and restart the app`
- `run the app with ./script/dev.sh run and show me the logs while I try the broken thing`
