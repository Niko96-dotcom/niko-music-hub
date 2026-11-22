# Niko Music Hub — Agent Rules

The one rulebook, for agents and people. Reading order: [CONTRIBUTING.md](CONTRIBUTING.md). All docs: [docs/README.md](docs/README.md).

## Mission

**Niko Music Hub** is a shipped native macOS SwiftUI app (release version in `VERSION`) with the outside-Cubase production tools, a Cubase and Ableton archive browser and Project Vault. Work on it as a maintained product: extend and harden the existing modules; do not re-bootstrap. Do not put Electron, React, TypeScript or Python runtime code in the product; port behavior into Swift.

## Hard invariants

Never weaken one. A change that would stops and goes to the owner.

1. Real Cubase/music archives stay strictly read-only outside an explicit, user-confirmed Project Vault transfer (`PathSafety`, `ToolOutputGuard`).
2. Project Vault never deletes an active project without verified durability and explicit user authorization; launch recovery never deletes.
3. Dev/test/E2E launches never touch the user's real `UserDefaults` or real music folders.
4. Release builds ship clean, signed/notarized, with verified Sparkle updates and pinned helper binaries.
5. Zero compiler warnings, Swift 6 strict concurrency, native macOS only.

What enforces each one:

| # | Enforced by |
| --- | --- |
| 1 | `ReadOnlyArchivePolicy`, `PathSafety`, `ToolOutputGuard`, `ToolOutputDestination` (their behavior tests: `ReadOnlyArchivePolicyTests`, `PathSafetyTests`, `ToolOutputDestinationTests`). `InvariantGuardTests`: `testOnlyToolOutputGuardUsesOutputWriteGuard`, `testToolRunsGetTheirGuardFromToolOutputDestination`, `testNoWriterPassesTheBrowseListOrNothingAsProtection`, `testNoNewTryOptionalSettingsLoads`. Tests that touch archives use fixtures. |
| 2 | The written rules in [docs/vault-contract.md](docs/vault-contract.md); the checked state writers (`state` and `phase` are `private(set)`; `ProjectVaultStateMachine`, `VaultRestorePhase`); the durability barrier and engine tests: `LocalVaultDurabilityTests`, `LocalVaultDurabilityFaultTests`, `LocalVaultTransferEngineTests`, `LocalVaultRestoreEngineTests`, `VaultCrashWindowTests`. |
| 3 | `InvariantGuardTests`: `testOnlyTheCompositionRootReadsRealUserDefaults`, `testScriptsLaunchTheAppOnlyInAnIsolatedSuite`, `testE2ESmokeLaunchesTheExactIsolatedBinaryAndProvesTheRealPreferencesUnchanged`, `testDeveloperCheckRunsTheStrictSmoke`. `IsolatedAppLaunch` and `IsolatedAppLaunchTests`. Store initializers have no `.standard` default; tests use `InMemoryPreferenceStore` or `UserDefaults(suiteName:)`. |
| 4 | `InvariantGuardTests`: `testHelperDownloadsUseNoMovingLink`, `testSparkleIsPinnedExactlyAndOnlyAppUpdatesUsesIt`, `testABundleWithAnUpdateKeyRequiresASignedFeedAndNoKeyTurnsUpdatesOff`, `testTheFeedValidatorVerifiesTheEnclosureAndTheSignedFeedWithTheBundleKey`. `HelperToolPinsTests`, `YtDlpSigningKeyTests`. `script/release-all.sh` with `Tests/test_release_tooling.py` ([docs/release.md](docs/release.md)). |
| 5 | `InvariantGuardTests`: `testEveryTargetBuildsWithWarningsAsErrors`, `testCIFailsOnAnyWarningInACleanBuild`. `strictSwiftSettings` in `Package.swift`, and `./script/ci.sh`, which builds clean and fails on any printed warning except SwiftPM's pinned-dependency notices. |

