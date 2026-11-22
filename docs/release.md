# Release

Niko Music Hub is a native macOS Swift package app. A release is one DMG with `NikoMusicHub.app`, built locally by one script, `script/release-all.sh`. It fails closed: every refusal prints one line and exits non-zero. GitHub Actions are not used; the local gates are the truth.

`VERSION` is the release version. `BUNDLE_ID` is the permanent app identity (`com.niko96.NikoMusicHub`). `RELEASE_ARCHITECTURES` is `arm64`: Apple silicon, macOS 14.2 or newer. Intel and universal builds are not supported until that file changes and the release is revalidated.

## Modes

```bash
./script/release-all.sh --local-only                    # all gates, ad-hoc signed DMG; no notary, no Keychain, publishes nothing
./script/release-all.sh --public --dry-run-publish      # everything up to publication; run it before you create the tag
git tag "v$(cat VERSION)" && git push origin "v$(cat VERSION)"
./script/release-all.sh --public --publish              # then a GitHub release of exactly three assets
```

`--public` needs exactly one of `--publish` and `--dry-run-publish`. The dry run signs, notarizes and staples the real artifacts and validates the signed feed. It accepts a missing `v<VERSION>` tag (an existing one must point at `HEAD`), so a fix found by the rehearsal costs a commit, not a moved tag. `--install-smoke` still parses and does nothing: the DMG install check always runs.

A local-only artifact is named `NikoMusicHub-<version>+<commit>.LOCAL-ONLY-UNSIGNED.dmg` and cannot publish. It skips feed generation unless `NMH_SPARKLE_PRIVATE_KEY_FILE` names a throwaway private key. For a local test feed, set `NMH_SPARKLE_PRIVATE_KEY_FILE` and its matching public key in `NMH_SPARKLE_PUBLIC_ED_KEY` ([update-feed.md](update-feed.md#testing-an-update-round-trip)). It never reads the Keychain.

## Prerequisites

- Apple silicon with macOS 14.2 or newer, and Xcode with Swift 6.x.
- Tools: `git`, `rg`, `swift`, `xcrun` (`notarytool`, `stapler`), `codesign`, `spctl`, `hdiutil`, `ditto`, `plutil`, `PlistBuddy`, `lipo`, `curl`, `shasum`, and `/usr/bin/python3` with the `cryptography` module (feed verification fails closed without it).
- A completely clean Git tree, untracked files included. Use `./script/dev.sh run` for dirty development builds.
- Public mode: `NMH_DEVELOPER_ID_APPLICATION` ("Developer ID Application: …"), `NMH_NOTARY_PROFILE` (made with `xcrun notarytool store-credentials`), the Sparkle private key in the login Keychain (account `ed25519`, or `NMH_SPARKLE_KEY_ACCOUNT`), and IPv4 access to GitHub, the live appcast, Apple's notary upload endpoint and SwiftPM dependencies. `--publish` also needs `gh` signed in and the tag on `origin` at `HEAD`.
- An unlocked screen: the E2E gate reads the app's windows through accessibility, which macOS withholds while the console is locked.

## What the script does

1. **Preflight.** It pins `HEAD`, then runs everything from a detached worktree of that exact commit, so a later change in your checkout cannot enter the artifact. The release metadata files must equal the commit's blobs. Public mode refuses these environment overrides: identity, version, bundle, key, feed URL, signing, dist and Git environment variables. It also refuses a stray local `v*` tag that is not on `origin`, a local `v<VERSION>` tag that does not resolve to `HEAD` (in both public modes; only the dry run accepts a missing tag), a publish whose matching tag on `origin` does not resolve to `HEAD`, notary credentials that do not answer, an unreachable notary endpoint, and a `CFBundleVersion` that does not exceed the highest `sparkle:version` on the live feed. `CFBundleVersion` is the commit count of `HEAD`, so build every release from the public history (this repository), never from the private archive or another clone, or Sparkle never offers the update.
2. **Release checks.** `release-version-verify.sh`, release-notes extraction (the dated current-version section of `CHANGELOG.md`) and `public-tree-hygiene.sh --public-release`.
3. **Gates.** `ci.sh`, then `NMH_STRICT_UI_E2E=1 e2e_user_smoke.sh`, then `ci.sh --release` and `ci.sh --tsan`.
4. **Build and sign.** A release-configuration bundle with the version, build ID and source commit. Public mode checks the Developer ID signature, secure timestamps, the app's Team ID and hardened runtime on every nested binary. Sparkle's helpers carry no entitlements. The app carries exactly `com.apple.security.device.audio-input`, which the recorder's Core Audio tap needs. Notarization retries a transport failure up to three times; a rejection is final and Apple's log is saved as `notary-<app|dmg>-<id>.json`. The app and the DMG are stapled and assessed with `spctl`.
5. **Package.** `NikoMusicHub-<version>.dmg` and its one-line `.sha256` (basename only). The script mounts the DMG, copies the app to an isolated folder and checks the exact build ID, release configuration, source commit, executable hash, architecture, `CFBundleVersion` and signature, never a copy in `/Applications`.
6. **Feed.** It generates `appcast.xml` after signing, notarizing and stapling, so the enclosure signature covers the published bytes. `script/validate-update-feed.py` checks both signatures against the `SUPublicEDKey` inside the candidate bundle, binds `sparkle:shortVersionString` and `sparkle:version` to the bundle, requires one full `arm64` enclosure and rejects deltas. See [update-feed.md](update-feed.md).
7. **Publish.** One new GitHub Release with exactly three assets: the DMG, its `.sha256` and `appcast.xml`. It refuses a pre-existing release and never overwrites an asset. The assets are re-hashed right before upload, then downloaded from the release and compared byte for byte, and the hosted feed is validated again. Release notes are the extracted changelog section.

Output defaults to `dist/release/` (log, DMG, checksum, feed, notary logs, `install-smoke-*`). `NMH_RELEASE_DIR` may select another child of `dist/` that no symlink leads to. `NMH_RELEASE_LOG` must stay inside the output directory. `Tests/test_release_tooling.py` covers the script's behavior with a disposable Git fixture and stubbed side effects (no network, no Keychain). `ci.sh` runs it.

## Version bump

1. Edit `VERSION`.
2. In `CHANGELOG.md`, rename `## Unreleased` to `## <version> - YYYY-MM-DD`. Extraction and `release-version-verify.sh` read only that dated heading.
3. Run `NMH_PREVIOUS_VERSION=<old> ./script/release-version-verify.sh`.
4. Run `./script/ci.sh` and `./script/e2e_user_smoke.sh`.

## After publishing

Install the update on your own Mac: apply it through the app's Sparkle update, or run a release-shaped install, `NMH_BUILD_CONFIGURATION=release NMH_SIGNING_IDENTITY="$NMH_DEVELOPER_ID_APPLICATION" ./script/dev.sh install`. An ad-hoc development build has its own permission identity and no hardened runtime, so it does not stand in for the signed build. Release acceptance is the gates above plus your own look at the installed app; the script no longer writes or requires an acceptance or approval record.

## Rules

- Never put credentials in scripts, docs, commits, release notes or shell transcripts. Use keychain profiles and environment variables. Never commit `.env`, `.p12`, `.pfx`, `.pem`, private keys, notary logs with credentials, build output or run logs.
- The update feed URL is permanent: installed builds poll the URL they shipped with.
- Protect release tags on GitHub before you publish: the local checks cannot stop a later privileged tag force-move.
- App Store review is not part of this path.
