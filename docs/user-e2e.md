# User E2E — Niko Music Hub

The user-style checks have two parts. **Behavior** runs in XCTest, in-process, on a disposable copy of the
fixture archive. **The GUI** runs in `./script/e2e_user_smoke.sh`, against an isolated copy of the built app.
The app binary contains no smoke mode and no in-app validator.

## Behavior (XCTest, part of `./script/ci.sh`)

| Behavior | Test |
|----------|------|
| Fixture archive copy: write probe refused, scan → fuzzy search **neon hk** → dry-run open of the latest CPR → diagnostics export; the archive copy is identical before and after | `ArchiveUserFlowTests.testFixtureUserFlowScanSearchOpenDryRunExportLeavesArchiveUnchanged` |
| Mixed Cubase + Ableton songs: grouping, both formats open through the dry-run opener, manual main version, Ableton search, archive unchanged | `AbletonArchiveFlowTests.testMixedDAWSongUIFlow` |
| Recorder take → exactly one Output Inbox item from `audio-recorder`, drag-ready, file on disk | `AudioRecorderViewModelTests.testStopRecordingFinalizesAndAddsOutputInboxItem` |
| Quick Access routing: open `wav-converter`, reveal the Output Inbox | `QuickAccessRouterTests` (`testExecuteOpenToolPublishesNewRequest`, `testExecuteRevealOutputInboxSetsFlag`), `MenuBarMenuModelTests` |
| Diagnostics export and panel parity (search, skipped, selected song, preview ranking, tiebreaks, truncation, invalid root) | `ArchiveBrowserViewModelTests`, `ArchiveDiagnosticsExporterTests`, `ArchiveDiagnosticsPanelContextTests`, `ArchiveDiagnosticsSkippedEntriesPanelContextTests` (NikoMusicCoreTests) |

Tests use fixtures, never real music folders, and give every run its own settings suite or in-memory store.

## GUI smoke (automated)

```bash
./script/e2e_user_smoke.sh
```

This script:

1. Regenerates `Fixtures/CubaseArchive/` and `Fixtures/CubaseArchiveSummaryTruncation/`
2. Builds `dist/NikoMusicHub.app`
3. Verifies the canonical app refuses a direct isolated-suite launch (exit 78)
4. Creates a disposable, ad-hoc-signed app copy with its own bundle ID and embedded settings suite, launches its exact binary by PID (with the caller's fixture-root variable unset), captures `.build/e2e-public-ui.png`, dumps the macOS accessibility tree, and asserts the normal first-run UI is clean
5. Verifies the entire production preferences domain, including AppKit keys, is unchanged after the isolated launches

The public first-run UI smoke requires the Set Up sheet (helper tools + music archive rows) over the empty archive board, and rejects prototype/community-hostile strings such as `Outside Cubase`, `Dev Tool`, fixture roots, `/var/folders`, and exposed scan diagnostics.

Environment variables:

| Variable | Purpose |
|----------|---------|
| `NIKO_MUSIC_HUB_FIXTURE_ROOT` | Cubase archive fixture root (tests and the verify skill; the GUI smoke unsets it) |
| `NIKO_MUSIC_HUB_DEV_ARCHIVE_ROOT` | Explicit dev archive root for one launch when settings have no roots; it is not persisted and does not complete onboarding |
| `NIKO_MUSIC_HUB_DRY_RUN_OPEN=1` | Log CPR path without launching Cubase |

## Diagnostics support summary

Pasteable scan diagnostics (`summary_line=` in exports and the in-app **Support summary**) list at most **five** song titles when multiple songs have warnings. Additional titles appear as `and N more` in the line. Full per-song warning rows remain in the exported diagnostics file under `song=` entries.

When truncation applies, exports also include:

- `summary_line_song_warning_titles_truncated=true`
- `summary_line_song_warning_titles_cap=5`
- `summary_line_song_warning_titles_omitted=<count>`

The in-app diagnostics panel shows a matching footnote under **Support summary** (`Support summary shows 5 warning song titles; 3 more listed below.`) for the eight-song **Summary Warning** fixture. After a scan, the panel lists **Skipped at roots** entries (`LOOSE_FILE.txt`, `README.md` on the generated fixture); each panel line matches an export `skipped=kind label=… reason=…` row. With a song search active, the panel shows **Active search**; with a song selected, **Selected song**; both match the export blocks of the same name. The tests in the table above guard this parity.

## Local gates

The GUI smoke is the second local gate after `./script/ci.sh`; see [CONTRIBUTING.md](../CONTRIBUTING.md).