`Tests/NikoMusicHubKitTests/AppCoreTests/InvariantGuardTests.swift` is frozen and is the only source-text test. A lower allow-list count or a tighter pattern is fine. A wider one needs the owner. A failure means fix the code, not the check.

## Product boundaries

- Native macOS app, Swift 6.x, SwiftUI with AppKit where useful. Apple silicon, macOS 14.2 or newer.
- Local-first and read-only toward music archives by default. Never rename, move, delete or rewrite real Cubase or music files outside an explicit, user-confirmed Project Vault transfer.
- Tests that touch archives use fixtures. Never run a destructive case on real music data.
- GitHub Actions are not configured. The local gates are the source of truth.

## Architecture

Four source targets: `NikoMusicCore` → `NikoMusicHubKit` → `AppUpdates` → `NikoMusicHub` (the app). `NikoMusicHubKit` holds `AppCore` (the shell kit), `ProjectVaultRuntime` and one folder per feature. Features stay independent of each other (the one allowed edge is Stem Separation → Downloader), and `AppCore` holds no feature code. The compiler no longer enforces those edges, so review does. Start with [docs/architecture.md](docs/architecture.md); read it before a structural change, and change it in the same commit as a target, an edge, a state owner or a main flow. UI rules: [docs/design-contract.md](docs/design-contract.md), binding, read it before you touch a SwiftUI view.

- Each rule and each piece of state has one owner. Put the check, its comment and its test with that owner.
- Pass collaborators in through an initializer, `ToolContext` or a host struct; the composition (`AppComposition.make()`) builds them. No `.shared` singletons, no `ProcessInfo` reads outside `MusicHubRuntimeEnvironment`, no `NotificationCenter` routing.
- A new protocol, wrapper or option must hide more than it adds. A protocol needs a production and a test adapter.
- Split by responsibility, not by file size.
- Swift idioms: `@MainActor` view models, actors for shared mutable state, `Sendable` values, enums over flags, `throws` for a refusal.
- Every count in a string goes through `CountCopy.count` / `CountCopy.noun`. A caller that registers Undo, queues Vault work or reports success branches on `MetadataCommitOutcome`.

## Gates

```bash
./script/ci.sh                                   # link check, clean strict build, all tests, release-script tests
NMH_STRICT_UI_E2E=1 ./script/e2e_user_smoke.sh   # drives two isolated copies of the real app
./script/dev.sh check                            # both
```

For a scoped change, run the checks the change needs; repeat them only after new changes or a failure. A docs-only change needs `/usr/bin/python3 -I script/check-doc-links.py`. Run `ci.sh` and the smoke from a Terminal window, and run both for integration and release work. `ci.sh --release` and `ci.sh --tsan` are release gates. The ordinary workflow, logs and limits: [CONTRIBUTING.md](CONTRIBUTING.md).

## Release

`VERSION` is the release version and `BUNDLE_ID` the permanent app identity. A release is local and fails closed: `script/release-all.sh` ([docs/release.md](docs/release.md)). In-app updates use Sparkle, pinned exactly and isolated in `AppUpdates`. `SPARKLE_PUBLIC_ED_KEY` holds the public key; the private half stays in the release owner's Keychain. The feed URL in `nmh_update_feed_url` is permanent. A build without a key, or a debug build without an explicit `NMH_UPDATE_FEED_URL`, ships with updates disabled ([docs/update-feed.md](docs/update-feed.md)). Never fabricate a passed check or an approval.

## Working approach

Work from the request, the current source, Git state and test evidence. `.planning/`, `.ai/`, `.codex/` and `.cursor/` are local working state: gitignored, never part of the public tree. Preserve unrelated work.

## Git rules

- Keep commits coherent. Commit only green local states.
- Do not push unless the prompt or user asks.
- Do not commit `.deslop/`, build output, `DerivedData/`, `.DS_Store` or personal scan logs.
