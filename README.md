<p align="center">
  <img src="Resources/Brand/AppLogo-96.png" width="80" alt="Niko Music Hub">
</p>

<h1 align="center">Your songs. Back in reach.</h1>

<p align="center">
  <strong>Niko Music Hub</strong><br>
  A native Mac workspace for your music between sessions.<br>
  Find the project. Hear the bounce. Keep creating.
</p>

<p align="center">
  <a href="https://github.com/Niko96-dotcom/niko-music-hub/releases/latest"><strong>Download for Mac ↗</strong></a>
  &nbsp; · &nbsp; <a href="#a-place-for-every-stage">Explore the app</a>
  &nbsp; · &nbsp; <a href="CHANGELOG.md">What’s new</a>
</p>

<p align="center">
  <img alt="Latest release" src="https://img.shields.io/github/v/release/Niko96-dotcom/niko-music-hub?color=CC7D5E&label=release">
  <img alt="macOS 14.2 or later" src="https://img.shields.io/badge/macOS-14.2%2B-333431?logo=apple&logoColor=white">
  <img alt="Apple silicon" src="https://img.shields.io/badge/Apple_silicon-arm64-333431">
</p>

![Niko Music Hub’s native project board, with 24 demo songs organised across writing and production stages](docs/assets/board.png)

<p align="center"><sub>Real app screenshots with a synthetic demo library. Your music stays yours.</sub></p>

## A place for every stage

That idea from last month. The mix you sent for feedback. The project called “final” four times. Keep them within reach, without rearranging the folders your DAW depends on.

| Find your next session | Keep the work moving | Make room with care |
| --- | --- | --- |
| Browse Cubase and Ableton projects as a board or searchable library. Search titles, aliases, notes and collaborators. | Track songs from an early idea through production and feedback, and drag them into the order you want. Open the project version you need. | Optional Project Vault verifies archive copies, retains recovery records and restores projects when you need them. |

## Hear where you left off

Audition a bounce before opening a session. The persistent player follows you between pages. Compare two previews at the same elapsed position, choose a main preview, and keep project versions together. The song page shows the tempo and key it hears in the bounce, checks them against the project, and shows nothing when it is not sure.

![Song detail with its main Cubase project, version history, notes, and estimated tempo and key](docs/assets/song-detail.png)

<details>
<summary><strong>See preview comparison</strong></summary>

![Preview candidates and comparison controls](docs/assets/previews.png)

</details>

## The useful things around your DAW

Convert a bounce, capture system audio, download a reference, separate stems locally, or tap out a tempo. A shared Output Inbox keeps the resulting files ready to reveal or drag into your session.

<table>
<tr>
<td width="50%"><img src="docs/assets/converter.png" alt="WAV Converter with a converted and verified audio file"><br><strong>WAV Converter</strong><br>DAW-ready formats, sample rates and bit depths.</td>
<td width="50%"><img src="docs/assets/bpm-tapper.png" alt="BPM Tapper showing a tapped tempo of 124 BPM"><br><strong>BPM Tapper</strong><br>Find the pulse without leaving your workspace.</td>
</tr>
<tr>
<td><img src="docs/assets/downloader.png" alt="Downloader with format and destination controls"><br><strong>Downloader</strong><br>Bring references into a consistent output workflow.</td>
<td><img src="docs/assets/recorder.png" alt="Audio Recorder with duration and output controls"><br><strong>Audio Recorder</strong><br>Capture system audio directly into your output folder.</td>
</tr>
</table>

**Stem Separation** uses `demucs-mlx` locally. **Menu-bar access** opens your tools quickly. **Signed in-app updates** keep the installed app current.

## Built to respect your library

- **Read-only browsing.** Scanning, previews and project opening do not reorganise or rewrite music files.
- **Optional archival.** Project Vault is off by default. When you turn it on, marking a song Done copies its project to your archive folder and verifies the copy; the project stays on this Mac. Removing a project from this Mac always needs your confirmation, and restores keep the song's workflow stage. See the [Project Vault contract](docs/vault-contract.md).
- **Local workspace.** The index and settings live on your Mac. Downloads and optional helper installation use their respective network services.
- **One output destination.** Choose where produced files go; the default is `~/Music/Niko Music Hub/Inbox`.

