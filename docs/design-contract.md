# UI design contract

Binding. Read it before you touch a SwiftUI view. Review and measurement enforce it; no test reads the source text for these rules. To break a rule, change the rule here in the same commit. The owner's bar is "literally the same button positions, same cards, same heights" across pages. Do not eyeball alignment: measure it (§7).

## 1. Window anatomy

```
┌───────────┬──────────────────────────────────────────┬───────────┬───────────┐
│ ●●● [⊟]‹› │ (title row, 44pt, inside every column)   │           │  [⊟]      │
│ tools     │ content column                           │ inspector │ Output    │
│ sidebar   │ (flexible)                               │ (tools    │ Inbox     │
│ 240pt     │                                          │ only)     │ 240pt     │
│           │                                          │ 240pt     │ (toggle)  │
└───────────┴──────────────────────────────────────────┴───────────┴───────────┘
```

- No full-width title strip. Every column runs to the window top in its own material and reserves a 44pt title row (`HubShellLayout.titleBarHeight`). Nested rails read `hubTitleRowInset` and extend their material and seam through the row. The traffic lights and title controls float on the column tones, centred on `titleBarAxisY` (22pt). The window configurator moves the standard lights (delta-based, skipped in Full Screen) until the close button centres over the sidebar icon column (`trafficAxisX` = 31).
- Every chrome rail is `HubDesignSystem.Size.chromeRailWidth` (240) with `.hubChromeMaterial()`. Never a second width or a flat colour for a rail. The Output Inbox collapses below `540 + 2 × chromeRailWidth`; `toggleOutputInbox()` toggles the person's intent, not the width-derived state.
- Title-bar trailing inset equals the page side inset (16). Title-bar buttons are 26pt with 13pt glyphs in even 8pt groups (`HubShellTitleBarControls`); page-header actions stay 30pt / 14pt.
- Back and forward are `HubNavigationHistory`, shared by the shell and the archive. The board⇄list switch is one flipping icon in the title bar (`HubToolViews.titleBarAccessory(for:)`), never inside a page header.

### 1.1 Chrome material

Each chrome rail paints one bare `HubGlassBackdrop` = `HubVisualEffectView(.sidebar, .behindWindow)`, on every macOS version. Use the bare `.sidebar` material with no overlay and no `glassEffect`. A veil kills the colour bleed (measured against the Codex sidebar with a red sheet behind both). `glassEffect` is a lens that keeps the shapes behind the rail readable (the "see-through sidebar" bug). The rail tone therefore follows the backdrop. Column separation is the 1pt `Palette.separator` `shellDivider`. The window is a standard opaque window; inactive rails go flat through the material's `.inactive` state; Reduce Transparency uses opaque `Palette.sidebar`.

- The dark scale is a warm neutral: canvas 45/45/43, sidebar 51/52/49, surface 55/55/53, raised 70/70/68, separator 66/66/64. Light: 249 / 224 / 246 / 250 / 222.
- The selection pill (`Palette.selection`) is a translucent neutral (black 0.055 light, white 0.09 dark), so it keeps its step over whatever the rail shows. No sheen, rim or shadow. Every row label renders at full strength; the pill alone carries the state. Sidebar rows and inspector cells share it.
- Buttons stay flat (`HubPressableButtonStyle`, `.plain`, neutral fills). Apple's `.glass` styles are not used. Increase Contrast widens card strokes to 2pt; every token flips light, dark and high contrast through `HubDynamicColor`.
- Launch leaves no keyboard focus on the sidebar toggle.

### 1.2 Sidebar rhythm

Rows are `Spacing.navRowHeight` = 30 with a 2pt gap, mirrored by every inspector control (`hubInspectorRow`, `HubSegmentedChoice`). Row glyphs are `.monochrome`, `.system(size: 15, weight: .light)` in an 18pt frame, never `.hierarchical`. Captions are `ToolSidebarView.sidebarCaption`: `Typography.body()` in `Palette.textTertiary`, 10pt inner inset, 6 top + a 30pt bottom-aligned frame + 8 bottom between groups. The first caption sits directly under the 56pt title band so it shares the inspector's label keyline. `HubInspectorGroup` labels use the same style, 8pt above the control, 20pt between groups.

## 2. Keylines

Measured at the 1364×892 reference window, window-relative pt.

