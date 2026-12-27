import 'dart:convert';

import 'package:diagnostics/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:preferences/preferences.dart';

const defaultBasemapStyleUrlBase = 'https://maps.bullbitcoin.com/styles';

// Build-time configuration, injected via --dart-define rather than shipped as
// a .env asset. Configuration, not confidentiality: a --dart-define becomes a
// compile-time constant inside libapp.so, and `strings` recovers it from any
// published APK. A tile key the client must present to the provider cannot be
// secret in the first place — restrict it provider-side instead. The default
// styles are keyless; set PROTOMAPS_URL=none for an explicitly tileless build.
const _protomapsUrl = String.fromEnvironment(
  'PROTOMAPS_URL',
  defaultValue: defaultBasemapStyleUrlBase,
);
const _protomapsKey = String.fromEnvironment('PROTOMAPS_KEY');

/// Label languages published by the default basemap host.
const Set<String> bullMapStyleLabelLanguages = {
  'ar',
  'bg',
  'cs',
  'de',
  'el',
  'en',
  'es',
  'fa',
  'fi',
  'fr',
  'hi',
  'it',
  'ko',
  'pt',
  'ru',
  'tr',
  'uk',
  'vi',
  'zh-Hans',
};

String _normalizeBase(String base) =>
    base.trim().replaceFirst(RegExp(r'/+$'), '');

/// Themes offered by the configured basemap.
List<MapThemeEntity> selectableMapThemes({String? styleUrlBase}) =>
    _normalizeBase(styleUrlBase ?? _protomapsUrl) == defaultBasemapStyleUrlBase
    ? const [MapThemeEntity.light, MapThemeEntity.dark]
    : MapThemeEntity.values;

/// Adapts a stored theme without changing it in preferences.
MapThemeEntity normalizeSelectableMapTheme(
  MapThemeEntity theme, {
  String? styleUrlBase,
}) {
  if (_normalizeBase(styleUrlBase ?? _protomapsUrl) !=
      defaultBasemapStyleUrlBase) {
    return theme;
  }
  return switch (theme) {
    MapThemeEntity.light || MapThemeEntity.white => MapThemeEntity.light,
    MapThemeEntity.dark ||
    MapThemeEntity.grayscale ||
    MapThemeEntity.black => MapThemeEntity.dark,
  };
}

/// BCP-47 codes supported by Protomaps v5 (docs.protomaps.com/basemaps/localization).
/// The default basemap host serves only [bullMapStyleLabelLanguages].
const Set<String> protomapsSupportedLanguages = {
  'ar',
  'bg',
  'zh-Hans',
  'zh-Hant',
  'hr',
  'cs',
  'da',
  'nl',
  'en',
  'et',
  'fi',
  'fr',
  'de',
  'el',
  'he',
  'hi',
  'hu',
  'id',
  'ga',
  'it',
  'ja',
  'ko',
  'lv',
  'lt',
  'mt',
  'mr',
  'ne',
  'no',
  'fa',
  'pl',
  'pt',
  'ro',
  'ru',
  'sk',
  'sl',
  'es',
  'sv',
  'tr',
  'uk',
  'ur',
  'vi',
};

/// Resolve the best Protomaps label language for the given locale tag, or
/// for the device locale when [userLocaleTag] is null. Falls back to 'en'
/// when no match exists. Special-cases Chinese: a bare 'zh' maps to
/// 'zh-Hans' (simplified), which has the wider speaker base.
String resolveMapLabelLanguage(String? userLocaleTag) {
  final tag =
      userLocaleTag ?? PlatformDispatcher.instance.locale.toLanguageTag();
  if (protomapsSupportedLanguages.contains(tag)) return tag;
  final subtags = tag.split(RegExp(r'[-_]'));
  final lang = subtags.first;
  if (lang == 'zh') {
    const traditionalSubtags = {'hant', 'tw', 'hk', 'mo'};
    final isTraditional = subtags
        .skip(1)
        .takeWhile((subtag) => subtag.length > 1)
        .any((subtag) => traditionalSubtags.contains(subtag.toLowerCase()));
    return isTraditional ? 'zh-Hant' : 'zh-Hans';
  }
  if (protomapsSupportedLanguages.contains(lang)) return lang;
  return 'en';
}

