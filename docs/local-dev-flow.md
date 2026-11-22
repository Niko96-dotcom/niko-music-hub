# Local dev flow

Everyday commands for building, running and checking the app. Automated checks use fixtures, and archive scanning stays read-only, so a development run never touches your real music folders. Fixture and first-run checks run with both archive-root overrides (`NIKO_MUSIC_HUB_FIXTURE_ROOT`, `NIKO_MUSIC_HUB_DEV_ARCHIVE_ROOT`) cleared. `dev.sh run` passes them through. Set an override only for an explicitly disposable fixture.

## Run

```bash
./script/dev.sh run
```

It stops the old `dist/NikoMusicHub.app`, rebuilds it and runs a disposable isolated copy under `dist/isolated-apps/`. The copy has its own bundle ID, settings suite and Application Support folder, and its suite is seeded with an output folder inside that Application Support folder, so your real settings, music folders and output folder stay untouched. AppKit preferences (folder-picker locations included) stay in its test identity. Sparkle and the login-item reconciliation are off. A direct suite launch of the canonical app is refused before SwiftUI starts. The app's stdout and stderr, including `ConsoleDiagnostics`, stream into the terminal. Quit the app or press Ctrl-C: the script stops the copy and removes it, its suite and its data. Export `NIKO_MUSIC_HUB_SETTINGS_SUITE` (letters, digits, dot, underscore, hyphen) to keep one suite across runs. A kept suite is never seeded or removed: its output folder is the one its settings name, by default your real one.

`./script/dev.sh run --real-defaults` rebuilds and opens the canonical `dist/NikoMusicHub.app` with your real settings. Use it on purpose only.

## Check

`./script/dev.sh check` runs `./script/ci.sh`, then `NMH_STRICT_UI_E2E=1 ./script/e2e_user_smoke.sh`. Green means: no warnings, all tests pass, and the smoke passed in two isolated copies (populated archive, first run) with the real preferences domain unchanged. Run it from an ordinary Terminal window. See [user-e2e.md](user-e2e.md) for the smoke and [CONTRIBUTING.md](../CONTRIBUTING.md) for when to run which gate.

## Commands

| Command | Use |
|---|---|
| `./script/dev.sh run [--real-defaults]` | Build and run an isolated copy, or the real app. |
| `./script/dev.sh check` | Both gates, before you call work done. |
| `./script/dev.sh install [--app-path PATH]` | Build, verify and swap the app into `/Applications/NikoMusicHub.app` (or `PATH`). |
| `./script/dev.sh verify-installed [APP]` | Check an installed app against this checkout's version, bundle ID and signature. |

`install` refuses a destination that is not an absolute `.app` path, is a symlink, or holds a bundle with another identifier, before the build and again before the swap. It stages the new bundle next to the destination, verifies it (version, bundle ID, build ID, source commit, executable hash, architectures, `codesign --verify`) and swaps it in with one atomic rename. A failed step leaves the installed app as it was. For a release-shaped install: `NMH_BUILD_CONFIGURATION=release NMH_SIGNING_IDENTITY="$NMH_DEVELOPER_ID_APPLICATION" ./script/dev.sh install`.

## Your own fixture script

Source `script/lib/app_lifecycle.sh`, call `nmh_prepare_isolated_app "$SUITE"` with a fresh suite name, and launch `"$NMH_ISOLATED_APP_BINARY"` with `NIKO_MUSIC_HUB_SETTINGS_SUITE="$SUITE"`. Resolve that exact binary's PID for accessibility checks with `nmh_running_dist_app_pids`. The helper ad-hoc signs the copy and leaves the canonical bundle unchanged. These copies do not prove release signing, permissions, updates or login behavior.

## A fresh worktree

No helper install or copied `.build` is needed. `ci.sh` generates the synthetic archive fixtures (they are not tracked; only `Fixtures/CubaseArchive/README.md` is). Run `./script/ci.sh`, then `./script/dev.sh run`. SwiftPM downloads the pinned Sparkle when its cache is cold. Default CI runs the full suite, but the live installer and downloader tests skip themselves unless opted in. Error lines that deliberate failure-injection tests print are not failures; read the exit status and the assertions.

## What the gates do not prove

| Limit | What resolves it |
|---|---|
| Real system-audio capture | A usable CoreAudio capture device, the Screen & System Audio Recording permission and a known playing signal. |
| Live Dropbox or File Provider and external-drive recovery | No automated test covers it. Verify it by hand on a disposable provider folder or volume and hash-check a restore. |
| A restored project opening in Cubase | A valid disposable Cubase project and an installed Cubase. |
| Downloader network success and real stem-model runs | A permitted test URL, the installed helpers and models; use the opt-in downloader smoke and a disposable stem input. |
| UI probes | A logged-in desktop with Accessibility and Screen Recording for the invoking terminal. |

`dist/`, `.build/`, `DerivedData/`, screenshots and smoke logs are generated output.
