import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:preferences/preferences.dart';
import 'package:basemap/testing.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';

/// Coverage for basemap resolution.
///
/// This file shrank a lot when rendering moved to MapLibre Native, and that is
/// the point: the data source no longer parses the Protomaps style at all, so
/// the sprite index, the TileJSON, the per-source zoom bounds and the
/// `text-field` rewriting are gone along with the tests that guarded them. The
/// style is now consumed verbatim by the renderer.
///
/// One deleted guard deserves a note rather than silent removal. The old code
/// appended the API key to URLs it read *out of* the style document, so it
/// needed a host allowlist to stop a tampered style exfiltrating the key. That
/// code no longer exists: the key is only ever placed in the one URL we build
/// ourselves, so the guard is replaced by construction, which is stronger than
/// a test. The residual risk moved rather than vanished — MapLibre Native now
/// follows whatever hosts the configured style names, and that fetching is no
/// longer under Dart's control.
///
/// What still matters here:
///  * the tile opt-out and a tileless build must be hard stops, since every
///    tile request discloses the viewport;
///  * an unusable style must degrade to the tileless map rather than leave a
///    silently blank one, because maplibre 0.3.5 reports no style-load failure;
///  * the key must never appear in an error or log line.
void main() {
  const key = 'test-key';
  const reservedKey = 'prefix&private-tail#plus+percent%';
  const base = 'https://tiles.example.com/styles/v5';

  /// Minimal style with the one field the validator insists on.
  Map<String, dynamic> style({List<Object?>? layers}) => {
    'name': 'test-style',
    'layers':
        layers ??
        [
          {
            'id': 'roads',
            'type': 'line',
            'source': 'protomaps',
            'source-layer': 'roads',
          },
        ],
  };

  MapRemoteDataSource source(
    Object? body, {
    int status = 200,
    String apiKey = key,
    String? styleUrlBase = base,
    List<String>? requests,
  }) => MapRemoteDataSource(
    apiKey: apiKey,
    styleUrlBase: styleUrlBase,
    clientFactory: () => MockClient((request) async {
      expect(request.method, 'GET');
      requests?.add(request.url.toString());
      return http.Response(body is String ? body : jsonEncode(body), status);
    }),
  );

  group('resolveMapLabelLanguage', () {
    test('an exactly supported tag is used as-is', () {
      expect(resolveMapLabelLanguage('fr'), 'fr');
      expect(resolveMapLabelLanguage('zh-Hant'), 'zh-Hant');
    });

    test('a regional tag falls back to its base language', () {
      expect(resolveMapLabelLanguage('fr_CA'), 'fr');
      expect(resolveMapLabelLanguage('pt-BR'), 'pt');
    });

    test('bare zh maps to simplified, which has the wider speaker base', () {
      expect(resolveMapLabelLanguage('zh'), 'zh-Hans');
      expect(resolveMapLabelLanguage('zh_CN'), 'zh-Hans');
    });

    test('traditional-Chinese regions map to traditional labels', () {
      expect(resolveMapLabelLanguage('zh-TW'), 'zh-Hant');
      expect(resolveMapLabelLanguage('zh_HK'), 'zh-Hant');
      expect(resolveMapLabelLanguage('zh-MO'), 'zh-Hant');
      expect(resolveMapLabelLanguage('zh-Hant-TW'), 'zh-Hant');
      expect(resolveMapLabelLanguage('zh_Hant_HK'), 'zh-Hant');
      expect(resolveMapLabelLanguage('zh-Hant-US'), 'zh-Hant');
      expect(resolveMapLabelLanguage('zh-Hans-MO'), 'zh-Hant');
    });

    test('an unsupported language falls back to English', () {
      // The UI and map label language sets differ.
      expect(resolveMapLabelLanguage('hy'), 'en');
      expect(resolveMapLabelLanguage('bn'), 'en');
      expect(resolveMapLabelLanguage('xx-YY'), 'en');
    });
  });

  group('the tileless path', () {
    test('the keyless default honors the tile opt-out without HTTP', () async {
      final ds = MapRemoteDataSource(
        apiKey: '',
        clientFactory: () => throw StateError('must not create an HTTP client'),
      );
      expect(await ds.getStyleUrl(tilesEnabled: false), isNull);
    });

    test('a keyed custom host honors the tile opt-out without HTTP', () async {
      final ds = MapRemoteDataSource(
        apiKey: key,
        styleUrlBase: base,
        clientFactory: () => throw StateError('must not create an HTTP client'),
      );
      expect(await ds.getStyleUrl(tilesEnabled: false), isNull);
    });

    for (final disabled in ['none', ' NoNe ', '', ' \t ']) {
      test(
        'disabled style base "$disabled" returns null without HTTP',
        () async {
          final ds = MapRemoteDataSource(
            apiKey: key,
            styleUrlBase: disabled,
            clientFactory: () =>
                throw StateError('must not create an HTTP client'),
          );
          expect(await ds.getStyleUrl(), isNull);
        },
      );
    }
  });

  group('URL resolution', () {
    test('the default serves a keyless style', () async {
      const expected = 'https://maps.bullbitcoin.com/styles/light/en.json';
      final requests = <String>[];
      final ds = MapRemoteDataSource(
        apiKey: '',
        clientFactory: () => MockClient((request) async {
          requests.add(request.url.toString());
          return http.Response(jsonEncode(style()), 200);
        }),
      );
      expect(await ds.getStyleUrl(userLocaleTag: 'en'), expected);
      expect(requests, [expected]);
    });

    test(
      'the default maps all stored themes to the two selectable ones',
      () async {
        expect(selectableMapThemes(), [
          MapThemeEntity.light,
          MapThemeEntity.dark,
        ]);
        final ds = source(style(), apiKey: '', styleUrlBase: null);
        for (final (stored, effective) in [
          (MapThemeEntity.light, MapThemeEntity.light),
          (MapThemeEntity.dark, MapThemeEntity.dark),
          (MapThemeEntity.white, MapThemeEntity.light),
          (MapThemeEntity.grayscale, MapThemeEntity.dark),
          (MapThemeEntity.black, MapThemeEntity.dark),
        ]) {
          expect(normalizeSelectableMapTheme(stored), effective);
          expect(
            await ds.getStyleUrl(theme: stored, userLocaleTag: 'en'),
            '$defaultBasemapStyleUrlBase/${effective.name}/en.json',
          );
        }
      },
    );

    test(
      'the default clamps label languages to those actually served',
      () async {
        expect(bullMapStyleLabelLanguages, hasLength(19));
        final ds = source(style(), apiKey: '', styleUrlBase: null);
        for (final (tag, path) in [
          ('ja', 'en'),
          ('zh-Hant', 'en'),
          ('zh-Hant-TW', 'en'),
          ('fr', 'fr'),
          ('zh', 'zh-Hans'),
        ]) {
          expect(
            await ds.getStyleUrl(userLocaleTag: tag),
            '$defaultBasemapStyleUrlBase/light/$path.json',
          );
        }
      },
    );

    test('the default never sends or logs a supplied API key', () async {
      final records = <LogRecord>[];
      final subscription = Logger.root.onRecord.listen(records.add);
      addTearDown(subscription.cancel);
      final requests = <String>[];
      const expected = '$defaultBasemapStyleUrlBase/dark/en.json';
      final ds = source(
        style(),
        apiKey: reservedKey,
        styleUrlBase: ' $defaultBasemapStyleUrlBase/// ',
        requests: requests,
      );
      expect(
        await ds.getStyleUrl(theme: MapThemeEntity.black, userLocaleTag: 'en'),
        expected,
      );
      expect(requests, [expected]);
      expect(
        records
            .where((record) => record.level == Level.WARNING)
            .map((r) => r.message),
        contains(contains('ignoring PROTOMAPS_KEY for the default basemap')),
      );
      expect(
        records.map((record) => record.message).join('\n'),
        isNot(contains('private-tail')),
      );
    });

    test('a valid style yields the URL the renderer should load', () async {
      final url = await source(style()).getStyleUrl();
      expect(url, '$base/light/en.json?key=$key');
    });

    test(
      'keyless and keyed custom hosts preserve every theme flavor',
      () async {
        expect(selectableMapThemes(styleUrlBase: base), MapThemeEntity.values);
        for (final apiKey in ['', key]) {
          final query = apiKey.isEmpty ? '' : '?key=$apiKey';
          final requests = <String>[];
          final ds = source(style(), apiKey: apiKey, requests: requests);
          for (final theme in MapThemeEntity.values) {
            expect(
              normalizeSelectableMapTheme(theme, styleUrlBase: base),
              theme,
            );
            final expected = '$base/${theme.name}/zh-Hant.json$query';
            expect(
              await ds.getStyleUrl(theme: theme, userLocaleTag: 'zh-Hant-TW'),
              expected,
            );
            expect(requests.last, expected);
          }
        }
      },
    );

    test('the resolved language lands in the path', () async {
      expect(
        await source(style()).getStyleUrl(userLocaleTag: 'pt-BR'),
        '$base/light/pt.json?key=$key',
      );
    });

    test('the key is carried in the returned URL', () async {
      // Not incidental: MapLibre Native fetches this URL itself and Protomaps
      // gates the style on the key, so stripping it would blank the map.
      final url = await source(style()).getStyleUrl();
      expect(url, contains('key=$key'));
    });

    test('reserved characters stay within the one key query value', () async {
      final requests = <String>[];
      final url = await source(
        style(),
        apiKey: reservedKey,
        requests: requests,
      ).getStyleUrl(userLocaleTag: 'en');

      final uri = Uri.parse(url!);
      expect(uri.path, '/styles/v5/light/en.json');
      expect(uri.queryParameters, {'key': reservedKey});
      expect(uri.hasFragment, isFalse);
      expect(requests, [url]);
    });

    test('the style path is appended before any custom base query', () async {
      final url = await source(
        style(),
        apiKey: reservedKey,
        styleUrlBase: '$base/?variant=a&variant=b/',
      ).getStyleUrl(userLocaleTag: 'en');

      final uri = Uri.parse(url!);
      expect(uri.path, '/styles/v5/light/en.json');
      expect(uri.queryParametersAll, {
        'variant': ['a', 'b/'],
        'key': [reservedKey],
      });
    });

    test('the default host is keyless even with a custom base path', () async {
      final requests = <String>[];
      await source(
        style(),
        apiKey: reservedKey,
        styleUrlBase: '$defaultBasemapStyleUrlBase/v5',
        requests: requests,
      ).getStyleUrl(userLocaleTag: 'en');

      expect(requests, ['$defaultBasemapStyleUrlBase/v5/light/en.json']);
    });
  });

  group('an unusable style degrades to the tileless map', () {
    // Each of these must throw so the caller falls back deliberately. Handing a
    // bad URL to MapLibre instead would render a blank map with no signal,
    // because 0.3.5 has no style-load-failure event.
    test('an HTTP error surfaces, with the key redacted', () async {
      await expectLater(
        source(style(), status: 500).getStyleUrl(),
        throwsA(
          isA<String>()
              .having((e) => e, 'message', contains('500'))
              .having((e) => e, 'message', isNot(contains(key)))
              .having((e) => e, 'message', contains('key=***')),
        ),
      );
    });

    test('an HTTP error never leaks a reserved-character key suffix', () async {
      await expectLater(
        source(style(), status: 500, apiKey: reservedKey).getStyleUrl(),
        throwsA(
          isA<String>()
              .having((e) => e, 'message', contains('500'))
              .having((e) => e, 'message', contains('key=***'))
              .having((e) => e, 'message', isNot(contains('private-tail'))),
        ),
      );
    });

    test('malformed JSON reflecting the key does not expose it', () async {
      await expectLater(
        source(
          '<html>invalid: $reservedKey</html>',
          apiKey: reservedKey,
        ).getStyleUrl(),
        throwsA(
          predicate<Object>(
            (e) => !e.toString().contains('private-tail'),
            'no API key suffix in the message',
          ),
        ),
      );
    });

    test('a body that is not JSON at all is rejected', () async {
      await expectLater(
        source('<html>nope</html>').getStyleUrl(),
        throwsA(anything),
      );
    });

    test('valid JSON that is not an object is rejected', () async {
      await expectLater(source([1, 2, 3]).getStyleUrl(), throwsA(anything));
    });

    test('a JSON object with no layers is rejected', () async {
      // A 200 carrying an error document, or a captive portal's JSON, would
      // otherwise be handed to the renderer as a valid style.
      await expectLater(
        source({'name': 'no-layers'}).getStyleUrl(),
        throwsA(
          isA<String>().having((e) => e, 'message', contains('no layers')),
        ),
      );
    });

    test('a non-list layers field is rejected', () async {
      await expectLater(
        source({'layers': 'roads'}).getStyleUrl(),
        throwsA(anything),
      );
    });

    test(
      'an outage yields the default keyless URL rather than no map',
      () async {
        // The renderer keeps the style and the tiles it already fetched. A flat
        // network outage must therefore not be turned into a tileless map: the
        // map the user already has is on the device, and refusing the URL is
        // what throws it away. Measured on a device: with tiles freshly cached
        // and the network cut, the map drew nothing because this threw.
        final ds = MapRemoteDataSource(
          apiKey: '',
          clientFactory: () => MockClient((request) async {
            throw http.ClientException('Failed host lookup', request.url);
          }),
        );
        expect(
          await ds.getStyleUrl(userLocaleTag: 'en'),
          '$defaultBasemapStyleUrlBase/light/en.json',
        );
      },
    );

    test(
      'an outage is logged without the key, since it no longer throws',
      () async {
        // The invariant this file states — the key must never appear in an
        // error or log line — outlived the change that stopped a transport
        // failure from throwing. It is now reported as a warning instead, so
        // that is where it has to be checked.
        final records = <String>[];
        final subscription = Logger.root.onRecord.listen(
          (record) => records.add(record.message),
        );
        addTearDown(subscription.cancel);

        final source = MapRemoteDataSource(
          apiKey: key,
          styleUrlBase: base,
          clientFactory: () => MockClient((request) async {
            throw http.ClientException('Failed host lookup', request.url);
          }),
        );
        await source.getStyleUrl();
        await Future<void>.delayed(Duration.zero);

        expect(records, isNotEmpty);
        expect(records.join('\n'), isNot(contains(key)));
        expect(records.join('\n'), contains('key=***'));
      },
    );

    test(
      'outage logs redact the full key in URLs and exception text',
      () async {
        final records = <String>[];
        final subscription = Logger.root.onRecord.listen(
          (record) => records.add(record.message),
        );
        addTearDown(subscription.cancel);
        final ds = MapRemoteDataSource(
          apiKey: reservedKey,
          styleUrlBase: base,
          clientFactory: () => MockClient((request) async {
            throw http.ClientException(
              'Failed host lookup ($reservedKey)',
              request.url,
            );
          }),
        );

        await ds.getStyleUrl();
        expect(records.join('\n'), contains('Failed host lookup'));
        expect(records.join('\n'), contains('key=***'));
        expect(records.join('\n'), isNot(contains('private-tail')));
      },
    );

    test(
      'a connection lost after the headers is an outage, not a bad style',
      () async {
        // The map was already downloaded; the style request gets its 200 and
        // then the network goes. Treating that as an unusable style threw
        // away a map sitting on the device.
        final source = MapRemoteDataSource(
          apiKey: key,
          styleUrlBase: base,
          clientFactory: () =>
              MockClient.streaming((request, bodyStream) async {
                return http.StreamedResponse(
                  Stream<List<int>>.error(
                    const SocketException('Connection reset by peer'),
                  ),
                  200,
                );
              }),
        );
        expect(await source.getStyleUrl(), contains('key=$key'));
      },
    );

    test('the error never leaks the key', () async {
      await expectLater(
        source('<html>nope</html>').getStyleUrl(),
        throwsA(
          predicate<Object>(
            (e) => !e.toString().contains(key),
            'no API key in the message',
          ),
        ),
      );
    });
  });
}