| element | x | y | size |
|---|---|---|---|
| app mark text (sidebar) | 16 | 66 | 26 tall, `sectionTitle` |
| page title (any page) | 257 (rail + 16 + 1 seam) | 66 | 26 tall, `screenTitle` |
| sidebar section header | 22 | 120 | 16 tall, `body` tertiary |
| sidebar nav row | 12 | 144 | 216 × 30 |
| inspector group label | 12 from rail edge | 120 | 16 tall, `body` tertiary |
| inspector control | 12 from rail edge | 144 | 216 × 30 |
| primary object (tool card, board columns) | 257 | 140 | height 168 |
| pinned primary action | 12 from rail edge | window − 16 − 32 | 216 × 32 |

The sidebar and the inspector are mirror images: same inset, row height, label keyline and group spacing (second caption at 194, second control at 218 on both). If one changes, the other changes.

## 3. One header

`HubPageHeader` is the only page header: a fixed 56pt band, `screenTitle` on a 30pt row, an optional one-line status, trailing 30pt icon actions spaced `controlGap`. Tool pages get it through `ToolHeaderBlock`; the board, the archive list and the Output Inbox use it directly. Never hand-roll a title with `.font(.system(size:))`.

## 4. Tool pages are `HubInspectorPage`

Every tool except the Archive Browser (BPM Tapper, WAV Converter, Audio Recorder, Downloader, Stem Separation) renders through `HubInspectorPage`. Copy `StemSeparationView.swift` for a new page and fill the slots:

- `header`: `ToolHeaderBlock(title:statusText:)`; status is empty when idle.
- `live`: actionable errors and recovery notices inside the scrolling content, never above the primary object. Idle pages have none.
- `primary`: the one bounded object, 168pt: drop zone, tap pad (with the 44pt `Typography.readout()` BPM), capture readout, URL entry card. Working progress and saved confirmations replace content inside it. Starting, finishing or cancelling work must not move the header, the primary bounds or the inspector actions. Show readable phases; raw helper logs stay out of the main interface. A running job is a `HubJobProgressRow`, never a hand-built `ProgressView`.
- `list`: scrolls (the scaffold wraps it); header and primary object stay pinned. A flat `HubListSection` (`HubListRow`, hairlines, a one-line `HubListEmpty`). Produced files go through `ToolOutputShelf`, which keeps the drag-to-DAW handoff.
- `inspector`: one `HubInspectorGroup(label) { control }` per option, in a fixed order. Two or more fixed options use `HubSegmentedChoice` (`columns:` for grids). Text fields, sliders, path readouts and popups use `.hubInspectorRow()` (30pt, flat). Nothing in an inspector changes height with state; conditional info goes in a tooltip or the left list. Hidden by owner decision until told otherwise: BPM multiplier, Downloader "Channel" mode, Stems "Experimental 6-stem".
- `action`: the primary `HubLabeledButton(style: .primary, expands: true)` first; secondaries (Stop, Cancel, Retry, Reset, Copy) after it as `.ghost, expands: true`. `HubPrimaryLastStack` pins the first child to the bottom, so the primary lands on the same pixel on every tool.
- Keys: `HubInspectorPage(…, primaryKey:, cancelKey:)` (`HubPageKey`) binds Return and Esc, only while the key is enabled and the page is visible. With no enabled cancel key the scaffold binds the shell's Esc (`HubShellEscape`), so a page declares a cancel key only when Esc must mean something else (the Converter's "Stop After Current Files", the recorder's Stop). Tool views never bind `.defaultAction` or `.cancelAction`; their key handlers and focus follow `hubToolIsActive`. A key handler decides at once and changes state with `.handledAfterViewUpdate { … }`, never a plain `.handled` (SwiftUI runs `onKeyPress` inside a view update).

## 5. Settings, board and selection

