# Documentation index

Every live document, with when to read it. A live document describes current behavior or a current rule and changes in the same commit as what it describes. `script/check-doc-links.py` (run by `./script/ci.sh`) fails on a broken relative link or anchor. New to the code? Read [../CONTRIBUTING.md](../CONTRIBUTING.md) first.

## Build, rules and architecture

- [../CONTRIBUTING.md](../CONTRIBUTING.md): reading order, gates, where to look when something breaks.
- [../AGENTS.md](../AGENTS.md): the rulebook. The five hard invariants and what enforces each. Read it before any change.
- [architecture.md](architecture.md): targets, entry points, state owners, the rules each owner keeps and the decisions behind them. Read it before a structural change.
- [design-contract.md](design-contract.md): the binding UI contract. Read it before you touch a SwiftUI view.
- [vault-contract.md](vault-contract.md): Project Vault durability, authorization, recovery, restore and song folders. Read it before you change anything that moves, verifies or removes a project.
- [local-dev-flow.md](local-dev-flow.md): `script/dev.sh`, isolated runs, installs.
- [user-e2e.md](user-e2e.md): the XCTest user flows and the GUI smoke. Read it when `script/e2e_user_smoke.sh` fails.
- [../Fixtures/CubaseArchive/README.md](../Fixtures/CubaseArchive/README.md): the synthetic test archive.

## Release

- [release.md](release.md): the fail-closed local release pipeline.
- [update-feed.md](update-feed.md): Sparkle, the signed feed and its keys.
- [../CHANGELOG.md](../CHANGELOG.md), [../THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md): records the release scripts read.

## For users

- [install.md](install.md): install, first launch, updates, uninstall.
- [user-guide-stem-separation.md](user-guide-stem-separation.md): Stem Separation as a person sees it.
