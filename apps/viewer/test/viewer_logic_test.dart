import 'dart:async';

import 'package:furtive_leaflet_viewer/viewer_logic.dart';
import 'package:furtive_share/furtive_share.dart';
import 'package:nostr/nostr.dart';
import 'package:test/test.dart';

const _android = 'Mozilla/5.0 (Linux; Android 15; Pixel 9) Mobile';

void main() {
  test(
    'the mobile layout uses the same supported user agents as Directions',
    () {
      expect(isViewerMobileUserAgent(_android), isTrue);
      for (final device in ['iPhone', 'iPad', 'iPod']) {
        expect(isViewerMobileUserAgent('Mozilla/5.0 ($device)'), isTrue);
      }
      expect(
        isViewerMobileUserAgent('Mozilla/5.0 (X11; Linux x86_64)'),
        isFalse,
      );
      expect(isViewerMobileUserAgent('NotAndroid'), isFalse);
    },
  );

  group('Directions destination', () {
    SharePosition position(double latitude, double longitude) => SharePosition(
      time: DateTime.utc(2026),
      latitude: latitude,
      longitude: longitude,
      status: SharePointStatus.active,
    );

    test('Android uses geo even if the user agent also matches iOS', () {
      final latest = position(-45.1234568, -73.0123454);
      const expected =
          'geo:-45.123457,-73.012345?q=-45.123457,-73.012345(Furtive)';
      expect(viewerDirectionsUri(_android, latest).toString(), expected);
      expect(
        viewerDirectionsUri('$_android iPhone', latest).toString(),
        expected,
      );
    });

    test('iPhone, iPad and iPod use Apple Maps', () {
      for (final device in ['iPhone', 'iPad', 'iPod']) {
        expect(
          viewerDirectionsUri(
            'Mozilla/5.0 ($device)',
            position(45, -73),
          ).toString(),
          'https://maps.apple.com/?daddr=45.000000,-73.000000',
        );
      }
    });

    test('unknown platforms and missing positions have no link', () {
      expect(
        viewerDirectionsUri(
          'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Safari/605.1.15',
          position(45, -73),
        ),
        isNull,
      );
      expect(viewerDirectionsUri('NotAndroid', position(45, -73)), isNull);
      expect(viewerDirectionsUri(_android, null), isNull);
    });

    test('writes small values in fixed notation without negative zero', () {
      expect(
        viewerDirectionsUri(_android, position(-4e-7, 1e-6)).toString(),
        'geo:0.000000,0.000001?q=0.000000,0.000001(Furtive)',
      );
      expect(
        viewerDirectionsUri('iPhone', position(-0.0, -9e-7)).toString(),
        'https://maps.apple.com/?daddr=0.000000,-0.000001',
      );
    });
  });

  group('viewer clock', () {
    final start = DateTime.utc(2026);
    final fix = start.add(const Duration(hours: 1));

    Duration? elapsed(
      int secondsFromFix, {
      SharePointStatus status = SharePointStatus.active,
      bool finished = false,
      Duration previous = Duration.zero,
    }) => viewerDisplayedElapsed(
      now: fix.add(Duration(seconds: secondsFromFix)),
      startedAt: start,
      lastFixAt: fix,
      status: status,
      finished: finished,
      previous: previous,
    );

    test('advances while live or paused and the fix is fresh', () {
      expect(elapsed(5), const Duration(hours: 1, seconds: 5));
      expect(
        elapsed(6, status: SharePointStatus.paused),
        const Duration(hours: 1, seconds: 6),
      );
    });

    test('at 20 seconds stale resets to the actual fix and freezes', () {
      final estimate = elapsed(19)!;
      expect(estimate, const Duration(hours: 1, seconds: 19));
      expect(elapsed(20, previous: estimate), const Duration(hours: 1));
      expect(elapsed(30, previous: estimate), const Duration(hours: 1));
    });

    test('signal lost and ended freeze at the actual fix even when fresh', () {
      final estimate = elapsed(5)!;
      expect(
        elapsed(6, status: SharePointStatus.signalLost, previous: estimate),
        const Duration(hours: 1),
      );
      expect(
        elapsed(6, finished: true, previous: estimate),
        const Duration(hours: 1),
      );
    });

    test('late join shows time since recording start, not page load', () {
      expect(elapsed(200), const Duration(hours: 1));
    });

    test(
      'clock skew never reports a negative age or rewinds a fresh clock',
      () {
        final skewedNow = fix.subtract(const Duration(seconds: 2));
        expect(viewerFixAge(fix, skewedNow), Duration.zero);
        expect(elapsed(-2), const Duration(hours: 1));
        final estimate = elapsed(5)!;
        expect(elapsed(-2, previous: estimate), estimate);
      },
    );
  });

  test('normalizes browser and copied fragment forms', () {
    expect(normalizeShareFragment(' #/v1.a.b.c/ '), '#v1.a.b.c');
    expect(normalizeShareFragment('%2Fv1.a.b.c'), '#v1.a.b.c');
    expect(normalizeShareFragment(''), isEmpty);
  });

  test('checks the raw fragment length before trimming or decoding', () {
    const rawLimit = ShareLink.maxFragmentLength * 3 + 16;
    final encoded = '%61' * ShareLink.maxFragmentLength;
    final atLimit = ' ' * (rawLimit - encoded.length) + encoded;
    expect(
      normalizeShareFragment(atLimit),
      '#${'a' * ShareLink.maxFragmentLength}',
    );
    expect(
      () => normalizeShareFragment('$atLimit '),
      throwsA(
        isA<ShareFormatException>().having(
          (error) => error.message,
          'message',
          'link fragment is too long',
        ),
      ),
    );
  });

  test('fragment diagnostics disclose shape, not content', () {
    final shape = shareFragmentShape('#v1.publisher.secret.relays');

    expect(shape, 'length 27, 4 segments, segment lengths 2/9/6/6');
    expect(shape, isNot(contains('secret')));
  });

  test('fragment diagnostics bound the number of segments inspected', () {
    final shape = shareFragmentShape('#${'x.' * 100000}');

    expect(
      shape,
      'length 200001, 8 segments, segment lengths 1/1/1/1/1/1/1/1 (truncated)',
    );
  });

  test('fragment diagnostics do not scan beyond the prefix limit', () {
    final shape = shareFragmentShape('#${'x' * 100000}.tail');
    const prefixLength = ShareLink.maxFragmentLength * 3 + 15;

    expect(
      shape,
      'length 100006, 1 segments, segment lengths $prefixLength (truncated)',
    );
  });

  test('duration and pace carry rounded seconds correctly', () {
    expect(formatViewerDuration(const Duration(seconds: 65)), '01:05');
    expect(
      formatViewerDuration(const Duration(hours: 1, seconds: 5)),
      '1:00:05',
    );
    expect(
      formatViewerPace(
        distanceMeters: 998.33,
        elapsed: const Duration(seconds: 359),
      ),
      '6:00',
    );
    expect(
      formatViewerPace(distanceMeters: 0, elapsed: Duration.zero),
      '--:--',
    );
  });

  test('display reduction keeps endpoints and status boundaries', () {
    final start = DateTime.utc(2026);
    final points = [
      for (var i = 0; i < 20; i++)
        SharePosition(
          time: start.add(Duration(seconds: i)),
          latitude: 45 + i / 1000,
          longitude: -73,
          status: i == 9
              ? SharePointStatus.signalLost
              : SharePointStatus.active,
        ),
    ];

    final reduced = reduceTrackForDisplay(points, maxPoints: 5);

    expect(reduced.first, same(points.first));
    expect(reduced.last, same(points.last));
    expect(reduced, contains(same(points[9])));
    expect(reduced, contains(same(points[10])));
  });

  group('viewer track state', () {
    final now = DateTime.utc(2026, 7, 31, 12);

    ShareUpdate updateAt(
      DateTime time, {
      double distance = 100,
      Duration elapsed = const Duration(minutes: 1),
      double latitude = 45,
      bool finished = false,
    }) => ShareUpdate(
      position: SharePosition(
        time: time,
        latitude: latitude,
        longitude: -73,
        status: SharePointStatus.active,
      ),
      startedAt: DateTime.utc(2026, 7, 31, 10),
      distanceMeters: distance,
      elapsed: elapsed,
      finished: finished,
    );

    Uri? destination(ViewerTrackState state) =>
        viewerDirectionsUri(_android, state.points.lastOrNull);
    final knownDestination = Uri.parse(
      'geo:45.000000,-73.000000?q=45.000000,-73.000000(Furtive)',
    );

    test('rejects stale and implausibly future positions', () {
      final state = ViewerTrackState();
      expect(
        state.add(
          updateAt(
            now.subtract(viewerMaximumUpdateAge + const Duration(seconds: 1)),
          ),
          now: now,
        ),
        ViewerUpdateResult.tooOld,
      );
      expect(
        state.add(
          updateAt(
            now.add(viewerMaximumFutureSkew + const Duration(seconds: 1)),
          ),
          now: now,
        ),
        ViewerUpdateResult.tooFarInFuture,
      );
      expect(state.points, isEmpty);
    });

    test('deduplicates bootstrap/live overlap and keeps totals monotonic', () {
      final state = ViewerTrackState();
      final latest = updateAt(
        now,
        distance: 500,
        elapsed: const Duration(minutes: 5),
      );
      expect(state.add(latest, now: now), ViewerUpdateResult.accepted);
      expect(state.add(latest, now: now), ViewerUpdateResult.duplicate);
      expect(
        state.add(
          updateAt(now.subtract(const Duration(seconds: 10)), latitude: 46),
          now: now,
        ),
        ViewerUpdateResult.accepted,
      );
      expect(state.points, hasLength(2));
      expect(destination(state), knownDestination);
      expect(state.lastFixAt, now);
      expect(state.distanceMeters, 500);
      expect(state.elapsed, const Duration(minutes: 5));
      expect(state.startedAt, DateTime.utc(2026, 7, 31, 10));
    });

    test('keeps status boundaries that share one millisecond', () {
      final state = ViewerTrackState();
      final active = updateAt(now);
      final boundary = ShareUpdate(
        position: SharePosition(
          time: now,
          latitude: 45,
          longitude: -73,
          status: SharePointStatus.signalLost,
        ),
        startedAt: DateTime.utc(2026, 7, 31, 10),
        distanceMeters: 100,
        elapsed: const Duration(minutes: 1),
      );
      expect(state.add(active, now: now), ViewerUpdateResult.accepted);
      expect(state.add(boundary, now: now), ViewerUpdateResult.accepted);
      expect(state.points, hasLength(2));
    });

    test('the end of a share latches, though its position is a duplicate', () {
      final state = ViewerTrackState();
      final last = updateAt(now);
      expect(state.add(last, now: now), ViewerUpdateResult.accepted);
      expect(state.finished, isFalse);

      // The publisher repeats the last known position with the flag set, so the
      // position itself is a duplicate. The flag must survive that.
      final ended = ShareUpdate(
        position: last.position,
        startedAt: last.startedAt,
        distanceMeters: last.distanceMeters,
        elapsed: last.elapsed,
        finished: true,
      );

      expect(state.add(ended, now: now), ViewerUpdateResult.duplicate);
      expect(state.finished, isTrue, reason: 'dedup must not swallow the flag');
      expect(destination(state), knownDestination);
    });

    test('a final update refused as stale still ends the share', () {
      final state = ViewerTrackState();
      final ended = ShareUpdate(
        position: SharePosition(
          time: now.subtract(const Duration(hours: 2)),
          latitude: 45,
          longitude: -73,
          status: SharePointStatus.active,
        ),
        startedAt: now.subtract(const Duration(hours: 3)),
        distanceMeters: 10,
        elapsed: const Duration(minutes: 1),
        finished: true,
      );

      expect(state.add(ended, now: now), ViewerUpdateResult.tooOld);
      expect(state.points, isEmpty);
      expect(destination(state), isNull);
      expect(state.lastFixAt, isNull);
      expect(state.startedAt, isNull);
      expect(state.distanceMeters, 0);
      expect(state.elapsed, Duration.zero);
      expect(
        state.finished,
        isTrue,
        reason: 'a viewer opening late reads the end from the snapshot',
      );
    });

    test('an expired terminal fix does not replace a known destination', () {
      final state = ViewerTrackState();
      expect(state.add(updateAt(now), now: now), ViewerUpdateResult.accepted);
      final ended = updateAt(
        now.subtract(const Duration(hours: 2)),
        latitude: 46,
        finished: true,
      );
      expect(state.add(ended, now: now), ViewerUpdateResult.tooOld);
      expect(state.finished, isTrue);
      expect(destination(state), knownDestination);
    });

    test('a valid fix received after the end flag supplies a destination', () {
      final state = ViewerTrackState();
      final ended = updateAt(
        now.subtract(const Duration(hours: 2)),
        latitude: 46,
        finished: true,
      );
      expect(state.add(ended, now: now), ViewerUpdateResult.tooOld);
      expect(destination(state), isNull);
      expect(state.add(updateAt(now), now: now), ViewerUpdateResult.accepted);
      expect(state.finished, isTrue);
      expect(destination(state), knownDestination);
    });

    test('uses the transmitted start across a long pause', () {
      final state = ViewerTrackState();
      final resumedAt = now.subtract(const Duration(minutes: 1));
      final update = updateAt(resumedAt, elapsed: const Duration(minutes: 5));

      expect(state.add(update, now: now), ViewerUpdateResult.accepted);
      expect(state.startedAt, DateTime.utc(2026, 7, 31, 10));
      expect(
        state.startedAt,
        isNot(resumedAt.subtract(const Duration(minutes: 5))),
      );
    });
  });

  test(
    'permanent relay rejection prefixes are distinguished from retryable ones',
    () {
      expect(isPermanentRelayClosure('auth-required: login'), isTrue);
      expect(isPermanentRelayClosure('restricted: sign up'), isTrue);
      expect(isPermanentRelayClosure('rate-limited: slow down'), isFalse);
    },
  );

  test('relay reconnect backoff grows despite short-lived connections', () {
    final backoff = RelayReconnectBackoff();
    var elapsed = Duration.zero;

    for (final seconds in [1, 2, 4, 8, 16, 30, 30]) {
      backoff.receivedFrame(elapsed);
      elapsed += const Duration(milliseconds: 9999);
      final delay = backoff.nextDelay(elapsed);
      expect(delay, Duration(seconds: seconds));
      elapsed += delay;
    }
  });

  test('relay reconnect backoff resets after a sustained connection', () {
    final backoff = RelayReconnectBackoff();

    expect(backoff.nextDelay(Duration.zero), const Duration(seconds: 1));
    backoff.receivedFrame(const Duration(seconds: 1));
    backoff.receivedFrame(const Duration(seconds: 10));
    expect(
      backoff.nextDelay(const Duration(seconds: 11)),
      const Duration(seconds: 1),
    );
    // A failed connection without any frames cannot use the last one's age.
    expect(
      backoff.nextDelay(const Duration(seconds: 35)),
      const Duration(seconds: 2),
    );
  });

  test('renewal only resets backoff after a healthy connection', () {
    final backoff = RelayReconnectBackoff();
    expect(backoff.nextDelay(Duration.zero), const Duration(seconds: 1));
    backoff.receivedFrame(const Duration(seconds: 1));
    backoff.connectionEnded(const Duration(seconds: 2));
    expect(
      backoff.nextDelay(const Duration(seconds: 3)),
      const Duration(seconds: 2),
    );

    backoff.receivedFrame(const Duration(seconds: 5));
    backoff.connectionEnded(const Duration(seconds: 15));
    expect(
      backoff.nextDelay(const Duration(seconds: 16)),
      const Duration(seconds: 1),
    );
  });

  test('relay ingress is bounded by queue depth and window rate', () {
    final now = DateTime.utc(2026, 7, 31, 12);
    final limiter = RelayIngressLimiter(
      maxQueuedFrames: 2,
      maxFramesPerWindow: 3,
    );
    expect(limiter.admit(now), RelayIngressDecision.accepted);
    expect(limiter.admit(now), RelayIngressDecision.accepted);
    expect(limiter.admit(now), RelayIngressDecision.queueFull);
    limiter.didDequeue();
    expect(limiter.admit(now), RelayIngressDecision.accepted);
    limiter.didDequeue();
    expect(limiter.admit(now), RelayIngressDecision.rateLimited);
    expect(
      limiter.admit(now.add(const Duration(seconds: 10))),
      RelayIngressDecision.accepted,
    );
  });

  test(
    'admitted relay frames drain serially across a socket replacement',
    () async {
      final ingress = RelayIngressQueue<String>();
      final now = DateTime.utc(2026);
      final decrypted = Completer<void>();
      final applied = <String>[];
      Future<void> process(String frame) async {
        if (frame == 'in flight') await decrypted.future;
        if (!ingress.discarded) applied.add(frame);
      }

      expect(ingress.admit('in flight', now), RelayIngressDecision.accepted);
      final running = ingress.drain(process);
      expect(ingress.admit('old queued', now), RelayIngressDecision.accepted);
      expect(ingress.admit('replacement', now), RelayIngressDecision.accepted);
      await ingress.drain(process);
      expect(applied, isEmpty);
      decrypted.complete();
      await running;
      expect(applied, ['in flight', 'old queued', 'replacement']);
    },
  );

  test('discard invalidates both queued and in-flight relay frames', () async {
    final ingress = RelayIngressQueue<int>();
    final now = DateTime.utc(2026);
    final decrypted = Completer<void>();
    final started = <int>[];
    final applied = <int>[];
    ingress.admit(1, now);
    final running = ingress.drain((frame) async {
      started.add(frame);
      await decrypted.future;
      if (!ingress.discarded) applied.add(frame);
    });
    ingress.admit(2, now);
    ingress.discard();
    decrypted.complete();
    await running;
    expect(started, [1]);
    expect(applied, isEmpty);
    expect(() => ingress.admit(3, now), throwsStateError);
  });

  test('nostr deserialization rejects a forged signature', () {
    final event = Event.from(
      kind: shareLiveKind,
      content: 'ciphertext',
      secretKey: Keys.generate().secret,
    );
    final frame = event.serialize().replaceFirst('ciphertext', 'tampered');
    expect(
      () => Message.deserialize(frame),
      throwsA(isA<EventValidationException>()),
    );
  });
}
