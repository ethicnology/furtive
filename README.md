# furtive

Privacy first. No accounts. No Google services. Full access to your GPS sensor.

## Install

[Download the latest apk](https://github.com/ethicnology/furtive/releases/latest)

[<img src="assets/readme/badge_obtainium.png" alt="Get it on Obtainium" height="54">](https://apps.obtainium.imranr.dev/redirect?r=obtainium://add/https://github.com/ethicnology/furtive)

The Obtainium button opens on a device with [Obtainium](https://github.com/ImranR98/Obtainium) installed. Otherwise, add it manually: paste `https://github.com/ethicnology/furtive` as a GitHub source in Obtainium.

## Screenshots

<div align="center">

<table>
<tr>
<td><img src="assets/readme/recording.png" width="100%" /></td>
<td><img src="assets/readme/track_splits.png" width="100%" /></td>
</tr>
<tr>
<td><img src="assets/readme/activities.png" width="100%" /></td>
<td><img src="assets/readme/settings.png" width="100%" /></td>
</tr>
<tr>
<td><img src="assets/readme/permissions.png" width="100%" /></td>
<td><img src="assets/readme/offline_maps.png" width="100%" /></td>
</tr>
<tr>
<td><img src="assets/readme/preferences.png" width="100%" /></td>
<td><img src="assets/readme/whats_new.png" width="100%" /></td>
</tr>
</table>

</div>

## Build-time flags

- `PROTOMAPS_URL` — optional Protomaps-compatible style base; defaults to the keyless `https://maps.bullbitcoin.com/styles`. Use `PROTOMAPS_URL=none` for a tileless build.
- `PROTOMAPS_KEY` — optional key for a custom `PROTOMAPS_URL`; not sent to the default style base. A key compiled into a mobile app can be extracted from the published APK.
- `SHARE_VIEWER_URL` — canonical HTTPS base URL of the deployed live viewer.
  Defaults to `https://furtive.ethicnology.com/share/`.
- `SHARE_RELAYS` — optional comma-separated relay list. Defaults, in order, to `wss://relay.primal.net`, `wss://nostr.hifish.org`, and `wss://nostr.data.haus`. Existing links keep the relay list they were created with.

Turn off **Map tiles** in Preferences to use the map without style or tile requests. Recording and track display still work on a blank canvas.

## GPS signal loss

GPS stops working indoors (store, tunnel, deep urban canyon) while a
recording stays active. Furtive detects these outages from the fix cadence:
when the time since the last fix exceeds ~10× the recent median interval
(clamped to 30 s – 6 min), the gap is bracketed as a **signal lost** span —

- elapsed time is never rewritten; active duration, distance and pace
  simply exclude the outage,
- the map draws a dashed line across the unknown stretch instead of a
  solid straight line through buildings,
- the outage duration is reported on the activity detail screen,
- GPX files represent the gap as separate `<trkseg>` blocks (the GPX 1.1
  semantics for lost reception), both on export and import.

The path travelled during an outage is unknowable after the fact — for long
indoor breaks, pausing the recording manually remains the most accurate
option.

## Live tracking

The live-share control creates an end-to-end encrypted browser link and
publishes sampled, already-accepted recording points to the configured Nostr
relays. No account or long-term Nostr key is created, but relays see IP addresses
and timing. An optional password is derived with Argon2id and must be sent
separately from the link.

Pausing freezes the shared position at the last active fix; fixes captured while
paused are not published. The local recorder and map are unchanged.

The viewer and threat model live in [`apps/viewer/`](apps/viewer/) and
[`docs/SHARE-TRACKING.md`](docs/SHARE-TRACKING.md). On stop, the phone sends an
end update if online; without it, the viewer shows the last position aging.
A full process kill ends publication because the keys are never persisted;
recording resume remains independent.

On Android and iOS, the viewer can open the last known position in an external maps app.

## Development

The repository is a Dart pub workspace: `apps/app` is the Flutter
application, `apps/viewer` the static web viewer, and `packages/furtive_share`
the pure-Dart wire format and cryptography both of them share. One lockfile
resolves all three, and each declares what it may depend on in its
`module.yaml`.

Install Python 3.11 or newer and Node.js 18.1 or newer for `verify`. The viewer packager and its tests use only the Python and Node.js standard libraries; no npm install is needed.

Melos runs every task, defined in the `melos:` section of the root
`pubspec.yaml`. The scripts call `flutter` and `dart` from the PATH, so they
are identical in CI, which installs Flutter directly, and locally, where
`fvm exec` puts the version pinned in `.fvmrc` on the PATH:

```sh
fvm install                                  # once, installs the pinned SDK
fvm exec dart pub get --enforce-lockfile
fvm exec dart run melos bootstrap
fvm exec dart run melos run verify
```

`verify` is the main CI check: generation, ARB key parity across every
locale, module boundaries, the dependency graph, formatting, analysis with
`--fatal-infos`, the share-layer boundary, every member's tests with
coverage, the coverage floor, the viewer package and basemap regression tests, and both viewer packagings. The same CI job also uses the preinstalled Chrome to exercise the packaged viewer. After building with `viewer:build`, run it locally with `CHROME_BIN=/path/to/chrome node --test apps/viewer/test/viewer_browser_test.cjs` (using the pinned Dart SDK on `PATH`).
`fvm exec dart run melos run --list` shows the individual scripts; the
useful ones during development are `generate`, `analyze`, `test`,
`architecture` and `app`.

Generated sources — ARB output and drift code — are not committed. Run
`melos run generate` in a fresh clone, modify the generator inputs rather
than their output, and never edit a generated file.

The container build, the release artefacts and the dev container are Melos
scripts too: `apk`, `reproducible`, `devcontainer:create` and
`devcontainer:start`.

## Releases

`make apk` and `make aab` build non-interactively with the keyless basemap by default. Export any build-time overrides before calling Make or the Melos `apk` script.

Release artifacts are produced unsigned by Flutter (`signingConfig = null`
in `apps/app/android/app/build.gradle.kts`) and signed out-of-band with
`apksigner` / `zipalign`. Keystores never enter this repository — do
not add a `key.properties` or wire signing into Gradle.

## Reproducible builds

`fvm exec dart run melos run reproducible` verifies that two clean APK builds in the same pinned
container produce byte-identical output. The repository pins the major inputs:

- `debian:trixie@sha256:…` (multi-arch index digest, in `Containerfile.tools`)
- Flutter `3.50.4` via `.fvmrc`
- Android NDK / SDK / build-tools / JVM in `apps/app/android/gradle.properties`
- `pubspec.lock` enforced via `flutter pub get --enforce-lockfile`
- Gradle distribution, the FVM release asset, and Android command-line tools checksums
- `SOURCE_DATE_EPOCH = $(git log -1 --format=%ct)` passed to the container
  so Gradle/AGP/Kotlin emit deterministic timestamps

Verify locally with `fvm exec dart run melos run reproducible` (builds twice, compares
SHA-256, fails with a diffoscope hint on mismatch).

This is not a timeless guarantee across arbitrary future package mirrors:
Debian and Android SDK repositories can replace the versions selected by their
package managers. Release hashes remain the authority, and a third-party
verification should use the release's documented container image and inputs.

The default build has maps without a tile key. To compare against a release built with custom `PROTOMAPS_*` or `SHARE_*` settings, rebuild with the same effective settings as well as the same source and toolchain inputs. The reproducibility check compares two builds with the configuration of the invocation; it does not establish that either one matches a published APK.