## Install in a minute

**Apple silicon · macOS 14.2 or newer**

1. Get the DMG from the [latest public release](https://github.com/Niko96-dotcom/niko-music-hub/releases/latest).
2. Open it and drag **Niko Music Hub** into **Applications**.
3. Open the app. The **Set Up** window installs the helper tools with one click (**Install All**) and lets you pick your music folder. Both steps are optional and can be done later from **Help → Set Up Helper Tools…**.

Public releases are Developer ID signed and notarized. The release includes a SHA-256 checksum if you want to verify the download. Use **Niko Music Hub → Check for Updates…** for updates; automatic checks are configurable in **Settings → Updates**.

Helper tools: [yt-dlp](https://github.com/yt-dlp/yt-dlp) and [FFmpeg](https://ffmpeg.org) for downloading and some conversions, and [demucs-mlx](docs/user-guide-stem-separation.md) for stem separation. The app downloads them into its own folder (`~/Library/Application Support/Niko Music Hub/Tools`) and never needs Homebrew, Python, or Terminal. It checks every download: FFmpeg and demucs-mlx against SHA-256 checksums built into the app, yt-dlp against the checksum list signed by the yt-dlp project. Copies you already installed with Homebrew are used too.

[Installation guide](docs/install.md) · [Stem separation guide](docs/user-guide-stem-separation.md) · [Report an issue](https://github.com/Niko96-dotcom/niko-music-hub/issues)

---

## Build from source

```bash
git clone https://github.com/Niko96-dotcom/niko-music-hub.git
cd niko-music-hub
./script/dev.sh run        # builds dist/NikoMusicHub.app and runs an isolated copy of it
```

`./script/dev.sh run --real-defaults` opens the real app with your own settings instead; `./script/dev.sh check` runs every gate that matters. The two gates are:

```bash
./script/ci.sh              # link check, strict build, every test, release-script tests
./script/e2e_user_smoke.sh  # drives the real app through the fixture archive
```

New to the code? [`CONTRIBUTING.md`](CONTRIBUTING.md) gives the reading order, the gates and where to look when something breaks.

Tests run against a synthetic archive under `Fixtures/CubaseArchive/` — empty placeholder projects and near-silent mixdowns generated by `script/fixtures/generate_cubase_archive_fixtures.sh`. Never point tests at a real archive.

### Architecture

| Target | Role |
|---|---|
| `NikoMusicCore` | Pure Swift: scanning, indexing, search, preview ranking, the Project Vault engines, opening safety. No UI. |
| `NikoMusicHubKit` | The shell kit (`AppCore`: the closed tool list `HubTool`, settings, jobs, output inbox, design system), the Project Vault runtime, the archive browser and the independent tools (WAV Converter, Audio Recorder, Downloader, Stem Separation, BPM Tapper). |
| `AppUpdates` | Sparkle integration, isolated so nothing else links it. |
| `NikoMusicHub` | The app target: composition root, shell, menus, settings. |

Start with [`docs/architecture.md`](docs/architecture.md): targets, entry points, state owners and the decisions behind them.

### Releases

Releases are built locally and fail closed: a clean checkout pinned to one commit, every gate green, Developer ID signing, notarization, stapling, and a signed update feed verified against the key inside the shipped app — before a single byte is uploaded. See [`docs/release.md`](docs/release.md) and [`docs/update-feed.md`](docs/update-feed.md).

## Contributing

Issues and pull requests are welcome — see [`CONTRIBUTING.md`](CONTRIBUTING.md). Keep product code in Swift, keep archive access read-only, and run both gates before opening a PR. GitHub Actions are intentionally not used; the local gates are the source of truth.

## License

Niko Music Hub is **source-available, not open source**. The source is published so you can read it, audit it and build it for yourself; any other use needs a written agreement — see [`LICENSE`](LICENSE). Third-party components keep their own licenses, listed in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