- Settings panes are grouped forms: a caption header above a card, rows inside (`SettingsRow` label and optional one-line description left, control flush right), `SettingsRowDivider` hairlines inset to the label, an optional footer caption. Few cards, many rows; never one card per setting; never a field surface nested in a card.
- The Settings window is fixed 744pt wide with the form column centred. `hubToolContentColumn`'s 680 cap includes its own horizontal padding (real content 648), so size any centring box to exactly 680. A failed save or refused choice (`saveErrorBanner`) is pinned below the form in a `.bar` strip on the same 648 keyline, because a save can fail from any row of a scrolled pane. The settings-load warning with "Repair Settings" stays at the top.
- Board songs are rows; the lane is the bounded object. A row shows the title only, 50pt tall, no fill or border at rest. The selected row takes the selection pill and the hovered row half of it. A `Palette.separator` hairline sits between rows, inset to the text (`ArchiveBoardCardView.rowInset`), none under the last row and none touching the selected row. The play glyph shows only on the hovered, selected and loaded row; elsewhere the button keeps its 32pt target and accessibility element. The drag image is the row itself on the selection pill.
- A drop is one calm motion at `ArchiveBoardMotion.move` (0.45 s): the image goes at release, both lanes' rows and the moved row's fade-in share the pace, and the moved row's pill fades out over 0.8 s. No flying copy: it read as busy. While dragging, a 2pt `Palette.accent` line shows where the song lands (0.12 s, hidden where nothing would change). A narrow collapsed lane keeps its width and only tints while a drag is over it, so a drop meant for Done does not land beside it.
- Archive selection and the persistent player: while paused or idle, selecting a song arms its main preview and updates the player without starting audio. A selected song without a preview clears the paused transport; deselecting keeps the last loaded track. Browsing during playback does not interrupt it; when playback pauses or finishes, the transport follows the selection. Recording blocks preview playback until capture ends and never resumes audio on its own. The player's Play resumes the armed preview. Space auditions a different selected song, even during playback. Every card Play auditions that card's own song through `ArchivePreviewSession`. For the same song, valid alternates and paused positions survive metadata edits; a rescan refreshes the title and replaces removed or changed previews.

## 6. Accent, copy, focus and shape

- One warm colour exists: `Palette.indicator` (terracotta `#CC7D5E` light, `#DB8D6C` dark) with `Palette.indicatorDeep` for hover and press. It goes only on toggles, sliders, progress bars, the one primary `HubLabeledButton` per page and running `StatusDot`s. Everything else is neutral. `Palette.accent` stays achromatic, and selection is never accent-tinted. A new surface that wants warmth is added to this list in the same commit.
- Copy: the title is the object; no subtitle unless it carries a constraint, scope or status. Helper text only for a constraint or format. An empty state is one line naming the missing object, as bare content (icon and text), never a card. Buttons are verb + noun. Banned: "Welcome to", "Manage your", "This page lets you", "Use this to", "Easily", "Simply". Counts go through `CountCopy.count` / `CountCopy.noun`, never `"\(n) songs"`.
- Every `.focusable()` pairs with `.focusEffectDisabled()`. The ring is `Palette.focus` (grey), drawn by the component, and for whole-pane focus only when `NSApp.isFullKeyboardAccessEnabled`.
- Zero system blue. No `.bordered*`, `.glass*`, segmented `Picker`, `Color.white` fills or `.roundedBorder` fields. Buttons share `Radius.button`; no `Capsule()`. Cards only for bounded objects with a role.
- A sheet sets a fixed width or a `minWidth`, never only `maxWidth` (AppKit's minimum-size pass otherwise wraps text at zero width). The sheet is the surface: no card or shadow around its content (`HubSetupView` is the reference). Big live numbers use `Typography.readout()` (44pt rounded, tabular). Text in a fixed slot fits without clipping.
- Views hand down values that do not change on every redraw ([architecture.md § Archive Browser](architecture.md#archive-browser)).

## 7. Verification loop

Verify by measurement, then by eye. Check every page with a full list, not an empty one (an empty fixture hid a column overflow that shipped: 28 stem results grew the column past the window). Seed the isolated suite's `output-inbox.json` with realistic rows. Check light and dark.

1. `swift build` and the relevant `swift test` filters.
2. Launch an isolated copy: `./script/dev.sh run`, or from your own script source `script/lib/app_lifecycle.sh`, call `nmh_prepare_isolated_app "$SUITE"` with a fresh suite, set `NIKO_MUSIC_HUB_FIXTURE_ROOT` and `NIKO_MUSIC_HUB_DRY_RUN_OPEN=1`, and launch `"$NMH_ISOLATED_APP_BINARY"` with `NIKO_MUSIC_HUB_SETTINGS_SUITE="$SUITE"`.
3. Resolve the PID with `nmh_running_dist_app_pids` (the exact isolated binary); never target the app by name.
4. Dump accessibility frames (window-relative) for the page with `script/ui_probe.swift` and compare them to §2. The window title is the selected tool's name.
5. Take a screenshot per page and look at it.
