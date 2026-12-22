# In-app updates

Niko Music Hub updates itself with [Sparkle](https://sparkle-project.org) 2.11.0, pinned exactly in `Package.swift`. Only the `AppUpdates` target imports it. Updates travel through the same channel as manual downloads: the DMG on a GitHub Release.

## Contract

| Piece | Value |
|---|---|
| Feed URL | `https://github.com/Niko96-dotcom/niko-music-hub/releases/latest/download/appcast.xml` |
| Feed asset name | `appcast.xml`. Fixed, because `latest/download/` resolves by basename. |
| Enclosure | `NikoMusicHub-<version>.dmg` of the same release |
| Enclosure signature | EdDSA (ed25519), verified before extraction |
| Feed signature | EdDSA over the feed body (`SURequireSignedFeed`) |
| Checks | Automatic, every 24 h, on by default with no first-run prompt (Settings → Updates) |
| Architecture | One full `arm64` enclosure. Delta, extra, zero-architecture and multi-architecture feeds fail closed. |

The feed URL is a one-way door. Every installed build polls the URL it shipped with, forever. `nmh_update_feed_url` in `script/lib/app_lifecycle.sh` is its only definition; changing it strands the field.

## Keys

`SPARKLE_PUBLIC_ED_KEY` (repository root) holds the public key. It is embedded in the bundle as `SUPublicEDKey`. The private half lives only in the release owner's login Keychain (account `ed25519` by default; `NMH_SPARKLE_KEY_ACCOUNT` selects another) and is never committed, exported or passed on a command line.

```bash
.build/artifacts/sparkle/Sparkle/bin/generate_keys      # once: stores the private key, prints the public key
.build/artifacts/sparkle/Sparkle/bin/generate_keys -p   # read the public key back
```

Write the printed public key, and nothing else, into `SPARKLE_PUBLIC_ED_KEY`. Rotating the key strands every installed build, which trusts only the key it shipped with. Treat it as permanent.

## Fail-closed behavior

- No `SPARKLE_PUBLIC_ED_KEY`: the bundle ships with no `SUFeedURL` and no `SUPublicEDKey`, and the app reports that updates are unavailable instead of reading as up to date. A public release without a usable key fails.
- A debug bundle ships no live feed unless `NMH_UPDATE_FEED_URL` names one, so `./script/dev.sh run` and the E2E smoke never contact the feed.
- A launch with `NIKO_MUSIC_HUB_SETTINGS_SUITE` set (every isolated launch) disables the updater before Sparkle is constructed, so a test can never stage an install over the bundle it tests.
- A non-HTTPS feed URL is refused by the build script and by the app.
- `script/validate-update-feed.py` verifies both signatures against the public key read out of the candidate bundle itself, so a feed signed with the wrong key fails the release.
- `InvariantGuardTests` pins Sparkle exactly, keeps it inside `AppUpdates`, and requires a signed feed for a bundle that has an update key.

## Release integration

`script/release-all.sh` generates the feed after the DMG is signed, notarized and stapled, so the enclosure signature covers the published bytes. It then uploads the DMG, its `.sha256` and `appcast.xml`, downloads them again and validates the hosted feed where it landed ([release.md](release.md)). Release notes come from the dated `CHANGELOG.md` section and sit in the feed item as CDATA, so there is no release-notes URL to sign or keep in step.

## Testing an update round trip

Never point a test at the production feed: a test build that finds the real release tries to install it. Use a separate HTTPS feed and a throwaway key.

1. Make a throwaway Ed25519 key pair outside the Keychain (a 32-byte seed, base64, in a file; derive the public key with the `cryptography` module).
2. Build an older version pointed at your test feed, serve the feed and the DMG over HTTPS, then build a newer one into that feed:

```bash
NMH_SPARKLE_PRIVATE_KEY_FILE="/path/to/throwaway.key" \
NMH_UPDATE_FEED_URL="https://<test-host>/appcast.xml" \
NMH_SPARKLE_PUBLIC_ED_KEY="<public key of throwaway.key>" \
./script/release-all.sh --local-only
```

Public mode rejects all three variables. Label evidence from this round trip as test-feed evidence; it does not stand in for a production-feed round trip.

## Limits

- Sparkle's own window shows the download progress; the standard user driver exposes no byte counts, so the in-app status line names the version but no percentage.
- `generate_appcast` ships inside the pinned Sparkle package. A normal release build resolves it; run `swift package resolve` first only when you call the feed tooling alone. In public mode it may ask for Keychain access on first use.
- `validate-update-feed.py` needs the `cryptography` module for `/usr/bin/python3`. Without it the release fails; it never skips verification.
