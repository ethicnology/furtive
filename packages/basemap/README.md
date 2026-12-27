# basemap

Which basemap style the map should load, in the reader's language, or none
at all.

## When to use it

Call it when the map needs a style, and render whatever comes back —
including null.

## Example

```dart
final styleUrl = await GetMapStyleUrlUseCase().call();
// null → draw the track on a blank canvas.
```

## Owned and borrowed

Owned: the style URL, the label language derived from the UI locale and
narrowed to what the tile host actually serves, and the reachability check.
Borrowed: the settings, read through `preferences`; the user's choice about
tiles is theirs, not this module's.

`package:basemap/testing.dart` exposes the remote datasource so a test can
answer for the tile host instead of reaching it.

## Guarantees

The default style base is `https://maps.bullbitcoin.com/styles`. It needs no API key and offers light and dark styles in 19 label languages, with English as the fallback. Stored white, grayscale and black themes still load as light, dark and dark respectively without rewriting preferences.

Set `--dart-define=PROTOMAPS_URL=<custom-style-base>` to use a Protomaps-compatible host with all five themes and the full Protomaps label-language set. Set `--dart-define=PROTOMAPS_KEY=<key>` only if that custom host requires a key. A stray key is ignored for the default style base.

**Null is an answer, not a failure.** `--dart-define=PROTOMAPS_URL=none` builds without a basemap. Turning off **Map tiles** in Preferences has the same effect at runtime, with no style or tile requests. You can still record an activity and see the track on a blank canvas. Every tile request discloses the viewport to the tile host and can reveal current or past activity locations.

Dart validates the configured style before handing the URL to MapLibre. An unusable response surfaces as an error so the caller can fall back to a tileless map. A network outage still returns the URL so MapLibre can use cached resources.

The map label language follows the UI locale; there is no separate map language setting.

## Verification

`test/map_remote_data_source_test.dart` covers the keyless default, custom hosts with and without keys, theme and language normalization, tileless modes, style validation, outage fallback, and key redaction.
