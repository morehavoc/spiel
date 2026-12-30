# Releasing Spiel

The official build is the same source compiled with `-DOFFICIAL_BUILD` (14-day trial,
then a Gumroad license), signed with a Developer ID, notarized, shipped as a DMG on
GitHub Releases, and updated by Sparkle. A plain source build has no license gate.

## Releases run on GitHub Actions

`.github/workflows/release.yml` does the whole release when a GitHub pre-release is
published: selftest, build with `-DOFFICIAL_BUILD`, Developer ID signing in a throwaway
keychain, notarization with an App Store Connect API key, DMG, Sparkle appcast, and
both files attached to the release. Nobody signs on a Mac.

### One-time setup: repository secrets

The four Apple secrets are the same values Margins uses (margins-v2 `docs/releasing.md`
steps 1–2: the Developer ID `.p12` and the `AuthKey_<id>.p8`).

- `APPLE_CERTIFICATE`: `base64 -i margins-developer-id.p12`
- `APPLE_CERTIFICATE_PASSWORD`: its export password
- `APPLE_API_KEY_ID`, `APPLE_API_ISSUER`: the App Store Connect key's ids
- `APPLE_API_KEY`: `base64 -i AuthKey_<id>.p8`
- `SPARKLE_PRIVATE_KEY`: the Sparkle EdDSA private key (below)
- `GUMROAD_PRODUCT_ID`: the product's id (Gumroad → product → License key block; turn on
  "Generate a unique license key per sale")
- `SPIEL_PURCHASE_URL`: the product page

If either Gumroad secret is empty the release fails and nothing is built. A build
without the license gate takes the repository variable `SPIEL_UNLICENSED=true`
(Settings → Secrets and variables → Actions → Variables).

Activation allows 2 Macs per key (Gumroad's `uses` count). To free a seat, decrement
uses or disable the key in Gumroad; a disabled, refunded or charged-back key stops
working after two weekly checks.

**Sparkle update key.** Generated on jaws-mini (2026-10-03): login keychain account
`spiel`, backup `~/.spiel-secrets/sparkle_ed25519_private.txt` (0600). The public key is
`SUPublicEDKey` in `scripts/bundle.sh`. Installed copies accept only updates signed with
it. Keep a copy in 1Password; never commit it or put it on the NAS.

## Two update bands: Dev and Stable

- **Dev** gets every release straight away, before it is tested.
- **Stable** gets a version when Christopher promotes it, after testing it on Dev. It is the
  same build: same files, same signatures, nothing rebuilt.

Each Mac picks its band in **Settings → Updates**. Stable is the default for every copy, old
and new; About shows "(Dev)" on Dev.

How it works, all on GitHub Releases:

| | Stable | Dev |
|---|---|---|
| on GitHub | the release marked **Latest** | a **pre-release** |
| feed the app reads | `releases/latest/download/appcast.xml` | `releases/download/dev-feed/appcast.xml` |
| download | `releases/latest/download/Spiel.dmg` (website, Gumroad) | the DMG on that release |
| changed by | Promote to Stable | every release |

GitHub never makes a pre-release "latest", so a Dev release can't reach the addresses that every
copy before bands, the website and Gumroad use. `dev-feed` is one permanent pre-release that only
holds the Dev feed: don't delete it or make it a full release. `scripts/bands.sh` does all of this;
`scripts/test-bands.sh` tests it against a stand-in for GitHub.

### Release (to Dev)

1. Bump `Sources/SpielCore/Version.swift` (`short` and `build`) on main. Both must be higher than
   in every version built before, also one that is only on Dev; the workflow checks this twice.
2. Publish a **pre-release** tagged `v<version>` on that commit:

       gh release create v<version> --prerelease --target main --title "Spiel <version>" --notes "…"

3. The workflow attaches `Spiel-<version>.dmg`, the same DMG as `Spiel.dmg`, and `appcast.xml`,
   then points the Dev feed at it.

Forgot `--prerelease`? GitHub makes the release "latest" at once, and the Stable addresses 404
because it has no files yet. The workflow's first job (`guard`, under a minute) makes it a
pre-release and puts the last finished Stable release back. No copy can update in between, but the website's
download fails for that minute.

A release that has its `appcast.xml` is finished and is never built again, on either band: bump the
version instead. If only the last job (`dev-feed`) failed, use **Re-run failed jobs**.

Builds take turns, and so do the Dev feed and Promote (`concurrency` with `queue: max`: waiting jobs
are not cancelled). actionlint up to 1.7.12 doesn't know `queue` yet and reports it.

### Promote to Stable

GitHub → Actions → [Promote to Stable](https://github.com/morehavoc/spiel/actions/workflows/promote.yml)
→ **Run workflow** → the version, e.g. `2.13.0`. Or:

    gh workflow run promote.yml -R morehavoc/spiel --ref main -f version=2.13.0

It checks that the release is complete and its DMG matches its signature, makes it "latest", and
checks that the public addresses serve those files. Any version from Dev can be promoted, not only
the newest, but never one older than Stable has.

A red run doesn't always mean nothing happened: the last checks run after Stable has moved. The run's
last error says so when Stable already points at the version. Running it again is safe.

### Switching, and bad releases

No copy ever installs an older version.

- **Stable → Dev:** checks at once and offers the newer Dev version.
- **Dev → Stable:** a copy that is ahead keeps its version until Stable passes it; Settings says
  so. An update that was already downloaded from Dev and is waiting for Quit still installs. To go
  back at once, install `releases/latest/download/Spiel.dmg` by hand.
- **A bad Dev release:** release a higher version with the fix. Stable is not affected. If the bad
  one was promoted, promote the fix too.

### Locally

`scripts/release.sh` still runs the same pipeline on a Mac with a Developer ID in the
keychain and a `spiel-notary` notarytool profile (`--publish` tags and releases to
Dev from there; the workflow it triggers then stops at its guard, because the files are already there). `scripts/release.sh --dry-run` runs everything with the self-signed "Spiel Dev
Signing" identity and skips notarization and publishing.

## Building on jaws-mini

SwiftPM's binary-artifact download hangs on this Mac (curl works). If a fresh checkout
stalls at `Downloading binary artifact`, fetch the zip with curl and serve it to a
SwiftPM mirror on localhost, or copy `.build/artifacts` from a checkout that has it.
Delete `.swiftpm/configuration/mirrors.json` afterwards.

## iPhone (Spiel Listen) → TestFlight

`.github/workflows/testflight.yml` runs on a tag `ios-v*` (e.g. `ios-v0.2.0-2`) or by hand from the
Actions tab. It archives unsigned, then Xcode's cloud signing signs for App Store distribution and
uploads. Secrets: `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY` (base64 of the .p8) — an **Admin** team key
("Spiel GitHub"), separate from the Developer-role notarization key. Build number = 100 + run number;
the marketing version is `CFBundleShortVersionString` in `native/ios/project.yml`.