class MapRemoteDataSource {
  /// [clientFactory], [apiKey] and [styleUrlBase] default to the real HTTP
  /// client and the compile-time `--dart-define` values, so production call
  /// sites stay `MapRemoteDataSource()`.
  ///
  /// Tests can validate style JSON without contacting the configured tile host.
  ///
  /// A factory rather than a client instance: each request closes its client
  /// when done, so a single injected instance would be unusable after the first
  /// call.
  MapRemoteDataSource({
    http.Client Function()? clientFactory,
    String? apiKey,
    String? styleUrlBase,
  }) : _newClient = clientFactory ?? http.Client.new,
       _apiKey = apiKey ?? _protomapsKey,
       _styleUrlBase = (styleUrlBase ?? _protomapsUrl).trim();

  final http.Client Function() _newClient;
  final String _apiKey;
  final String _styleUrlBase;

  /// Resolves the basemap style URL to hand to the renderer, or null to render
  /// tile-less.
  ///
  /// Returns a URL rather than a parsed style because MapLibre Native fetches
  /// and parses the style itself. The configured style is therefore used
  /// verbatim — no `text-field` rewriting, no hand-rolled sprite pipeline.
  ///
  /// The style is still fetched once here purely to validate it. That looks
  /// redundant (the native SDK will fetch it again, though its HTTP cache
  /// usually absorbs that) and it is deliberate: maplibre 0.3.5 emits no
  /// style-load-failure event, so an expired key or a captive portal would
  /// otherwise leave a silent blank map with no way to detect it. Validating in
  /// Dart lets the caller fall back to a tileless map if the style is unusable.
  /// Drop this once upstream exposes a failure event.
  Future<String?> getStyleUrl({
    MapThemeEntity theme = MapThemeEntity.light,
    String? userLocaleTag,
    bool tilesEnabled = true,
  }) async {
    // A build-time disable or the Preferences opt-out must stop even the
    // validation request. Tile requests disclose the viewport to the host.
    if (!tilesEnabled) {
      logs.warning('getStyleUrl: map tiles disabled in preferences');
      return null;
    }
    final normalizedBase = _normalizeBase(_styleUrlBase);
    if (normalizedBase.isEmpty || normalizedBase.toLowerCase() == 'none') {
      logs.warning('getStyleUrl: map tiles disabled by PROTOMAPS_URL');
      return null;
    }

    final base = Uri.parse(_styleUrlBase);
    final isBullBasemap = normalizedBase == defaultBasemapStyleUrlBase;
    final isDefaultHost =
        base.host == Uri.parse(defaultBasemapStyleUrlBase).host;
    if (isDefaultHost && _apiKey.isNotEmpty) {
      logs.warning(
        'getStyleUrl: ignoring PROTOMAPS_KEY for the default basemap',
      );
    }
    final resolved = resolveMapLabelLanguage(userLocaleTag);
    final lang = isBullBasemap && !bullMapStyleLabelLanguages.contains(resolved)
        ? 'en'
        : resolved;
    final effectiveTheme = normalizeSelectableMapTheme(
      theme,
      styleUrlBase: normalizedBase,
    );
    final basePath = base.path.replaceFirst(RegExp(r'/+$'), '');
    var styleUri = base
        .replace(path: '$basePath/${effectiveTheme.name}/$lang.json')
        .removeFragment();
    if (isDefaultHost && base.queryParametersAll.containsKey('key')) {
      styleUri = styleUri.replace(
        queryParameters: {...base.queryParametersAll}..remove('key'),
      );
    } else if (!isDefaultHost && _apiKey.isNotEmpty) {
      styleUri = styleUri.replace(
        queryParameters: {...base.queryParametersAll, 'key': _apiKey},
      );
    }
    final styleUrl = styleUri.toString();
    logs.info('getStyleUrl: validating style ${_redactKey(styleUrl)}');

    final Object? styleJson;
    try {
      final styleText = await _httpGet(styleUrl);
      styleJson = await compute(jsonDecode, styleText);
    } on MapStyleUnreachable catch (error) {
      // Unreachable now is not the same as unusable. The validation below
      // exists because maplibre reports no style-load failure, so a bad key
      // or a captive portal would otherwise leave a blank map indistinguish-
      // able from the deliberate tileless one. A flat network outage is a
      // third thing: the renderer keeps the style document and the tiles it
      // already fetched in its ambient cache, and handing it this URL lets it
      // draw the map the user already has. Refusing would discard a map that
      // is sitting on the device.
      logs.warning('getStyleUrl: unvalidated, host unreachable ($error)');
      return styleUrl;
    } on FormatException {
      // A parse error can include the response body, which may echo the key.
      throw 'Protomaps style is not valid UTF-8 JSON: ${_redactKey(styleUrl)}';
    }
    if (styleJson is! Map<String, dynamic>) {
      throw 'Protomaps style is not a JSON object: ${_redactKey(styleUrl)}';
    }
    // A 200 carrying a JSON object that is not a style would still leave the
    // native SDK blank, so check the one field that must be there.
    if (styleJson['layers'] is! List) {
      throw 'Protomaps style has no layers: ${_redactKey(styleUrl)}';
    }
    logs.info(
      'getStyleUrl: style valid (${(styleJson['layers'] as List).length}'
      ' layers)',
    );
    return styleUrl;
  }

