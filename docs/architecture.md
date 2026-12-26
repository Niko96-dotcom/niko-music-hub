# Architecture

This page is the one map of the code: targets, entry points, state owners, the rules each owner keeps, and the
decisions behind them. Read it before a structural change. Change it in the same commit as a change to a target,
an edge between targets, a state owner or a main flow. UI rules: [design-contract.md](design-contract.md). The
Project Vault rules: [vault-contract.md](vault-contract.md).

## Principles

1. The app is a shipped product. Extend and harden the existing modules; do not re-bootstrap.
2. Product code is native Swift. No Electron, no TypeScript, no Python runtime inside the app.
3. Every tool is one case of `HubTool`. The app builds every pane in one `switch` (`HubToolViews`). The archive is not special.
4. `NikoMusicCore` imports no SwiftUI and no AppKit.
5. Archives are read-only. Path safety runs before any open or reveal. Nothing writes a music file outside a confirmed Vault transfer.
6. Each rule and each piece of state has one owner. The check, its comment and its test sit with that owner, not in every caller.

## Targets

`Package.swift` declares four source targets. Dependencies point left to right:

```text
NikoMusicCore ──► NikoMusicHubKit ──► AppUpdates ──► NikoMusicHub (app)
                                                      NikoMusicHub also imports NikoMusicCore and NikoMusicHubKit
Tests: NikoMusicCoreTests, NikoMusicHubKitTests, AppUpdatesTests
Test support (not products): CoreTestSupport (over Core), HubTestSupport (adds NikoMusicHubKit)
```

| Target | Holds |
| --- | --- |
| `NikoMusicCore` | Pure domain: scanning, preview ranking, search, browse rules, `PathSafety`, `ReadOnlyArchivePolicy`, opening, the SQLite stores and the Project Vault engines (`Vault/`). No UI. Links `sqlite3`. |
| `NikoMusicHubKit` | One subfolder per area: `AppCore` (shell kit), `ProjectVaultRuntime`, `FeatureArchiveBrowser`, `FeatureAudioConverter`, `FeatureAudioRecorder`, `FeatureBPMTapper`, `FeatureDownloader`, `FeatureStemSeparation`. No Sparkle. |
| `AppUpdates` | The only file group that imports Sparkle (2.11.0, pinned exactly). See [update-feed.md](update-feed.md). |
| `NikoMusicHub` | The app: composition root, shell views, menus, Settings, Help, onboarding. |

The compiler no longer separates the areas inside `NikoMusicHubKit`. These edges are a convention. Keep them by review:

- `AppCore` holds only the shell kit: `HubTool`, `ToolContext`, settings, jobs and quit, the Output Inbox, diagnostics, shared components, helper tools. It names no feature type and no `ProjectVaultRuntime` type.
- A feature imports nothing from another feature. The one allowed edge is Stem Separation → Downloader (`YouTubeStemSeparationWorkflow` uses `DownloaderUseCase`, so there is one download path with one set of retry, containment and no-overwrite rules). Run the Stem Separation tests when the download behavior changes.
- `ProjectVaultRuntime` depends on `AppCore` and `NikoMusicCore` only. Only `FeatureArchiveBrowser` and the app use it.
- A subsystem that has its own state owners and rules, and that one feature and the composition use, goes in its own folder over `AppCore`, as `ProjectVaultRuntime` did. Shell code may name a kind of work (a Vault transfer row) without depending on the code that does it. If shell code needs a value of such a subsystem, the value is shared settings model and stays in `AppCore`.
- `NikoMusicCore` imports Foundation, Darwin, SQLite3, AVFoundation, Accelerate, CryptoKit and zlib only.
- Every build passes `--explicit-target-dependency-import-check error`, which rejects an import without a `Package.swift` edge. A plain `swift build` does not do this reliably.

## Entry points

