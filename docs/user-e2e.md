# User E2E

Two parts check the app as a person uses it. Behavior runs in XCTest, in process, on a disposable copy of the fixture archive. The GUI runs in `./script/e2e_user_smoke.sh` against an isolated copy of the built app. The app binary has no smoke mode and no in-app validator.

## Behavior (XCTest, part of `./script/ci.sh`)

| Behavior | Test |
|---|---|
| Fixture archive copy: a write probe is refused; scan, fuzzy search "neon hk", dry-run open of the latest CPR, scan summary; the archive is identical before and after | `ArchiveUserFlowTests.testFixtureUserFlowScanSearchOpenDryRunLeavesArchiveUnchanged` |
| Mixed Cubase and Ableton songs: grouping, both formats open through the dry-run opener, manual main version, Ableton search, archive unchanged | `AbletonArchiveFlowTests.testMixedDAWSongUIFlow` |
| Recorder take gives exactly one Output Inbox item from `audio-recorder`, drag-ready, file on disk | `AudioRecorderViewModelTests.testStopRecordingFinalizesAndAddsOutputInboxItem` |
| Quick Access routing: open `wav-converter`, reveal the Output Inbox | `QuickAccessRouterTests`, `MenuBarMenuModelTests` |

Tests use fixtures, never real music folders, and give every run its own settings suite or an in-memory store.

## GUI smoke

```bash
./script/e2e_user_smoke.sh                       # a missing accessibility-visible UI is a skip
NMH_STRICT_UI_E2E=1 ./script/e2e_user_smoke.sh   # it is a failure (release-all.sh and dev.sh check use this)
```

It needs Accessibility and Screen Recording for the terminal that runs it, and an unlocked screen. Run it from a Terminal window (an SSH shell has neither permission). The script:

1. Regenerates the fixtures (`Fixtures/CubaseArchive/`, `Fixtures/CubaseArchiveSummaryTruncation/`).
2. Builds `dist/NikoMusicHub.app`.
3. Checks that the canonical app refuses a direct isolated-suite launch (exit 78).
4. Clears both archive-root overrides (`NIKO_MUSIC_HUB_FIXTURE_ROOT`, `NIKO_MUSIC_HUB_DEV_ARCHIVE_ROOT`), so no launch sees a root from the caller's environment. The populated pass seeds a disposable copy of the fixture into the isolated suite's scan list. Then it makes two disposable, ad-hoc-signed copies, each with its own bundle ID and embedded settings suite, and launches each by its exact binary's PID: one with a populated fixture archive, one as a first run. It dumps the accessibility tree and a screenshot and asserts the UI. The first-run pass requires the Set Up sheet (helper tools and music archive rows) over the empty board, and rejects prototype strings such as `Outside Cubase`, `Dev Tool`, fixture roots, `/var/folders` and exposed scan diagnostics.
5. Compares the whole production preferences domain, AppKit keys included, before and after. Any change fails the run.

Output: `.build/e2e-archive-ui.{log,txt,png}` (populated archive), `.build/e2e-public-ui.{log,txt,png}` (first run), `.build/e2e-unsafe-launch.log`. The script prints its result to the terminal; redirect it to keep it. The smoke rebuilds and stops the ordinary `dist/NikoMusicHub.app`; finish work in that instance first.

| Variable | Purpose |
|---|---|
| `NIKO_MUSIC_HUB_FIXTURE_ROOT` | Fixture archive root (tests and the verify skill; the GUI smoke unsets it). Set it only for an explicitly disposable fixture. |
| `NIKO_MUSIC_HUB_DEV_ARCHIVE_ROOT` | An archive root for one launch when settings have none; not persisted, does not finish onboarding; the GUI smoke unsets it. Set it only for an explicitly disposable fixture. |
| `NIKO_MUSIC_HUB_DRY_RUN_OPEN=1` | Log the CPR path instead of launching Cubase |
| `NIKO_MUSIC_HUB_SETTINGS_SUITE` | Isolates settings and Application Support in `Isolated/<suite>/` |
| `NMH_STRICT_UI_E2E=1` | Turns a missing accessibility-visible UI into a failure |

After a scan the app logs one summary line (`ArchiveScanDiagnostics.summaryLine`) with at most five song titles when several songs have warnings, then `and N more`.
