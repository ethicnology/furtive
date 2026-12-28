import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:furtive_share/furtive_share.dart';
import 'package:nostr/nostr.dart';

/// Serves the packaged viewer and makes signed synthetic live events available
/// to the browser test. The test controls their delivery, not validation.
Future<void> main(List<String> args) async {
  final assets = Directory(args.single).absolute;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final origin = 'http://127.0.0.1:${server.port}';
  server.listen((request) async {
    final response = request.response;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    final path = request.uri.path;
    if (path == '/fixture') {
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode(
          await _fixture(
            origin,
            backup: request.uri.queryParameters.containsKey('backup'),
            paused: request.uri.queryParameters.containsKey('paused'),
          ),
        ),
      );
    } else if (path.startsWith('/tiles/')) {
      response.statusCode = HttpStatus.noContent;
    } else {
      final relative = path == '/' ? 'index.html' : path.substring(1);
      final file = File('${assets.path}/$relative');
      if (relative.split('/').contains('..') || !await file.exists()) {
        response.statusCode = HttpStatus.notFound;
      } else {
        const types = {
          'html': 'text/html',
          'css': 'text/css',
          'js': 'text/javascript',
          'ttf': 'font/ttf',
          'png': 'image/png',
        };
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          types[relative.split('.').last] ?? 'application/octet-stream',
        );
        await response.addStream(file.openRead());
      }
    }
    await response.close();
  });
  stdout.writeln(origin);
}

Future<Map<String, Object>> _fixture(
  String origin, {
  required bool backup,
  required bool paused,
}) async {
  final random = Random.secure();
  final publisher = Keys.generate();
  final secret = Uint8List.fromList(
    List.generate(32, (_) => random.nextInt(256)),
  );
  final keys = deriveShareKeys(shareSecret: secret);
  final link = ShareLink(
    publisherPublicKey: publisher.public,
    shareSecret: secret,
    relays: ['wss://relay.invalid', if (backup) 'wss://backup.invalid'],
  );
  final now = DateTime.now().toUtc();
  final tags = shareEventTags(
    topic: keys.topic,
    expiresAt: now.add(const Duration(minutes: 5)),
    now: now,
  );
  final events = <Object?>[];
  final updates = <ShareUpdate>[];
  for (var i = 0; i <= 6; i++) {
    final update = ShareUpdate(
      position: SharePosition(
        time: now.subtract(Duration(seconds: 4 - i)),
        latitude: 51.505950 + i / 10000,
        longitude: -.165430,
        status: SharePointStatus.active,
      ),
      startedAt: now.subtract(const Duration(minutes: 2)),
      distanceMeters: 100.0 * (i + 1),
      elapsed: const Duration(minutes: 2),
      finished: i == 6,
    );
    updates.add(update);
    final event = Event.from(
      kind: shareLiveKind,
      content: await encryptShareUpdate(
        update: update,
        publisherSecretKey: publisher.secret,
        recipientPublicKey: keys.recipientPublicKey,
      ),
      secretKey: publisher.secret,
      tags: tags,
    );
    events.add((jsonDecode(event.serialize()) as List).last);
  }
  if (backup || paused) {
    final first = updates.first;
    ShareUpdate at(DateTime time, SharePointStatus status) => ShareUpdate(
      position: SharePosition(
        time: time,
        latitude: first.position.latitude,
        longitude: first.position.longitude,
        elevation: first.position.elevation,
        accuracy: first.position.accuracy,
        status: status,
      ),
      startedAt: now.subtract(const Duration(minutes: 20)),
      distanceMeters: first.distanceMeters,
      elapsed: first.elapsed,
    );
    final snapshot = Event.from(
      kind: shareLastKnownKind,
      content: await encryptShareSnapshot(
        snapshot: ShareSnapshot(
          paused
              ? [
                  at(
                    now.subtract(const Duration(minutes: 16)),
                    SharePointStatus.active,
                  ),
                  at(now, SharePointStatus.paused),
                ]
              : [updates[0], updates[1], updates[6]],
        ),
        publisherSecretKey: publisher.secret,
        recipientPublicKey: keys.recipientPublicKey,
      ),
      secretKey: publisher.secret,
      tags: tags,
    );
    events.add((jsonDecode(snapshot.serialize()) as List).last);
  }
  return {'href': link.toUri(origin), 'events': events};
}