| Entry point | Where | What it does |
| --- | --- | --- |
| `@main` | `NikoMusicHubMain.main` in `Sources/NikoMusicHub/NikoMusicHubApp.swift` | Resolves an isolated settings suite (`IsolatedAppLaunch`; exit 78 when a suite is refused), then starts `NikoMusicHubApp`. |
| Composition root | `AppComposition.make()` | Builds every store and service once: one `SQLiteArchiveDatabase` with its stores, one `ToolContext`, `ArchiveLibraryStore`, `HubShellSession`, `HubToolViews`. A store that fails to open becomes a `PersistenceIssue` banner, not a crash. |
| Scenes | `NikoMusicHubApp.body` | Main window (`AppShellView`), Settings, Help, `MenuBarExtra`, command groups in `Sources/NikoMusicHub/Commands/`. |
| AppKit delegate | `AppDelegate` | Quit (see [Running work and quit](#running-work-and-quit)), Dock menu, Dock-click reopen. |
| Launch switches | `MusicHubRuntimeEnvironment` | `NIKO_MUSIC_HUB_FIXTURE_ROOT`, `_DEV_ARCHIVE_ROOT`, `_DRY_RUN_OPEN`, `_SETTINGS_SUITE`, `_TOOLS_DIR`, `_IGNORE_SYSTEM_HELPERS`, `_DISABLE_ARCHIVE_WATCHER`. Read once, in the composition. No other file reads the process environment. |
| Scripts | `script/ci.sh`, `script/e2e_user_smoke.sh`, `script/dev.sh`, `script/release-all.sh` | See [CONTRIBUTING.md](../CONTRIBUTING.md) and [release.md](release.md). |

App data lives in `~/Library/Application Support/Niko Music Hub/`, or in `Isolated/<suite>/` below it when `NIKO_MUSIC_HUB_SETTINGS_SUITE` is set.

Launch order: `NikoMusicHubApp.init` applies `-ui-tool` and calls `AppComposition.make()`. `make()` builds the stores, the `ToolContext`, `ArchiveLibraryStore`, then `HubShellSession` and `HubToolViews`. `HubShellSession.restoreSelectedToolID()` picks the launch tool (`HubTool.launchTool`: `-ui-tool`, then the stored selection, else the Archive Browser) before any scene exists. `AppShellView` mounts the selected pane through `ToolPaneCache`. Panes stay mounted; `@Environment(\.hubToolIsActive)` tells a pane when it is the visible one.

## State owners

| State | Owner | Persisted in |
| --- | --- | --- |
| Selected tool, panels, Set Up sheet | `HubShellSession` | `PreferenceStore` keys `hub.shell.*` |
| Back and forward | `HubNavigationHistory`, one instance for the shell and the archive | memory |
| Durable settings (music roots, output folder, Vault, helpers) | `SettingsStore` (`UserDefaultsSettingsStore`); display mirror `AppSettingsObserver` on `ToolContext.appSettings` | UserDefaults key `nikoMusicHub.settings` (JSON) |
| Scan list (the folders the archive scans) | the settings store, edited only through `ArchiveScanList` | settings JSON |
| Song catalog (scan baseline, visible list, id index) | `SongCatalog`, written only by `ArchiveLibraryStore.applyCatalogEdit(_:)` | snapshot in `SQLiteArchiveIndexStore` |
| Song folder fingerprints (a cache for the launch rescan) | `SQLiteFolderFingerprintStore` | `archive_folder_fingerprint` in `archive-index.sqlite`; can be dropped at any time |
| Roots, access, first run, scan state, footer, browse, page | `ArchiveLibraryStore` and its parts (below) | memory |
| Song user metadata, Undo | `ArchiveMetadataController` over `SQLiteSongUserMetadataStore`, `SQLiteCollaboratorStore` | `archive-index.sqlite` |
| Preview playback | `ArchivePreviewSession` | memory |
| Vault queue, observation, dialogs | `ArchiveVaultController` (holds `ProjectVaultOperationCoordinator`, `ArchiveVaultObservation`, `ArchiveVaultDialogsModel`) | memory; the journal is authoritative |
| Vault transfers, restores, project identity | `LiveProjectVaultRuntime` over `SQLiteVaultTransferStore`, `SQLiteProjectCatalogStore` | `vault_transfers`, `vault_restores`, catalog tables in `archive-index.sqlite` |
| Keep Local pins | `KeepLocalPins`, stored as `VaultSettings.keepLocalPins` | settings JSON, key `keepLocalProjectIDs` |
| Running work | `JobRunner`, merged with extra sources in `ShellJobStatusCenter` | memory |
| Output Inbox | `JSONOutputInboxStore`; the one model `OutputInboxModel` in `ToolContext.outputInbox` | `output-inbox.json` |
| Cross-tool requests | `QuickAccessRouter` (one-shot values) | memory |
| Helper status | `HelperToolHealth`, one in `ToolContext.helperHealth` | memory; helper paths in settings JSON |
| Helper process groups | one `LiveProcessGroupRegistry` from `AppComposition`, recorded by `ToolContext.processRunner` | memory |
| Recording signal (a take pauses preview) | one `AudioCaptureActivity` in `ToolContext.audioCaptureActivity` | memory |

`ToolContext` holds the shared collaborators. Its initializer has no default for the job center, history, settings observer, router, repair model or recording signal, so the compiler refuses a second copy. There is no `static let shared` for a collaborator; the composition builds it and hands it in through an initializer, `ToolContext` or a host struct.

Seams, each with a production adapter and a test adapter: `SettingsStore`/`PreferenceStore`, `OutputInboxStore`, `JobRunning`, `ExternalProcessRunning`, `WorkspaceOpening`, `ArchiveRootWatching`, `ArchiveIndexStoring`/`SongUserMetadataStoring`, `ProjectVaultOperating`, `ArchiveStorageProvider`, `AudioCapturePort`, `StemSeparationBackend`, `AudioConverting`. A new protocol needs two adapters and must hide more than it adds.

## Tools

`HubTool` is a closed enum, one case per tool. The raw value is the stored ID (`archive-browser` … `stem-separation`); it never changes. Shell code reads `title`, `systemImage`, `section`, `handlesEscape` and `commandDigit`; it never compares IDs to order, route or label.

- Panes: `HubToolViews` builds each pane in one `switch`. `HubToolSessions` creates a tool's view model on the first visit and keeps it for the app's life.
- Order: `HubTool.allCases` orders the sidebar, the Tools menu, ⌘1…⌘9, the arrow keys and the Dock menu. Settings is not a tool. The menu bar menu keeps its own order (`MenuBarMenuModel`).
- Stored shapes: Output Inbox rows keep their stored tool ID as an open value (`OutputInboxItem.SourceToolID`), so a row of an unknown tool is listed and survives every rewrite (`PersistedToolIDGoldenTests`).
- Requests: a menu bar, Dock or Tools menu command leaves its tool pending on `QuickAccessRouter` until the main window takes it. A reopened window replays nothing.
- Menu bar: the status icon is a thin launcher that opens a tool or the Output Inbox. It has no per-job controls, because each tool page already owns permissions, progress, cancel and errors. See the doc comment on `MenuBarMenuModel`.
- Dock: closing the main window does not quit. `AppDelegate.applicationShouldHandleReopen` answers a Dock click through `HubMainWindowReveal`, which opens the main window through every `openWindow` it holds (the Tools menu commands' and each open window's). The Dock menu uses the same reveal.

### How a tool runs its work

Work the person starts and waits for is a `JobRunner` job (`ToolContext.jobRunner.enqueue`). The runner gives it the jobs strip row, Esc and ⌘. through the job's `cancelTarget`, and the quit contract. Downloader and Stem Separation run this way. A new tool does the same and writes its inbox handoff inside the job.

A tool's own `Task` is only for work that may die with its owner: view-local async, observing a job or a stream, or a step that a job awaits. An unstructured `Task` does not inherit job cancellation, so the step forwards it by hand.

Work that cannot be a job registers with `ShellJobStatusCenter.setExtraJob` under a `ShellJobExtraSourceID` case and clears its entry after it has unwound. The closed enum has these cases, each with its reason:

| Source | Owner | Why it is not a job |
| --- | --- | --- |
| `converter` | WAV Converter | Up to four files convert at once; a file waits while another one with the same output name converts, so names are the same as one by one. The jobs strip names the first file in flight; the view model awaits the batch and offers Stop After Current Files. A job's title is fixed at `enqueue`. |
| `audioRecorder` | Audio Recorder | A take runs until the person stops it and has its own Stop control. Registers unlisted; quit stops the take, which saves it. |
| `downloadStart` | Downloader | The yt-dlp check and the title lookup run at the same time before `enqueue`, which needs both; the job covers the download. |
| `helperInstall` | Set Up | Shell work of no tool; progress stays in Set Up. Unlisted. |
| `archiveScan`, `vaultTransfer` | Archive Browser | Shell work. The read-only scan does not block quit. The Vault queue owns its order, retries and stop sheet. |
| `recoveryCopy` | `ProjectVaultRecoveryRuns` | Settings work. Export and open run off the main actor, register unlisted with no cancel (the work cannot stop part-way), and a run claims its entry first (`claimExtraJob`), so a second run is refused. |

### Tool output destination

A tool run writes only into a `ToolOutputDestination`: the output folder and the `ToolOutputGuard` that admits it, read from one settings snapshot with `try`. Unreadable settings refuse the run. The snapshot stays bound for the whole run. Recorder and Downloader load it in the view model; the Converter builds it from the snapshot its run holds; Stem Separation loads it in the view model and passes it in the request.

`ToolOutputGuard` protects every configured music root, whatever its role or the Vault switch. It is not the browse list (`archiveRoots`), which hides Vault roots while Vault is off. Only `ToolOutputDestination`, the Settings output picker and the Vault diagnostics export build a guard. Vault **Export Diagnostics** needs two admissions: a freshly loaded output guard (unreadable settings refuse the export) and the music roots that Settings shows. So a missing settings key that loads as empty defaults cannot open a root. The archive browser's exports and New Song use `ArchiveLibraryStore.writeProtectedRoots()`. Settings that gate a write or a Vault decision are loaded with `try`, and the action is refused when the load throws; display-only code reads `ToolContext.appSettings`.

The inbox handoff stays in each tool on purpose: Stem Separation adds a set of stems as one unit and fails the job when that write fails; the Downloader adds each verified file; the Converter and the recorder add one file and warn on a failed write.

### Output Inbox model

`OutputInboxModel` (AppCore) is the one view of the inbox. Writers use `outputInbox.store`; the panel reads `items` and `lastError`; a tool page reads its rows with `items(from:limit:)`. A store reports its changes through the `onDidChange` callback it was built with, never a notification. Two kinds of pass run off the main actor, newest first: a `.snapshot` pass (tool pages, every store change) lists readable rows and writes nothing; a `.panel` pass (only while the panel is shown, and on its appear) also rewrites availability and trims missing rows, and only it sets or clears `lastError`. Requests during a pass coalesce into one follow-up pass. The store quarantines a corrupt file.

### Running work and quit

`ShellJobStatusCenter` is the one registry of work that must not be cut off silently. `quitBlockingWork` is the one list quit reads. Every extra source blocks quit except the read-only archive scan (`blocksQuit: false`). Recorder takes, helper installs, a download start and the recovery copy register unlisted (they block quit but show no jobs-strip row).

- `applicationShouldTerminate` asks `HubTerminationCoordinator`. With nothing running it quits at once. Otherwise one alert names the work. On confirm every cancel runs and the delegate returns `.terminateLater`. The coordinator replies when the work has unwound or after 5 s. A cancelled job counts as unfinished until its operation returns, so helper teardown runs. If work cancelled earlier is the only work still unwinding, quit waits for it without asking again (`waitForCancelledWork`).
- Work that registered no cancel (`ShellJobStatus.stopsAtQuit == false`: the recovery copy) cannot stop part-way. The alert says quit waits up to 5 s for it, and the button reads "Wait and Quit".
- A source can register a separate `quitCancel`. The Vault's jobs-strip cancel only opens its stop sheet, so its quit cancel stops the running transfer directly. After that the archive queues no new Vault operation and schedules no recovery (`ArchiveVaultDialogsModel.stoppedForQuit`).
- `applicationWillTerminate` reaps live helper process groups from the app's one `LiveProcessGroupRegistry`: SIGTERM, a poll of up to 1 s, then SIGKILL to the snapshot taken before the SIGTERM. The runner records a group after `posix_spawn` and forgets it when `waitpid` returns for the leader. A descendant that a helper leaves behind after the helper exited normally is not tracked.
- Do not call `NSApp.terminate` from inside a `Task` or a `DispatchQueue.main.async` block: the reply never runs and quit hangs. Every real quit trigger is run-loop driven.
- Only the composition builds the process runner and its registry. Every helper starts through `ToolContext.processRunner` as the leader of its own process group, without a shell.

Esc and ⌘.: each job has a `cancelTarget` and a `sourceToolID` (`nil` for shell work). `HubTool.handlesEscape` says whether a pane keeps Esc (Archive Browser, Downloader, Stem Separation, WAV Converter). `InAppJobCancelRouting` cancels that tool's own jobs on Esc where the pane keeps it, otherwise the shell work of the first target; ⌘. cancels every job of the first target present (order: downloads, stem separations, conversion, Vault transfer, scan). `HubInspectorPage` binds Return and Esc only while the key is enabled and the page is visible; with no enabled cancel key it binds the shell's Esc (`HubShellEscape`). AppKit hands a plain Esc to the window, not the menu, so the menu item alone never fires it.

## Helper tools

`AppCore/HelperTools/` finds, checks, installs and reports yt-dlp, FFmpeg, ffprobe and demucs-mlx.

- `HelperToolLocator` finds a helper: the saved path, then the Tools folder (`~/Library/Application Support/Niko Music Hub/Tools`), then system folders. The composition builds it from `MusicHubRuntimeEnvironment`; the locator reads no process environment.
- `HelperToolProbe` runs the version check and returns one `HelperToolStatus`: ready, missing, outdated (yt-dlp only) or broken. `HelperToolHealth` holds the last status per helper. It probes when a surface first asks (the Downloader and Stem Separation panes ask when they are first shown), when a saved path changes and when Set Up finishes an install, never at launch. A download start checks yt-dlp again whatever the last status says (`checkForRun`), at the same time as the title lookup. The check decides: when it fails, the lookup is cancelled and only the check is reported. Its answer becomes the last status. No feature builds its own probe or locator.
- Set Up rows (`HelperToolSetupModel`) start from a file check and follow `HelperToolHealth`. A helper that resolves but is outdated or broken is `needsUpdate`. A saved path in Settings → Helpers that is outdated or broken puts the row in `blockedBySavedPath`; the person clears it in Settings.
- Pinned installs (`HelperToolInstaller`, `HelperToolPins.release`): FFmpeg, ffprobe and uv install only the exact build in the pins, checked against the SHA-256 there. demucs-mlx installs into a fresh virtual environment with `uv pip install --require-hashes --no-build` of the lock in the pins (no PyTorch); the model weights are pinned by demucs-mlx's own hashes. No helper download uses a moving `latest` link. The pins protect content, not availability.
- yt-dlp follows the newest release, because old builds stop working. The installer reads the newest tag from GitHub, refuses a tag older than `YtDlpVersionPolicy.youtubeCompatibilityFloor`, downloads `SHA2-256SUMS`, its `.sig` and the build, and `YtDlpSigningKey` verifies the OpenPGP signature with the key in the pins. The build must match its own entry in the signed list. A refusal is `HelperInstallError.untrustedRelease`. If yt-dlp changes its key, installs refuse new releases until an app update ships the new key.
- The yt-dlp build is the folder build `yt-dlp_macos.zip`; the one-file build unpacks itself on every start, which takes seconds. The installer takes the one-file build `yt-dlp_macos` only from a release whose signed list has no folder build. `HelperZipArchive` checks every entry before it writes the first file, writes the files itself and refuses links, special files and names outside the folder. Each install has its own folder, `Tools/yt-dlp/<attempt>/`, and `Tools/bin/yt-dlp` is a relative link into it. The staged copy passes its version check first, then one rename puts the new link in place of the old link or one-file build, so a yt-dlp that starts is there at every moment and a failed install leaves the old one. After that rename the installer removes the folders the link no longer reaches, except one a yt-dlp still runs from; the next install removes that one.
- `script/update-helper-pins.py` makes a new pin and rewrites `HelperToolPins.swift`. It stops when yt-dlp's published key differs from the shipped one. Run `./script/ci.sh` and the live installer tests before committing a new pin.
- `URLSessionHelperDownloader` restarts a download from the beginning when the connection drops or does not come up: twice, after 2 s and 5 s. Other failures and cancel end it at once.
- Helpers the person chooses, or the app finds in system folders, are trusted by path and version only.

## Archive Browser

`FeatureArchiveBrowser` is one `HubTool` pane (`ArchiveBrowserView`). Four owners, each a `@MainActor` class. A view observes each owner it reads; nothing forwards another owner's publishes.

| Owner | Holds |
| --- | --- |
| `ArchiveLibraryStore` | Scan list and loaded roots, access, first run, scanning, the song catalog and its one writer `applyCatalogEdit(_:)`, the footer, the root reset, the jobs-strip scan row. It builds the other three and wires them in its initializer. Its parts: `ArchiveBrowseModel` (search, shelf, filters, sort, filtered list, the one `MusicSearchIndex`, which a typed search builds in the background and hands over), `ArchivePageModel` (page, selected song, route), `ArchiveFooterStatus`, `ArchiveSongAnalysisModel`, `ArchiveAddressBookModel`, `ArchiveFileAccessModel`. |
| `ArchiveMetadataController` | Edit validation and persistence order, notes and status Undo, repair-song IDs, delayed index persist. Holds no catalog copy; its peers come in as protocols and are held weakly. A missing peer fails every edit closed. |
| `ArchivePreviewSession` | Playback. Its `ArchivePreviewPlayer` is the only AVFoundation player in the archive. |
| `ArchiveVaultController` | The Vault's observation, queue and dialogs, and the archive, restore, Keep Local and Done intents. |

Coordinators: `ArchiveScanOrchestrator` (scan execution), `ArchiveCatalogCoordinator` (scan reconciliation with stored metadata and per-song integrity), `ProjectVaultOperationCoordinator` (the Vault queue), `ArchiveVaultObservation` (Vault presentation).

- **Scan list.** The folders the archive scans live only in `AppSettings.musicRoots`. `ArchiveScanList` edits them (it edits settings values, never a file). The archive subscribes to `ToolContext.appSettings` and answers every save with `followStoredSettings()`; `noteStoredSettings()` reads the store, so a late publish cannot roll it back. Changed roots load again; a removal or a new Vault binding resets root-bound state and scans what is left. A fixture run pins the roots to the fixture.
- **Watching.** `FSEventStreamStart` waits for the system's `fseventsd`, for seconds on a busy Mac, so `FSEventsArchiveRootWatcher` starts and stops its stream on its own queue (`startWatching`). The previous roots are silent as soon as the call returns. A full scan is queued at once (`isScanning`) but reads the folders only after the start has settled, so no change falls between the scan and the first event.
- **Catalog.** `SongCatalog` is a value with no I/O: the scan baseline, the visible list (the baseline plus archive-only Vault projections while "Show archived" is on) and an id index. `applyCatalogEdit(_:)` takes one of six edits (`load`, `rescan`, `reproject`, `add`, `replace`, `clear`), reports a `SongCatalogChange`, rebuilds the Vault card cache before it publishes (`replace` only the replaced songs' cards), recomputes the browse results and lets the song analysis follow. An edit of one song goes into the shown list and its board lanes in place (`ArchiveBrowseProjection.replacing`, `ArchiveBrowseListVersion`) where that is provably the full pass's result: no search, a shelf without its own order, no equal song at the new place. Every other change is a full pass. Equal lists stay as held, also across a relaunch: a snapshot row keeps the exact file times beside the whole-second dates that older builds read (`StoredSongRow`). The launch load reads the snapshot rows with `StoredSongRowReader`, which knows only the JSON this app writes; a new stored property needs its line there, and `JSONDecoder` decodes every other row. A scan never writes metadata.
- **Launch rescan.** Every scan reads all files, except the one `ArchiveLibraryStore` starts at launch (`scanAfterLaunch`). That one waits for the cached songs and keeps a song whose folder is proven unchanged (`RescanBaseline`). The proof is a stored hash over the scan rules (scanner and preview versions, app and macOS build, language and list sort order), the folder's state (`SongFolderState`: name, type, inode, size, modification and change time of every entry, without opening a file) and every value the scan had read. Any doubt scans that folder: a volume other than local APFS, a symbolic link, a listing failure, a missing duration, a hidden preview or manual choice, or a change less than two seconds before the scan. Raise `RescanBaseline.scannerVersion` when an unchanged folder can scan to a different song, and add a new scanned property to `FingerprintBytes.add(scanned:)`. Roots, root entries, exclusions and loose projects are read by every scan.
- **Metadata.** Loose CPR and ALS versions at a root use a stable song ID from the root and the normalized project-name group; `folderPath` is the latest file for opening, not the key. Before a merge the SQLite metadata store migrates legacy keys in one transaction and refuses the whole migration when several rows claim one group. Every notes or status commit registers its own Undo, only when it was not refused and a value changed.
- **Page.** `ArchivePageModel` holds `viewMode` and `listShowsDetail`; the setters are `private(set)`. Views state intent (`openSongDetail(_:)`, `showBoard()`, `setBrowseLayout(list:)`, `clearSelection(stopPlayback:)`). A route it does not know restores the board. A status change uses one gate: the card's `allowsWorkflowMutation`, `canMutateWorkflowStatus(for:)`.
- **Footer.** `ArchiveFooterStatus` shows at most one message and one warning. An action message replaces the message and releases a Vault hold; a Vault message holds the footer until the next action message; a background message never replaces a held Vault message. A warning has a kind and only its own resolver clears it.
- **Preview playback.** One `ArchivePreviewSession` per app. Its player is an `AVPlayer` for output only and never opens audio input. Opening a song detail allocates no player; only an explicit transport action does, and the detail pages its preview candidates. Automatic ranking (`PreviewConfidenceRanker`) prefers usable full-song deliveries over stems, references and technical exports. Every write of `ArchivePageModel.selectedSong` reaches it. Views get it by initializer. It pauses on `ToolContext.audioCaptureActivity` and only observes it. It also pauses when the output device changes (`ArchivePreviewRouteObserver`). That observer connects to CoreAudio, which takes 0.15 to 0.3 s, so the archive store starts it at launch off the main thread (`openOutputConnection()`), and the player starts no audio before it is active. The play position is published on its own object (`ArchivePreviewPosition`), because ten publishes a second on the player redrew the whole archive. A seek holds ticks until its completion handler runs. Board rows do not observe the session: they take an `ArchivePreviewRowState`, and each lane refreshes only the rows whose transport state changed.
- **Board.** A lane is an `NSTableView` (`ArchiveBoardNativeSongList`) whose rows host the SwiftUI `ArchiveBoardCardRow`; horizontal movement is one native viewport (`ArchiveBoardHorizontalScroll`). A lane sorts by `ArchiveBoardProjection.sortKey`: the song's place (`boardPosition`) or, unplaced, newest CPR activity. A drop writes the status and the place in one save and one Undo step. A drop into Done waits for its confirmation. A search, filter or sort gives the rows on screen their new songs in place (`ArchiveBoardCardCell.setCard`): a row that leaves the window loses its SwiftUI graph and costs ten times more. The board stays mounted under the song detail, as one compositing group: an opacity on each lane by itself took every lane out of the window and back.
- **View redraw.** A value handed down to hosting views must not change on every redraw. `ArchiveBrowserView` observes nothing and owns the keys; `ArchiveBrowserPage` observes the owners. `ArchiveSongFocusedActions` compares equal when it shows the same state. A lane's render key holds only its own selection. Keep these properties when you touch the pane; a 10,000-song archive redraws in about 2 ms and a selection costs under 10 ms.

### Tempo and key

`MixdownAnalysis` (Core, `Preview/`) answers for the song page and for "Analyze BPM" in the Output Inbox. A value it is not sure of is `nil`, and the page then shows no line. Keep that: a wrong tempo is worse than none.

- **The mixdown is always the witness.** `MixdownAudio` decodes the whole file. `MixdownTempo` takes one Fourier transform over the attacks of the whole song, so a constant tempo is a line sharper than 0.1 BPM, and compares the candidates (half, double, dotted). `MixdownKey` removes overtones, then compares bass, upper notes and triads with the 24 keys. Both give probabilities; `sureProbability` is the limit for an answer.
- **The project is the second witness, never the only one.** A song folder can hold projects of other songs, and a project can change its tempo after the bounce. `ProjectTempoReader` reads the tempo of a Cubase or Ableton project; it counts only when the strongest pulse is that tempo, its double or its half within 0.2 %. `ProjectKeyReader` reads the scale set in Cubase's key editor; it shifts the probabilities and cannot overrule a sure mixdown. An answer the project does not support says "(estimated)". A project that lies only in the cloud is not read, because that would download it.
- **A mixdown that is only in the cloud waits.** Selecting a song never downloads its audio: the analysis and the format line of a preview row wait in `CloudOnlyFile.waitUntilLocal` while the song stays on screen, and run once the file is here. A finished download changes neither date nor size, so no rescan reports it; the wait reads the file's status every few seconds. Playing a preview and "Analyze BPM" are explicit requests and still download.
- **The weights are fixed numbers** from a linear fit on songs with a known tempo or key. The songs, the answer key and the fitting scripts are private and not in this repository. Of the owner's own songs, half were used for the fit and half only for one final test. On that half (84 mixdowns of 57 songs) 97 % of the tempos shown from the audio alone were within 4 %, with an answer for 85 %. For the key (42 mixdowns of 23 songs) 9 of 10 keys shown were right, with an answer for 24 %; people often name two different keys for one song, so expect few key answers. A change of a feature, a weight or a limit needs that measurement again.

## SwiftUI state rules

- The `App` observes only scene-structural state (`MenuBarExtraState`, `AppAppearanceController`, `HubFullScreenState`). It never observes `HubShellSession`: any publish there re-evaluates every scene.
- `HubShellSession` owns the selected tool and records `HubNavigationHistory` itself. `AppShellView.init` has no side effects.
- `QuickAccessRouter` requests are one-shot values. A command reaches another view through an owner handed in by initializer, never an app-defined `Notification.Name`. Find (⌘F) leaves `archiveSearchFocusPending` on the router; the archive pane decides it once, when it is visible and can decide (`ArchiveBrowserPage.decidePendingFind()`). New Song Draft is a focused scene value of the archive pane. Show Versions raises `ArchivePageModel.versionsRequest`. Observing a system notification stays allowed.
- Durable settings are observed through `ToolContext.appSettings`, never snapshotted in `onAppear` (cached panes never re-appear).
- A value that changes many times a second is published on a small object of its own, and only the label or meter that shows it observes that object: `ArchivePreviewPosition` (play position), `RecorderMeterModel` (recording level and time).
- App-wide effects (Song menu focused values, key handlers) follow `hubToolIsActive`, never `onAppear` or `onDisappear`. No process-wide `NSEvent` monitors.
- An `onKeyPress` action decides at once and returns `.ignored` or `.handledAfterViewUpdate { change }`. SwiftUI runs the action inside a view update, where a published model change is undefined behavior.
- Feature views `@ObservedObject` their session-owned view models. `@StateObject` is only for state a view creates. `@AppStorage` reads the composition's suite (`defaultAppStorage`).

## Concurrency

Swift 6 strict concurrency, zero warnings. A type is a checked `Sendable` by default: `let`s of `Sendable` types, `@Sendable` closures, or a `@MainActor` class. `@unchecked Sendable`, `nonisolated(unsafe)` and `@preconcurrency import` turn the check off, so each is a claim kept by hand. Keep it only where a lock, a queue, a thread or a C, CoreAudio or SQLite handle needs it, and name that guard in the type's comment. `FileManager` is the usual blocker: hold it as `@SendableFileManager` (`NikoMusicCore/Support`), and the compiler checks the rest of the type. Use `ParallelMap` and `Array.equalsConcurrently` only for pure per-element work.

## Project Vault runtime

The runtime is `LiveProjectVaultRuntime` (an actor in `ProjectVaultRuntime`, behind `ProjectVaultOperating`). `NikoMusicCore/Vault` does every file operation and takes each policy decision as an injected admission closure. The runtime turns settings, Keep Local, Emergency Stop, capacity and the bound token into those closures. It imports neither SwiftUI nor AppKit. `snapshots()` reads every journal row each time; the actor keeps the decoded records of its last read by the SHA-256 of their blob, so only a changed row is decoded again. The rules of durability, authorization, recovery and restore are in [vault-contract.md](vault-contract.md). The ownership parts are:

- **Flow.** A Done drop, the Done command or Archive Now calls `startBoundArchiveCapture`, which captures a `ProjectVaultArchiveAuthorization` from the runtime before the dialog opens. `ProjectVaultOperationCoordinator.enqueue` runs one operation at a time, rejects duplicates by song and canonical project identity, and retries a failed Done at most 3 times, copy-only. The runtime takes the mutation lease (an in-actor token plus a cross-process `flock`, `ProjectVaultMutationFileLease`), re-checks the token against the live source, reconciles project identity, builds the admissions and creates an engine through `makeTransferEngine` or `makeRestoreEngine`. Only these two build engines, so every engine gets the runtime's stores, clock and recovery policy. An engine built without admissions refuses writes and removals.
- **Observation.** `ArchiveVaultObservation` owns the prepared settings context, provider health, snapshots, the card cache, the archived count and the recovery timer (`scheduleRecovery`, 30 s backoff). Settings enter through `refreshContext(settings:songs:)`. A card pass keeps the songs' resolved folders (`ArchiveVaultCardFolders`) until a scan, a root change or a changed settings context, keeps the envelope answer per stored manifest, and builds only the cards that can have changed. Kept folders, cards and answers are for display: every Vault action and permission check resolves the folder again (`snapshot(for:)`, `blocksGenericFileActions(for:)`, `snapshotAllowsWorkflowMutation(for:)`), and the engine checks the manifest again. The "Show archived songs" choice lives here; a root change turns it off. An unavailable runtime clears snapshots; an unreadable journal keeps the last presentation and warns.
- **Keep Local pins.** `KeepLocalPins` is the one owner of whether a project is pinned and of which keys a pin writes and unpin removes. The stored format stays: the key `keepLocalProjectIDs`, an array of strings mixing catalog project IDs, song IDs and folder paths in several spellings (raw, standardized, resolved, canonical), because older builds and recovery bundles read it. The keys are `private` to `KeepLocalPins`; the settings codec and `salvaging(storedValue:)` (settings repair) are the two allowed paths. A caller describes a project as `KeepLocalPins.Project`; IDs match exactly, folders by one canonical path; the stored folders resolve at the first folder check of a value, not at a settings read. A pin under another spelling of the same folder counts everywhere, which is the fail-safe direction. The Review Keep Local count shows stored keys, not projects. Typed pin records would need a downgrade and recovery-bundle answer first.
- **Vault folders.** `VaultFolders` (Core) is the one owner of the folders inside the two roots. They are an on-disk format and never change: Archive root `generations/<project>/generation-<transfer>` and `.niko-staging/<project>/<transfer>`; Active root `.niko-staging/<project>/<restore>` and `.niko-recovery/<transfer>/<attempt>/<folder>` (lowercased UUIDs). `generations` and `.niko-staging` (any case) are never an ordinary archive folder, and a path through any `.niko-` folder in the Active root is never a restore destination (`isInReservedActiveFolder` resolves symlinks first).
- **State changes.** A transfer's `state` and a restore's `phase` change only through `ProjectVaultStateMachine` and `VaultRestorePhase.allowedNextPhases`, in the record's checked writer (`VaultTransferRecord.apply(_:)`, `VaultRestoreRecord.changePhase(to:)`), which each engine's `checkAndSave` calls. `state` and `phase` are `private(set)`. An unlisted edge throws `VaultTransitionError` before anything is saved or touched. Each writer saves the new state before the side effect it describes. The `VaultTransfer…FaultPoint` and `…CrashWindow` values let a test stop an engine as if the process died.
- **Projection supplement.** A legacy restore whose manifest lacks allocation evidence derives a `VaultProjectionSupplement` from the fully local, verified generation. `compareAndSetProjectionSupplement` installs it in one SQLite transaction, only if the transfer state, the destination and the immutable manifest still match. A conflict stops the restore.
- **Known gaps.** Ordinary journal saves have no expected-state compare-and-set, so a stale writer is not refused (survivor retirement does a read-compare). A crash between a restore's open and its `completedAt` save opens the project again at the next launch.

## Safety

`ReadOnlyArchivePolicy.enforceNoWrite(at:archiveRoots:)` refuses a write whose lexical path, any directory entry it passes (with its parent resolved, so a symlink inside a root that points outside, dangling or not, is refused), or resolved path is equal to or inside a protected root. `PathSafety.resolve(_:allowedRoots:)` gates prospective paths. `MusicItemOpener.openLatestCPR(for:dryRun:allowedRoots:)` resolves with `PathSafety`, then calls the injected `WorkspaceOpening`; with `dryRun` it logs a `[dry-run]` line and opens nothing. Core never imports AppKit; the app supplies the `NSWorkspace` opener. Vault destinations are restore and review handles, never generic filesystem authority.

Real defaults: only `AppComposition.makeUserDefaults` picks the person's real `UserDefaults`. Store initializers have no `.standard` default. Tests, previews and harnesses use `InMemoryPreferenceStore` or `UserDefaults(suiteName:)`. A UI fixture launch also isolates AppKit preferences with a disposable bundle ID and an embedded settings suite, because a suite alone is not enough (`IsolatedAppLaunch`). The canonical app refuses a direct suite launch with exit 78.

## Decisions that still bind

- **Stem backend: demucs-mlx.** It runs on Apple Silicon without PyTorch, supports `htdemucs` (fast 4-stem), `htdemucs_ft` (best 4-stem) and `htdemucs_6s` (experimental 6-stem), and is MIT licensed. The adapter builds `ExternalProcessRequest` values with an explicit executable URL and an argument array, never a shell string. `StemSeparationBackend` lets a second backend arrive without a rewrite of job or UI code. No Python source or ML project code lives in Swift modules. Tests use mocked process runners.
- **Chrome material.** Every chrome rail is one bare `HubVisualEffectView(.sidebar, .behindWindow)` (`HubGlassBackdrop`), with nothing painted over it. Measured against the Codex sidebar: colour passes through and shapes never do. `glassEffect`, vibrancy with a veil and a middle-ground veil were rejected. The rail tone is not a fixed number, so tokens on the rail are translucent steps. Rules: [design-contract.md](design-contract.md).
- **Quit reads one registry.** Chosen over closures on the delegate (every tool adds a privileged path and a lazy view model may not exist) and over a protocol method per feature (every feature re-implements kill logic). The registry plus `.terminateLater` plus the live process-group set puts the backstop at the one helper spawn point. A recorder stop that outlasts the 5 s deadline may lose the take; a cancelled install that has not unwound may leave a folder under the Tools folder's `.staging`.
- **Module edges are enforced by the compiler flag.** A planted import compiled once the other module had been built, so every build passes `--explicit-target-dependency-import-check error` (`ci.sh`, `nmh_build_bundle` in `script/lib/app_lifecycle.sh`). Splitting into several packages was rejected as churn without a defect.
- **Keep Local keeps its stored format** (see Project Vault runtime above).
- **`AppCore` is the shell kit.** The test for leaving it is in [Targets](#targets).
- **Pinned helper downloads** (see [Helper tools](#helper-tools)). Pinning yt-dlp too was rejected: a pinned yt-dlp stops working within weeks. Mirroring the builds on the app's own host was rejected: it adds GPL source duties for FFmpeg and one more host to run.
- **Files stay whole.** `LocalVaultTransferEngine.swift` stays one file: `execute` reads as the state table it follows, and a split by size would add jumps and keep the shared state. If a split is ever needed, the legacy metadata migration and the survivor retirement can stand alone. `script/release-all.sh` stays a shell script: it fails closed and its tests run in `ci.sh`.

## Tests

| Layer | Home |
| --- | --- |
| Core scanner, ranker, search, Vault engines | `Tests/NikoMusicCoreTests/` with fixtures from `Fixtures/CubaseArchive/` |
| Shell kit, Vault runtime, every feature | `Tests/NikoMusicHubKitTests/`, one subfolder per area (`AppCoreTests`, `ProjectVaultRuntimeTests`, `FeatureArchiveBrowserTests`, …) |
| Sparkle wrapper | `Tests/AppUpdatesTests/` |
| Release tooling | `Tests/test_release_tooling.py` |
| The hard invariants the compiler cannot check | `Tests/NikoMusicHubKitTests/AppCoreTests/InvariantGuardTests.swift` (frozen; the only source-text test) |
| GUI | `script/e2e_user_smoke.sh` ([user-e2e.md](user-e2e.md)) |

Archive tests use the generated synthetic archive (`script/fixtures/generate_cubase_archive_fixtures.sh`) and never a real music folder. Vault tests build temporary roots (`FriendsWorkflowFixture`). A test waits for the event it needs (a job started, a store's own change callback), never for time; the shared waits are in `CoreTestSupport`'s `EventWaits.swift`.
