# Contributing

Niko Music Hub is a native macOS SwiftUI app (Swift 6, SwiftPM). Keep product code in Swift and archive access read-only. This page is the way in; it links to the detail.

## Reading order

1. **Build and run.** `./script/dev.sh run` builds `dist/NikoMusicHub.app` and runs a disposable isolated copy with its logs in the terminal. More: [docs/local-dev-flow.md](docs/local-dev-flow.md).
2. **The rules.** [AGENTS.md](AGENTS.md): the five hard invariants, what enforces each, and the engineering rules.
3. **The map.** [docs/architecture.md](docs/architecture.md): targets, entry points, state owners and the decisions behind them.
4. **The UI contract.** [docs/design-contract.md](docs/design-contract.md), before you touch a SwiftUI view.
5. **Project Vault.** [docs/vault-contract.md](docs/vault-contract.md), before you touch durability, authorization, recovery or restore.
6. Everything else: [docs/README.md](docs/README.md).

## Gates

```bash
./script/ci.sh                                   # link check, clean strict build, every test, release-script tests
NMH_STRICT_UI_E2E=1 ./script/e2e_user_smoke.sh   # drives two isolated copies of the real app through the fixture archive
./script/dev.sh check                            # both
```

- `ci.sh` generates the fixtures, then builds into an empty scratch path and fails on any warning, except SwiftPM's notices about a pinned dependency (for example `warning: 'sparkle': skipping cache due to an error`). The tests run from that same build, so `ci.sh` compiles once and leaves `.build` alone. The test classes run in up to four processes per test target, and the step fails unless every listed test ran. The release tooling tests run beside the build. Default CI runs the full suite; the live installer and downloader tests skip themselves unless opted in. Then it runs the recorder gate and the AX probe self-check, and reports the release tooling tests. SwiftPM downloads the pinned Sparkle when its cache is cold. `ci.sh --release` and `ci.sh --tsan` are the release gates; `--tsan` runs a focused suite. Verify live Vault behavior separately on disposable storage.
- Run both gates from an ordinary Terminal window. The smoke needs Accessibility and Screen Recording for that terminal and an unlocked screen ([docs/user-e2e.md](docs/user-e2e.md)). A background or low-priority shell can fail recorder timing tests on unchanged code.
- One gate runs at a time on a Mac. A second `ci.sh` or smoke, from any checkout, says which gate it waits for and starts when that one ends (`script/lib/gate_slot.sh`; `NMH_GATE_SLOT=off` skips the queue). Scoped `swift test --filter` runs do not queue. Both gates refuse to start with less than 5 GB free.
- For a scoped change, run the checks the change needs. Run both gates for integration and release work. A release also runs `script/release-all.sh` ([docs/release.md](docs/release.md)).

| Gate | Output |
| --- | --- |
| `./script/ci.sh` | stdout; redirect it (`./script/ci.sh > ci.log 2>&1`) to keep it |
| `./script/e2e_user_smoke.sh` | `.build/e2e-*.log`, `.build/e2e-*-ui.{txt,png}` |
| `./script/dev.sh run` | the terminal: the isolated copy's stdout and stderr |
| `script/release-all.sh` | `dist/release/` |

## The invariant guard

One test reads source text: `Tests/NikoMusicHubKitTests/AppCoreTests/InvariantGuardTests.swift`. It guards the hard invariants the compiler cannot (output admission, real `UserDefaults`, pinned helpers and Sparkle, warnings). It is frozen. When it fails, fix the code, not the check. A lower allow-list count or a tighter pattern is fine; a wider one needs the owner.

## Where to look when something breaks

| Flow | Start here |
| --- | --- |
| Launch | `NikoMusicHubMain` and `AppComposition.make()`; startup logs in the terminal of `dev.sh run` |
| Archive scan | `ArchiveScanOrchestrator`, `MusicArchiveScanner`; the scan summary line in the log |
| Tool run | the tool's view model, `ToolOutputDestination`, `JobRunner` ([architecture § How a tool runs its work](docs/architecture.md#how-a-tool-runs-its-work)) |
| Project Vault | `ProjectVaultOperationCoordinator`, `LiveProjectVaultRuntime`, the transfer journal ([vault-contract.md](docs/vault-contract.md)) |
| Quit | `HubTerminationCoordinator` ([architecture § Running work and quit](docs/architecture.md#running-work-and-quit)) |
| Release | the failing gate's message in the `release-all.sh` output ([release.md](docs/release.md)) |

Accessibility dumps use `script/ui_probe.swift`.

## Git hygiene

- Keep commits coherent and green. Do not push unless the task asks for it.
- Do not commit `.ai/runs/`, `.deslop/`, `.build/`, `dist/`, `DerivedData/`, `.DS_Store`, `.xcresult` or personal scan logs.
- GitHub Actions are not used; paste local gate results into a PR.