  // Transport exceptions can include the URL or quote the decoded key in
  // their message. Redact the known value before matching query parameters.
  String _redactKey(String text) {
    if (_apiKey.isNotEmpty) {
      text = text
          .replaceAll(Uri.encodeQueryComponent(_apiKey), '***')
          .replaceAll(Uri.encodeComponent(_apiKey), '***')
          .replaceAll(_apiKey, '***');
    }
    return text.replaceAllMapped(
      RegExp(r'([?&]key=)[^&#\s),]*'),
      (match) => '${match[1]}***',
    );
  }

  // Cap every map resource fetch (TileJSON, style, sprites, tiles) so a hung
  // Protomaps connection can't leave the map-setup future pending forever.
  // Matches the trace source's timeout.
  static const _httpTimeout = Duration(seconds: 30);

  /// Metadata fetches (style JSON, TileJSON, sprite atlas) are small; bound
  /// them so a hostile/misbehaving response can't exhaust memory. Tiles proper
  /// go through NetworkVectorTileProvider and aren't covered here.
  static const _maxResponseBytes = 16 * 1024 * 1024;

  Future<Uint8List> _httpGetBytesCapped(String url) async {
    final client = _newClient();
    try {
      final request = http.Request('GET', Uri.parse(url));
      final http.StreamedResponse response;
      try {
        response = await client.send(request).timeout(_httpTimeout);
      } on Object catch (error) {
        // Transport-level: no DNS, no route, no answer. Distinguished from an
        // HTTP status or a malformed body because only this one says nothing
        // about whether the style is good — just that the network is gone.
        throw MapStyleUnreachable(_redactKey(error.toString()));
      }
      if (response.statusCode != 200) {
        throw 'HTTP ${response.statusCode} fetching ${_redactKey(url)}';
      }
      final declared = response.contentLength;
      if (declared != null && declared > _maxResponseBytes) {
        throw 'Response too large ($declared B) fetching ${_redactKey(url)}';
      }
      final chunks = <List<int>>[];
      var total = 0;
      try {
        await for (final chunk in response.stream.timeout(_httpTimeout)) {
          total += chunk.length;
          if (total > _maxResponseBytes) {
            throw 'Response too large (> $_maxResponseBytes B) fetching '
                '${_redactKey(url)}';
          }
          chunks.add(chunk);
        }
      } on String {
        // The cap above, which is about the document and not the network.
        rethrow;
      } on Object catch (error) {
        // A connection that dies after the headers is the same outage as one
        // that never connected, and says just as little about whether the
        // style is usable. Only client.send was treated that way, so losing
        // the signal mid-body made the map fall back to tileless even with
        // the whole area downloaded.
        throw MapStyleUnreachable(_redactKey(error.toString()));
      }
      return Uint8List.fromList(chunks.expand((c) => c).toList());
    } on MapStyleUnreachable {
      rethrow;
    } on Object catch (error, stack) {
      // Every message thrown above is redacted where it is built. A transport
      // failure is not built here at all: `http` raises its own
      // ClientException carrying `uri=<the full URL>`, key included, and this
      // application exports its logs — so a DNS failure put the key in clear
      // on the line beside one that read `key=***`.
      //
      // Redacting whatever escapes is the fix rather than redacting at each
      // throw site, because the leak came precisely from the one error this
      // file does not construct. The stack trace is preserved; only the
      // message is rewritten.
      Error.throwWithStackTrace(_redactKey(error.toString()), stack);
    } finally {
      client.close();
    }
  }

  Future<String> _httpGet(String url) async =>
      utf8.decode(await _httpGetBytesCapped(url));
}

/// The tile host could not be reached at all — no DNS, no route, no answer.
///
/// Separate from every other failure this file reports, because it is the only
/// one that says nothing about whether the style itself is usable. A bad key
/// or a malformed document means the map will never draw; an outage means it
/// may already be on the device, in the renderer's cache.
class MapStyleUnreachable implements Exception {
  const MapStyleUnreachable(this.message);

  final String message;

  @override
  String toString() => message;
}
