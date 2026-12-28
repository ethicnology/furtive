import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:diagnostics/diagnostics.dart';
import 'package:location/testing.dart';
import 'package:recording_session/recording_session.dart';
import 'package:wall_clock/wall_clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:activities/testing.dart';
import 'package:activities/activities.dart';
import 'package:location/location.dart';
import 'package:geo/geo.dart';
import 'package:furtive/features/share/live_share_cubit.dart';
import 'package:furtive/features/activities/export_activity_to_gpx_use_case.dart';
import 'package:furtive_share/furtive_share.dart';
import 'package:nostr/nostr.dart';

import 'support/fakes.dart';

String _relayOk(
  bool accepted,
  String reason, {
  String id = 'unused-event-id',
}) => jsonEncode(['OK', id, accepted, reason]);

void main() {
  late LocalDatabase db;
  late FixedClock clock;
  late FakeLocationRepository location;
  late ActivityRepository repository;
  late RecordingSession recording;
  late _FakeRelay relay;
  late int relayConnections;
  final startedAt = DateTime.utc(2026, 7, 31, 10);

  setUp(() {
    db = inMemoryDatabase();
    clock = FixedClock(startedAt);
    location = FakeLocationRepository(currentLocation: fixAt(startedAt));
    repository = ActivityRepository(
      local: ActivityLocalDataSource(db: db, clock: clock),
      clock: clock,
    );
    recording = RecordingSession(
      activities: repository,
      score: ScoreActivityUseCase(activities: repository, clock: clock),
      ensureBackgroundTracking: EnsureBackgroundTrackingUseCase(
        location: location,
      ),
      clock: clock,
    );
    relay = _FakeRelay();
    relayConnections = 0;
  });

  tearDown(() async {
    await recording.close();
    await location.dispose();
    await db.close();
  });

  Future<void> startRecording() async {
    await recording.start();
    expect(recording.state.isRecording, isTrue);
  }

  LiveShareCubit buildCubit({
    RecordingSession? recordingSource,
    Clock? publishingClock,
    String viewerBase = 'http://localhost:8080',
    List<String> relayUrls = const ['wss://relay.example'],
    LiveShareRelayConnector? relayConnector,
    Duration publishFlushTimeout = const Duration(seconds: 5),
    LiveShareUpdateEncryptor encryptUpdate = encryptShareUpdate,
    LiveShareSnapshotEncryptor encryptSnapshot = encryptShareSnapshot,
  }) => LiveShareCubit(
    recording: recordingSource ?? recording,
    relayConnector:
        relayConnector ??
        (_) async {
          relayConnections++;
          return relay;
        },
    clock: publishingClock ?? clock,
    random: Random(7),
    publishFlushTimeout: publishFlushTimeout,
    encryptUpdate: encryptUpdate,
    encryptSnapshot: encryptSnapshot,
    viewerBase: viewerBase,
    relayUrls: relayUrls,
  );

  Future<List<ShareUpdate>> decryptLiveUpdates(
    String link, {
    String? password,
  }) async {
    final descriptor = ShareLink.parse(link);
    final keys = deriveShareKeys(
      shareSecret: descriptor.shareSecret,
      password: password,
    );
    final updates = <ShareUpdate>[];
    for (final event in relay.sent.map(Event.deserialize)) {
      if (event.kind != shareLiveKind) continue;
      updates.add(
        await decryptShareUpdate(
          payload: event.content,
          recipientSecretKey: keys.recipientSecretKey,
          publisherPublicKey: descriptor.publisherPublicKey,
        ),
      );
    }
    return updates;
  }

  Future<List<({int kind, List<ShareUpdate> updates})>> decryptEveryEvent(
    String link,
    Iterable<_FakeRelay> relays,
  ) async {
    final descriptor = ShareLink.parse(link);
    final keys = deriveShareKeys(shareSecret: descriptor.shareSecret);
    final packets = <({int kind, List<ShareUpdate> updates})>[];
    for (final relay in relays) {
      for (final event in relay.sent.map(Event.deserialize)) {
        if (event.kind == shareLiveKind) {
          packets.add((
            kind: event.kind,
            updates: [
              await decryptShareUpdate(
                payload: event.content,
                recipientSecretKey: keys.recipientSecretKey,
                publisherPublicKey: descriptor.publisherPublicKey,
              ),
            ],
          ));
        } else {
          expect(event.kind, shareLastKnownKind);
          final snapshot = await decryptShareSnapshot(
            payload: event.content,
            recipientSecretKey: keys.recipientSecretKey,
            publisherPublicKey: descriptor.publisherPublicKey,
          );
          packets.add((kind: event.kind, updates: snapshot.updates));
        }
      }
    }
    return packets;
  }

  test(
    'real paused fixes survive two pauses and restoration without ever leaving the phone',
    () async {
      await startRecording();
      final id = recording.state.activity!.id;
      DateTime at(int seconds) => startedAt.add(Duration(seconds: seconds));
      Future<void> score(int receipt, int capture, double latitude) {
        clock.set(at(receipt));
        return recording.score(fixAt(at(capture), latitude: latitude));
      }

      await score(1, 1, 45);
      await score(6, 6, 45.001);
      clock.set(at(10));
      await recording.pause();
      clock.set(at(20));
      await recording.pause();
      await score(22, 12, 60);
      clock.set(at(23));
      await recording.pause();
      await score(24, 24, 61);

      await recording.close();
      recording = RecordingSession(
        activities: repository,
        score: ScoreActivityUseCase(activities: repository, clock: clock),
        ensureBackgroundTracking: EnsureBackgroundTrackingUseCase(
          location: location,
        ),
        clock: clock,
      );
      await recording.resumeOngoing();
      expect(recording.state.isPaused, isTrue);
      final cubit = buildCubit();
      addTearDown(cubit.close);
      final link = (await cubit.start())!;
      await Future<void>.delayed(Duration.zero);
      clock.set(at(31));
      await recording.pause();
      await score(32, 30, 62);
      await score(34, 34, 45.002);
      await score(38, 38, 45.003);
      await recording.stop();
      await Future<void>.delayed(Duration.zero);
      await cubit.stop();

      final packets = await decryptEveryEvent(link, [relay]);
      expect(packets.map((p) => p.kind).toSet(), {
        shareLiveKind,
        shareLastKnownKind,
      });
      expect(packets[packets.length - 2].updates.single.finished, isTrue);
      expect(packets.last.updates.last.finished, isTrue);
      expect(
        packets.expand((p) => p.updates).map((u) => u.position.latitude),
        everyElement(lessThan(46)),
      );
      expect(packets.first.updates.last.position.latitude, 45.001);
      final persisted = await repository.fetchSingle(id);
      expect(
        persisted.points
            .where((p) => p.position.latitude >= 60)
            .map((p) => p.status),
        [for (var i = 0; i < 3; i++) ActivityPointStatusEntity.paused],
      );
      expect(persisted.activeDistanceMeters, closeTo(222.4, 1));
      expect(persisted.activeDuration, const Duration(seconds: 9));
      final gpx = ExportActivityToGpxUseCase(
        activities: repository,
      ).generateGpx(persisted);
      expect(
        RegExp(
          r'<trkpt lat="([^"]+)"',
        ).allMatches(gpx).map((match) => double.parse(match.group(1)!)),
        [45, 45.001, 45.002, 45.003],
      );
    },
  );

  Future<void> assertPausedFixesNotPublished(
    String link,
    ActivityEntity saved,
    List<double> activeLatitudes,
  ) async {
    final packets = await decryptEveryEvent(link, [relay]);
    expect(packets.map((p) => p.kind).toSet(), {
      shareLiveKind,
      shareLastKnownKind,
    });
    expect(packets[packets.length - 2].updates.single.finished, isTrue);
    expect(packets.last.updates.last.finished, isTrue);
    expect(
      packets.expand((p) => p.updates).map((u) => u.position.latitude),
      everyElement(isIn(activeLatitudes)),
    );
    final gpx = ExportActivityToGpxUseCase(
      activities: repository,
    ).generateGpx(saved);
    expect(
      RegExp(
        r'<trkpt lat="([^"]+)"',
      ).allMatches(gpx).map((match) => double.parse(match.group(1)!)),
      activeLatitudes,
    );
  }

  test('a three-second delivery lag cannot expose pause fixes', () async {
    await startRecording();
    final id = recording.state.activity!.id;
    clock.advance(const Duration(seconds: 3));
    await recording.score(fixAt(startedAt, latitude: 45));
    final cubit = buildCubit();
    addTearDown(cubit.close);
    final link = (await cubit.start())!;
    await recording.pause();
    clock.advance(const Duration(seconds: 10));
    await recording.pause();
    final resumedAt = clock.nowUtc();
    final capturedAt = resumedAt.subtract(const Duration(seconds: 1));
    clock.advance(const Duration(seconds: 2));
    await recording.score(fixAt(capturedAt, latitude: 60));
    clock.set(resumedAt.add(const Duration(seconds: 31)));
    await recording.score(fixAt(capturedAt, latitude: 61));
    clock.advance(const Duration(seconds: 1));
    await recording.score(fixAt(clock.nowUtc(), latitude: 45.001));
    await cubit.stop();
    await recording.stop();

    final saved = await repository.fetchSingle(id);
    await assertPausedFixesNotPublished(link, saved, [45, 45.001]);
    expect(saved.points.map((p) => p.status), [
      ActivityPointStatusEntity.active,
      ActivityPointStatusEntity.paused,
      ActivityPointStatusEntity.paused,
      ActivityPointStatusEntity.active,
    ]);
  });

  for (final secondsAhead in [10, 29, 30]) {
    test('real fixes respect the skew threshold at $secondsAhead s', () async {
      await startRecording();
      final id = recording.state.activity!.id;
      Future<void> score(double latitude) => recording.score(
        fixAt(
          clock.nowUtc().subtract(Duration(seconds: secondsAhead)),
          latitude: latitude,
        ),
      );
      await score(45);
      final cubit = buildCubit();
      addTearDown(cubit.close);
      final link = (await cubit.start())!;
      await recording.pause();
      clock.advance(const Duration(seconds: 10));
      await recording.pause();
      final resumedAt = clock.nowUtc();
      final shouldCorrect = secondsAhead == 30;
      final firstActiveAt = resumedAt.add(
        Duration(seconds: shouldCorrect ? 2 : secondsAhead + 1),
      );
      if (!shouldCorrect) {
        clock.set(resumedAt.add(const Duration(seconds: 2)));
        await score(60);
        clock.set(resumedAt.add(Duration(seconds: secondsAhead)));
        await score(61);
      }
      clock.set(firstActiveAt);
      await score(45.001);
      await cubit.stop();

      final saved = await repository.fetchSingle(id);
      await assertPausedFixesNotPublished(link, saved, [45, 45.001]);
      expect(saved.points.map((p) => p.status), [
        ActivityPointStatusEntity.active,
        if (!shouldCorrect) ...[
          ActivityPointStatusEntity.paused,
          ActivityPointStatusEntity.paused,
        ],
        ActivityPointStatusEntity.active,
      ]);
      final live = await decryptLiveUpdates(link);
      expect(
        live.firstWhere((u) => u.position.latitude == 45.001).position.time,
        shouldCorrect
            ? firstActiveAt
            : resumedAt.add(const Duration(seconds: 1)),
      );
    });
  }

  for (final batch in [false, true]) {
    test(
      'frozen pre-resume lag excludes long-delayed pause fixes (${batch ? 'batched' : 'single'})',
      () async {
        await startRecording();
        final id = recording.state.activity!.id;
        DateTime at(int seconds) => startedAt.add(Duration(seconds: seconds));
        Future<void> score(int receipt, int capture, double latitude) {
          clock.set(at(receipt));
          return recording.score(fixAt(at(capture), latitude: latitude));
        }

        // The second sample (received during the pause) improves the baseline
        // from 4 s to 0. Equal 300 s lag after resume must not change it.
        await score(5, 1, 45);
        await score(10, 6, 45.001);
        await recording.pause();
        await score(11, 11, 59);
        clock.set(at(20));
        final cubit = buildCubit();
        addTearDown(cubit.close);
        final link = (await cubit.start())!;
        await recording.pause();
        if (batch) {
          await Future.wait([score(50, 12, 60), score(51, 13, 61)]);
        } else {
          await score(50, 12, 60);
          await score(51, 13, 61);
        }
        await score(54, 54, 45.002);
        await score(59, 59, 45.003);
        await score(260, 14, 62); // Four minutes after resume.
        if (batch) {
          await Future.wait([score(312, 12, 63), score(313, 13, 64)]);
        } else {
          await score(312, 12, 63);
          await score(313, 13, 64);
        }
        // The first second after a resume is ambiguous on the private side.
        await score(314, 20, 65);
        await cubit.stop();
        await recording.stop();

        final saved = await repository.fetchSingle(id);
        await assertPausedFixesNotPublished(link, saved, [
          45,
          45.001,
          45.002,
          45.003,
        ]);
        final private = saved.points.where((p) => p.position.latitude >= 59);
        expect(private.map((p) => p.position.latitude), [
          59,
          60,
          61,
          62,
          63,
          64,
          65,
        ]);
        expect(
          private.map((p) => p.status),
          everyElement(ActivityPointStatusEntity.paused),
        );
        expect(saved.activeDistanceMeters, closeTo(222.4, 1));
        expect(saved.activeDuration, const Duration(seconds: 10));
      },
    );
  }

  for (final offset in [
    const Duration(minutes: 5),
    const Duration(minutes: -5),
  ]) {
    test(
      'real fixes resume promptly with a constant ${offset.inMinutes} min phone skew',
      () async {
        await startRecording();
        final id = recording.state.activity!.id;
        Future<void> score(double latitude) => recording.score(
          fixAt(clock.nowUtc().subtract(offset), latitude: latitude),
        );
        await score(45);
        final cubit = buildCubit();
        addTearDown(cubit.close);
        final link = (await cubit.start())!;
        clock.advance(const Duration(seconds: 10));
        await recording.pause();
        clock.advance(const Duration(seconds: 10));
        await recording.pause();
        final resumedAt = clock.nowUtc();
        clock.advance(const Duration(milliseconds: 1500));
        final firstActiveAt = clock.nowUtc();
        await score(45.001);
        // With a 300 s baseline these are the same observations as the delayed
        // pair in the zero-baseline test, but are genuine fresh fixes.
        clock.set(resumedAt.add(const Duration(seconds: 292)));
        await score(45.002);
        clock.advance(const Duration(seconds: 1));
        await score(45.003);
        await cubit.stop();
        final events = await decryptLiveUpdates(link);
        final first = events.firstWhere((u) => u.position.latitude == 45.001);
        expect(first.position.status, SharePointStatus.active);
        expect(first.position.time, firstActiveAt);
        final saved = await repository.fetchSingle(id);
        // The long interval inserts two synthetic signal-loss markers; the
        // four delivered fixes themselves must all still be active.
        expect(saved.points.map((p) => p.status), [
          ActivityPointStatusEntity.active,
          ActivityPointStatusEntity.active,
          ActivityPointStatusEntity.signalLost,
          ActivityPointStatusEntity.signalLost,
          ActivityPointStatusEntity.active,
          ActivityPointStatusEntity.active,
        ]);
      },
    );
  }

  test(
    'active restoration excludes pre-restoration fixes for thirty seconds',
    () async {
      await startRecording();
      final id = recording.state.activity!.id;
      DateTime at(int seconds) => startedAt.add(Duration(seconds: seconds));
      Future<void> score(int receipt, int capture, double latitude) {
        clock.set(at(receipt));
        return recording.score(fixAt(at(capture), latitude: latitude));
      }

      await score(1, 1, 45);
      await score(6, 6, 45.001);
      await recording.close();
      recording = RecordingSession(
        activities: repository,
        score: ScoreActivityUseCase(activities: repository, clock: clock),
        ensureBackgroundTracking: EnsureBackgroundTrackingUseCase(
          location: location,
        ),
        clock: clock,
      );
      clock.set(at(100));
      await recording.resumeOngoing();
      expect(recording.state.isPaused, isFalse);
      final cubit = buildCubit();
      addTearDown(cubit.close);
      final link = (await cubit.start())!;
      await score(101, 98, 60);
      await score(102, 102, 45.002);
      await score(107, 107, 45.003);
      await score(129, 99, 61);
      await cubit.stop();
      await recording.stop();

      final saved = await repository.fetchSingle(id);
      await assertPausedFixesNotPublished(link, saved, [
        45,
        45.001,
        45.002,
        45.003,
      ]);
      expect(recording.state.isRecording, isFalse);
      expect(
        saved.points
            .where((p) => p.position.latitude >= 60)
            .map((p) => p.status),
        [ActivityPointStatusEntity.paused, ActivityPointStatusEntity.paused],
      );
      expect(saved.activeDistanceMeters, closeTo(222.4, 1));
      expect(saved.activeDuration, const Duration(seconds: 10));
    },
  );

  test(
    'a clock jump during a real pause cannot suppress active fixes beyond five minutes',
    () async {
      await startRecording();
      final id = recording.state.activity!.id;
      await recording.score(fixAt(startedAt));
      clock.advance(const Duration(seconds: 10));
      await recording.pause();
      clock.advance(const Duration(minutes: 5));
      final cubit = buildCubit();
      addTearDown(cubit.close);
      final link = (await cubit.start())!;
      await recording.pause();
      final resumedAt = clock.nowUtc();
      for (final (seconds, latitude) in [
        (31, 60.0),
        (299, 61.0),
        (300, 48.86),
      ]) {
        clock.set(resumedAt.add(Duration(seconds: seconds)));
        await recording.score(
          fixAt(
            clock.nowUtc().subtract(const Duration(minutes: 5)),
            latitude: latitude,
          ),
        );
      }
      await cubit.stop();
      final packets = await decryptEveryEvent(link, [relay]);
      expect(
        packets.expand((p) => p.updates).map((u) => u.position.latitude),
        everyElement(lessThan(49)),
      );
      expect(packets.last.updates.last.position.latitude, 48.86);
      expect((await repository.fetchSingle(id)).points.map((p) => p.status), [
        ActivityPointStatusEntity.active,
        ActivityPointStatusEntity.paused,
        ActivityPointStatusEntity.paused,
        ActivityPointStatusEntity.active,
      ]);
    },
  );

  test(
    'real untimestamped fixes are ambiguous only just after resume',
    () async {
      await startRecording();
      final id = recording.state.activity!.id;
      await recording.pause();
      clock.advance(const Duration(seconds: 10));
      await recording.pause();
      clock.advance(const Duration(seconds: 1));
      await recording.score(
        PositionEntity(latitude: 48.85, longitude: 2.35, elevation: 0),
      );
      clock.advance(const Duration(seconds: 1));
      await recording.score(
        PositionEntity(latitude: 48.86, longitude: 2.35, elevation: 0),
      );
      expect((await repository.fetchSingle(id)).points.map((p) => p.status), [
        ActivityPointStatusEntity.paused,
        ActivityPointStatusEntity.active,
      ]);
    },
  );

  test('post-resume evidence only changes the next pause baseline', () async {
    await startRecording();
    final id = recording.state.activity!.id;
    DateTime at(int millis) => startedAt.add(Duration(milliseconds: millis));
    Future<void> score(int receipt, int capture) {
      clock.set(at(receipt));
      return recording.score(fixAt(at(capture)));
    }

    await score(4000, -26000); // The first resume's baseline is 30 s.
    clock.set(at(10000));
    await recording.pause();
    clock.set(at(20000));
    await recording.pause();
    await score(22000, 22000); // Better evidence for the next pause.
    await score(23000, 20500); // Still classified against the 30 s baseline.
    clock.set(at(25000));
    await recording.pause();
    clock.set(at(35000));
    await recording.pause();
    await score(
      36000,
      35500,
    ); // Now inside the private 1 s with a zero baseline.
    await score(36500, 36500);

    final saved = await repository.fetchSingle(id);
    expect(saved.points.map((p) => p.status), [
      ActivityPointStatusEntity.active,
      ActivityPointStatusEntity.active,
      ActivityPointStatusEntity.active,
      ActivityPointStatusEntity.paused,
      ActivityPointStatusEntity.active,
    ]);
  });

  test(
    'real resume anchor uses the resume instant rather than publication time',
    () async {
      await startRecording();
      await recording.score(fixAt(startedAt));
      final publisherClock = FixedClock(startedAt);
      final cubit = buildCubit(publishingClock: publisherClock);
      addTearDown(cubit.close);
      final link = (await cubit.start())!;
      clock.advance(const Duration(seconds: 10));
      publisherClock.set(clock.nowUtc());
      await recording.pause();
      await Future<void>.delayed(Duration.zero);
      clock.advance(const Duration(seconds: 10));
      final resumedAt = clock.nowUtc();
      publisherClock.set(resumedAt.add(const Duration(seconds: 5)));
      await recording.pause();
      clock.advance(const Duration(seconds: 1));
      await recording.score(fixAt(clock.nowUtc(), latitude: 48.86));
      await cubit.stop();
      final live = (await decryptEveryEvent(link, [relay]))
          .where((p) => p.kind == shareLiveKind)
          .map((p) => p.updates.single)
          .toList();
      expect(live[live.length - 3].position.time, resumedAt);
      expect(
        live[live.length - 2].position.time,
        resumedAt.add(const Duration(seconds: 1)),
      );
      expect(live[live.length - 2].position.latitude, 48.86);
    },
  );

  group('paused share privacy', () {
    const active = ActivityPointStatusEntity.active;
    const paused = ActivityPointStatusEntity.paused;
    const lost = ActivityPointStatusEntity.signalLost;

    ActivityPointEntity point(
      Duration offset,
      double latitude,
      ActivityPointStatusEntity status,
    ) => ActivityPointEntity(
      position: fixAt(
        startedAt.add(offset),
        latitude: latitude,
        longitude: latitude / 2,
        elevation: latitude * 2,
        accuracy: latitude / 4,
      ),
      time: startedAt.add(offset),
      status: status,
    );

    ActivityEntity track(List<ActivityPointEntity> points) => ActivityEntity(
      id: 'pause-fixture',
      name: 'Test track',
      description: '',
      createdAt: startedAt,
      startedAt: startedAt,
      stoppedAt: null,
      points: points,
    );

    void noPausedCoordinates(Iterable<ShareUpdate> updates) {
      for (final update in updates) {
        final position = update.position;
        expect(position.latitude, lessThan(55));
        expect(position.longitude, lessThan(27.5));
        expect(position.elevation, lessThan(110));
        expect(position.accuracy, lessThan(13.75));
      }
    }

    testWidgets(
      'freezes the last active fix through a long pause and final flush',
      (tester) async {
        final recording = _ManualRecording();
        final backup = _FakeRelay();
        final reconnected = _FakeRelay();
        var backupOpens = 0;
        final first = point(Duration.zero, 45, active);
        final anchor = point(const Duration(seconds: 3), 46, active);
        // Enter the pause after a signal-loss boundary, not at its coordinate.
        final gap = point(const Duration(seconds: 4), 47, lost);
        final privateFix = point(const Duration(seconds: 5), 60, paused);
        final cubit = buildCubit(
          recordingSource: recording,
          relayUrls: ['wss://primary.example', 'wss://backup.example'],
          relayConnector: (url) async => url.contains('primary')
              ? relay
              : backupOpens++ == 0
              ? backup
              : reconnected,
        );
        addTearDown(recording.close);
        addTearDown(cubit.close);
        recording.show(RecordingState(activity: track([first])));
        final link = (await cubit.start())!;
        await tester.pump();
        clock.advance(const Duration(seconds: 3));
        recording.show(RecordingState(activity: track([first, anchor])));
        await tester.pump();
        clock.advance(const Duration(seconds: 2));
        final pausedActivity = track([first, anchor, gap, privateFix]);
        recording.show(
          RecordingState(activity: pausedActivity, isPaused: true),
        );
        await tester.pump();

        noPausedCoordinates(
          (await decryptEveryEvent(link, [
            relay,
            backup,
          ])).expand((p) => p.updates),
        );
        // A paused recording emits nothing here: cadence cannot depend on GPS.
        clock.advance(LiveShareCubit.liveCadence);
        await tester.pump(LiveShareCubit.liveCadence);
        final heartbeat = (await decryptEveryEvent(link, [relay])).last;
        expect(heartbeat.kind, shareLiveKind);
        expect(heartbeat.updates.single.position.time, clock.nowUtc());
        expect(heartbeat.updates.single.position.latitude, 46);
        clock.advance(const Duration(minutes: 16));
        await tester.pump(const Duration(minutes: 16));
        final latest = (await decryptEveryEvent(link, [relay])).last;
        expect(latest.kind, shareLastKnownKind);
        expect(latest.updates.last.position.time, clock.nowUtc());
        expect(latest.updates.last.position.status, SharePointStatus.paused);

        final alreadySent = relay.sent.length;
        await backup.close();
        await tester.pump();
        clock.advance(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        expect(
          relay.sent,
          hasLength(alreadySent),
          reason: 'catch-up is relay-local',
        );
        final catchUp = (await decryptEveryEvent(link, [reconnected])).single;
        expect(catchUp.kind, shareLastKnownKind);
        expect(
          clock.nowUtc().difference(catchUp.updates.last.position.time),
          lessThan(const Duration(seconds: 10)),
        );
        recording.show(const RecordingState());
        await tester.pump();

        for (final target in [relay, reconnected]) {
          final packets = await decryptEveryEvent(link, [target]);
          expect(packets[packets.length - 2].kind, shareLiveKind);
          expect(packets.last.kind, shareLastKnownKind);
          expect(packets.last.updates.last.finished, isTrue);
          expect(packets[packets.length - 2].updates.single.finished, isTrue);
          final updates = packets.expand((p) => p.updates);
          noPausedCoordinates(updates);
          final pausedUpdates = updates.where(
            (update) => update.position.status == SharePointStatus.paused,
          );
          expect(pausedUpdates, isNotEmpty);
          for (final update in pausedUpdates) {
            expect(update.position.latitude, 46);
            expect(update.position.longitude, 23);
            expect(update.position.elevation, 92);
            expect(update.position.accuracy, 11.5);
            expect(
              update.distanceMeters,
              closeTo(pausedActivity.activeDistanceMeters, .005),
            );
            expect(update.elapsed, pausedActivity.activeDuration);
          }
        }
        noPausedCoordinates(
          (await decryptEveryEvent(link, [backup])).expand((p) => p.updates),
        );
      },
    );

    for (final armed in [false, true]) {
      for (final hasAnchor in [false, true]) {
        testWidgets(
          'paused share ${armed ? 'armed before recording' : 'started during pause'} '
          '${hasAnchor ? 'with' : 'without'} an active fix',
          (tester) async {
            final recording = _ManualRecording();
            final cubit = buildCubit(recordingSource: recording);
            addTearDown(recording.close);
            addTearDown(cubit.close);
            final saved = [
              if (hasAnchor) point(Duration.zero, 44, active),
              point(const Duration(seconds: 2), 60, paused),
            ];
            final alreadyPaused = RecordingState(
              activity: track(saved),
              isPaused: true,
            );
            clock.advance(const Duration(seconds: 2));
            if (!armed) recording.show(alreadyPaused);
            final link = (await cubit.start())!;
            if (armed) recording.show(alreadyPaused);
            await tester.pump();
            final initial = await decryptEveryEvent(link, [relay]);
            final updates = initial.expand((p) => p.updates);
            noPausedCoordinates(updates);
            if (hasAnchor) {
              expect(
                initial.map((p) => p.kind).toSet(),
                containsAll([shareLiveKind, shareLastKnownKind]),
              );
              expect(updates.map((update) => update.position.status).toSet(), {
                SharePointStatus.paused,
              });
              expect(
                updates.every((update) => update.position.latitude == 44),
                isTrue,
              );
            } else {
              expect(initial, isEmpty);
            }
            clock.advance(const Duration(seconds: 6));
            // Resume and append a previously buffered paused fix and the first
            // active fix in one recording state.
            recording.show(
              RecordingState(
                activity: track([
                  ...saved,
                  point(const Duration(seconds: 3), 61, paused),
                  point(const Duration(seconds: 5), 49, active),
                ]),
                lastResumedAt: startedAt.add(const Duration(seconds: 4)),
              ),
            );
            await tester.pump();
            final liveAfterResume = (await decryptEveryEvent(link, [
              relay,
            ])).where((p) => p.kind == shareLiveKind).last.updates.single;
            expect(liveAfterResume.position.latitude, 49);
            expect(
              liveAfterResume.position.time,
              startedAt.add(const Duration(seconds: 5)),
            );
            await cubit.stop();
            final all = await decryptEveryEvent(link, [relay]);
            noPausedCoordinates(all.expand((p) => p.updates));
            expect(all.last.kind, shareLastKnownKind);
            expect(all.last.updates.last.position.latitude, 49);
            expect(
              all.last.updates.last.position.status,
              SharePointStatus.active,
            );
          },
        );
      }
    }

    testWidgets(
      'a whole pause batched between active emissions does not leak',
      (tester) async {
        final recording = _ManualRecording();
        final cubit = buildCubit(recordingSource: recording);
        addTearDown(recording.close);
        addTearDown(cubit.close);
        final first = point(Duration.zero, 44, active);
        recording.show(RecordingState(activity: track([first])));
        final link = (await cubit.start())!;
        await tester.pump();
        clock.advance(const Duration(seconds: 4));
        recording.show(
          RecordingState(
            activity: track([
              first,
              point(const Duration(seconds: 3), 61, paused),
              point(const Duration(seconds: 4), 49, active),
            ]),
          ),
        );
        await tester.pump();
        await cubit.stop();
        final all = await decryptEveryEvent(link, [relay]);
        noPausedCoordinates(all.expand((packet) => packet.updates));
        expect(all.last.updates.last.position.latitude, 49);
      },
    );

    testWidgets('expiry cancels the paused heartbeat without a final publish', (
      tester,
    ) async {
      final recording = _ManualRecording();
      final cubit = buildCubit(recordingSource: recording);
      addTearDown(recording.close);
      addTearDown(cubit.close);
      recording.show(
        RecordingState(
          activity: track([point(Duration.zero, 44, active)]),
          isPaused: true,
        ),
      );
      final link = (await cubit.start())!;
      await tester.pump();
      final before = relay.sent.length;
      clock.advance(LiveShareCubit.shareLifetime);
      await tester.pump(LiveShareCubit.shareLifetime);
      await tester.pump(const Duration(seconds: 20));
      expect(relay.sent, hasLength(before));
      expect(cubit.state.isActive, isFalse);
      expect(relay.closed, isTrue);
      final existing = await decryptEveryEvent(link, [relay]);
      noPausedCoordinates(existing.expand((packet) => packet.updates));
      expect(
        existing.expand((packet) => packet.updates).every((u) => !u.finished),
        isTrue,
      );
    });
  });

  group('share configuration', () {
    for (final viewer in ['', 'http://remote.example']) {
      test('rejects viewer URL "$viewer"', () {
        final cubit = buildCubit(viewerBase: viewer);
        addTearDown(cubit.close);

        expect(cubit.isConfigured, isFalse);
      });
    }

    final invalidRelayLists = {
      'no relays': <String>[],
      'an empty relay URL': [''],
      'a plaintext relay URL': ['ws://relay.example'],
      'more than eight relays': [
        for (var i = 0; i < 9; i++) 'wss://relay$i.example',
      ],
    };
    for (final entry in invalidRelayLists.entries) {
      test('rejects ${entry.key}', () {
        final cubit = buildCubit(relayUrls: entry.value);
        addTearDown(cubit.close);

        expect(cubit.isConfigured, isFalse);
      });
    }

    for (final viewer in ['https://viewer.example', 'http://localhost:8080']) {
      test('accepts $viewer with a secure relay', () {
        final cubit = buildCubit(viewerBase: viewer);
        addTearDown(cubit.close);

        expect(cubit.isConfigured, isTrue);
      });
    }
  });

  test('refuses to create a link when the build has no viewer', () async {
    await startRecording();
    final cubit = buildCubit(viewerBase: '');
    addTearDown(cubit.close);

    await expectLater(cubit.start(), throwsStateError);
    expect(cubit.state.isActive, isFalse);
  });

  test('publishes throttled live events and a decryptable snapshot', () async {
    await startRecording();
    final cubit = buildCubit();
    addTearDown(cubit.close);
    final link = (await cubit.start())!;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    for (final seconds in [1, 5, 11, 31]) {
      unawaited(
        recording.score(fixAt(startedAt.add(Duration(seconds: seconds)))),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }

    final events = relay.sent.map(Event.deserialize).toList();
    expect(events.where((event) => event.kind == shareLiveKind), hasLength(3));
    expect(
      events.where((event) => event.kind == shareLastKnownKind),
      hasLength(2),
    );

    final descriptor = ShareLink.parse(link);
    final keys = deriveShareKeys(shareSecret: descriptor.shareSecret);
    final snapshotEvent = events.lastWhere(
      (event) => event.kind == shareLastKnownKind,
    );
    final snapshot = await decryptShareSnapshot(
      payload: snapshotEvent.content,
      recipientSecretKey: keys.recipientSecretKey,
      publisherPublicKey: descriptor.publisherPublicKey,
    );
    expect(snapshot.updates, hasLength(3));
    expect(
      snapshot.updates.last.position.time,
      startedAt.add(const Duration(seconds: 31)),
    );
    expect(snapshot.updates.map((update) => update.startedAt), {startedAt});
    expect(cubit.state.connectedRelays, 1);
  });

  test('password-protected links derive off the UI isolate boundary', () async {
    await startRecording();
    final cubit = buildCubit();
    addTearDown(cubit.close);

    final link = (await cubit.start(password: 'separate passphrase'))!;

    expect(ShareLink.parse(link).passwordProtected, isTrue);
    expect(cubit.state.isActive, isTrue);
  });

  test('a recording ending during derivation cancels its share', () async {
    await startRecording();
    final cubit = buildCubit();
    addTearDown(cubit.close);

    final firstActivityId = recording.state.activity!.id;
    final starting = cubit.start(password: 'separate passphrase');
    expect(cubit.state.isStarting, isTrue);
    await recording.stop();
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.status, LiveShareStatus.idle);

    clock.advance(const Duration(minutes: 1));
    await startRecording();
    expect(recording.state.activity!.id, isNot(firstActivityId));
    expect(await starting, isNull);
    expect(cubit.state.status, LiveShareStatus.idle);
    expect(cubit.state.error, isNull);
    expect(relayConnections, 0);
    expect(relay.sent, isEmpty);
  });

  test(
    'a recording starting and ending during derivation cancels it',
    () async {
      final cubit = buildCubit();
      addTearDown(cubit.close);

      expect(recording.state.activity, isNull);
      final starting = cubit.start(password: 'separate passphrase');
      await startRecording();
      expect(cubit.state.isStarting, isTrue);
      await recording.stop();
      await Future<void>.delayed(Duration.zero);
      expect(cubit.state.status, LiveShareStatus.idle);
      expect(await starting, isNull);
      expect(cubit.state.error, isNull);
      expect(relayConnections, 0);
    },
  );

  test('stopping during derivation opens no relay', () async {
    final cubit = buildCubit();
    addTearDown(cubit.close);

    final starting = cubit.start(password: 'separate passphrase');
    expect(cubit.state.isStarting, isTrue);
    await cubit.stop();
    expect(cubit.state.status, LiveShareStatus.idle);
    expect(await starting, isNull);
    expect(cubit.state.status, LiveShareStatus.idle);
    expect(cubit.state.error, isNull);
    expect(relayConnections, 0);
  });

  test('closing during derivation opens no relay or emits an error', () async {
    final cubit = buildCubit();
    final starting = cubit.start(password: 'separate passphrase');
    expect(cubit.state.isStarting, isTrue);
    await cubit.close();

    expect(await starting, isNull);
    expect(cubit.state.error, isNull);
    expect(relayConnections, 0);
  });

  test(
    'a password share armed before recording follows its first activity',
    () async {
      final cubit = buildCubit();
      addTearDown(cubit.close);
      const password = 'separate passphrase';

      final link = (await cubit.start(password: password))!;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(cubit.state.isActive, isTrue);
      expect(relay.sent, isEmpty, reason: 'nothing to publish while armed');

      await startRecording();
      unawaited(
        recording.score(fixAt(startedAt.add(const Duration(seconds: 1)))),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final idle = cubit.stream.firstWhere(
        (state) => state.status == LiveShareStatus.idle,
      );
      await recording.stop();
      await idle;

      final updates = await decryptLiveUpdates(link, password: password);
      expect(updates, hasLength(2));
      expect(
        updates.map((update) => update.startedAt),
        everyElement(startedAt),
      );
      expect(updates.map((update) => update.finished), [false, true]);
      expect(relay.closed, isTrue);
    },
  );

  test('stop ignores new GPS fixes during the final flush', () async {
    final flushing = Completer<void>();
    final releaseFlush = Completer<void>();
    final cubit = buildCubit(
      encryptUpdate:
          ({
            required update,
            required publisherSecretKey,
            required recipientPublicKey,
          }) async {
            if (update.finished) {
              flushing.complete();
              await releaseFlush.future;
            }
            return encryptShareUpdate(
              update: update,
              publisherSecretKey: publisherSecretKey,
              recipientPublicKey: recipientPublicKey,
            );
          },
    );
    addTearDown(cubit.close);
    await startRecording();
    final link = (await cubit.start())!;
    final firstFix = startedAt.add(const Duration(seconds: 1));
    await recording.score(fixAt(firstFix));
    await Future<void>.delayed(Duration.zero);

    final stopping = cubit.stop();
    await flushing.future;
    final newFix = startedAt.add(const Duration(seconds: 12));
    await recording.score(fixAt(newFix));
    await Future<void>.delayed(Duration.zero);
    releaseFlush.complete();
    await stopping;
    expect(recording.state.activity!.points.last.time, newFix);

    final descriptor = ShareLink.parse(link);
    final keys = deriveShareKeys(shareSecret: descriptor.shareSecret);
    final snapshotEvent = relay.sent
        .map(Event.deserialize)
        .lastWhere((event) => event.kind == shareLastKnownKind);
    final snapshot = await decryptShareSnapshot(
      payload: snapshotEvent.content,
      recipientSecretKey: keys.recipientSecretKey,
      publisherPublicKey: descriptor.publisherPublicKey,
    );
    expect(snapshot.updates.map((update) => update.position.time), [
      firstFix,
      firstFix,
    ]);
    expect(snapshot.updates.map((update) => update.finished), [false, true]);
    expect(relay.closed, isTrue);
  });

  test('stop tears down even if the publish queue is stalled', () async {
    final publishing = Completer<void>();
    final releasePublish = Completer<void>();
    final cubit = buildCubit(
      publishFlushTimeout: const Duration(milliseconds: 10),
      encryptUpdate:
          ({
            required update,
            required publisherSecretKey,
            required recipientPublicKey,
          }) async {
            if (!publishing.isCompleted) publishing.complete();
            await releasePublish.future;
            return encryptShareUpdate(
              update: update,
              publisherSecretKey: publisherSecretKey,
              recipientPublicKey: recipientPublicKey,
            );
          },
    );
    addTearDown(cubit.close);
    await startRecording();
    await cubit.start();
    await recording.score(fixAt(startedAt.add(const Duration(seconds: 1))));
    await publishing.future;

    final stopping = cubit.stop();
    try {
      await stopping.timeout(const Duration(seconds: 1));
      expect(cubit.state.status, LiveShareStatus.idle);
      expect(cubit.state.error, isNull);
      expect(relay.closed, isTrue);
    } finally {
      releasePublish.complete();
      await stopping;
    }
    expect(relay.sent, isEmpty);
  });

  group('terminal relay acknowledgements', () {
    const mainUrl = 'wss://relay.example';
    const otherUrl = 'wss://other.example';

    for (final paused in [false, true]) {
      test(
        'keeps both relays open for each terminal OK (paused=$paused)',
        () async {
          final pending = _FakeRelay(autoAck: false);
          final fast = _FakeRelay();
          final cubit = buildCubit(
            relayUrls: [mainUrl, otherUrl],
            relayConnector: (url) async => url == mainUrl ? pending : fast,
            publishFlushTimeout: const Duration(seconds: 1),
          );
          addTearDown(cubit.close);
          await startRecording();
          final link = (await cubit.start())!;
          await recording.score(
            fixAt(startedAt.add(const Duration(seconds: 1))),
          );
          await Future<void>.delayed(Duration.zero);
          if (paused) {
            clock.advance(const Duration(seconds: 2));
            await recording.pause();
            await Future<void>.delayed(Duration.zero);
          }
          final ordinary = pending.sent.last;
          final stopped = cubit.stop();
          await Future<void>.delayed(Duration.zero);
          final [live, snapshot] = pending.sent.reversed
              .take(2)
              .toList()
              .reversed
              .toList();
          expect(fast.sent.sublist(fast.sent.length - 2), [live, snapshot]);
          expect(pending.closed, isFalse);
          pending.ack(ordinary);
          pending.ack(live);
          pending.ack(live);
          await Future<void>.delayed(Duration.zero);
          expect(pending.closed, isFalse);
          expect(cubit.state.isActive, isTrue);
          pending.ack(
            snapshot,
            accepted: false,
            reason: 'duplicate: already stored',
          );
          await stopped.timeout(const Duration(milliseconds: 750));
          expect(pending.closed, isTrue);
          expect(fast.closed, isTrue);
          final events = await decryptEveryEvent(link, [pending]);
          expect(events.last.updates.last.finished, isTrue);
          expect(
            events.last.updates.last.position.status,
            paused ? SharePointStatus.paused : SharePointStatus.active,
          );
        },
      );
    }

    for (final result in [
      'refused',
      'closed',
      'silent',
      'expired',
      'new share',
    ]) {
      test('handles a terminal relay that is $result', () async {
        final records = <String>[];
        final logSubscription = Logger.root.onRecord.listen((record) {
          final message = logs.logger.sanitize(record.message);
          records.add(message);
        });
        addTearDown(logSubscription.cancel);
        final pending = _FakeRelay(autoAck: false);
        final next = _FakeRelay();
        var connections = 0;
        final timeout = result == 'silent'
            ? const Duration(milliseconds: 150)
            : const Duration(seconds: 2);
        final cubit = buildCubit(
          relayConnector: (_) async => connections++ == 0 ? pending : next,
          publishFlushTimeout: timeout,
        );
        addTearDown(cubit.close);
        await startRecording();
        void Function()? expire;
        final oldLink = (await runZoned(
          cubit.start,
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, delay, callback) {
              final timer = parent.createTimer(zone, delay, callback);
              if (delay == LiveShareCubit.shareLifetime) {
                expire = () {
                  timer.cancel();
                  callback();
                };
              }
              return timer;
            },
          ),
        ))!;
        await recording.score(fixAt(startedAt.add(const Duration(seconds: 1))));
        await Future<void>.delayed(Duration.zero);
        final stopped = cubit.stop();
        await Future<void>.delayed(Duration.zero);
        expect(pending.closed, isFalse);

        switch (result) {
          case 'refused':
            pending.ack(
              pending.sent.last,
              accepted: false,
              reason:
                  '\u202erate-limited: ${Event.deserialize(pending.sent.last).id} private test text',
            );
          case 'closed':
            await pending.close();
          case 'expired':
            clock.advance(LiveShareCubit.shareLifetime);
            expire!();
          case 'new share':
            final link = await cubit.start();
            expect(link, isNotNull);
            expect(link, isNot(oldLink));
          case 'silent':
            break;
        }
        await stopped.timeout(const Duration(milliseconds: 750));
        expect(pending.closed, isTrue);
        expect(
          records.where(
            (message) => message.startsWith('Live share terminal relay:'),
          ),
          [
            'Live share terminal relay: relay.example '
                '${result == 'refused' ? 'refused (rate-limited)' : 'no answer'}',
          ],
        );
        if (result == 'silent') {
          expect(
            records,
            contains('Timed out flushing the final live share update'),
          );
        }
        if (result == 'new share') {
          expect(next.closed, isFalse);
          expect(cubit.state.connectedRelays, 1);
          expect(cubit.state.isActive, isTrue);
        } else {
          expect(cubit.state.status, LiveShareStatus.idle);
        }
      });
    }
  });

  group('terminal relay reconnect', () {
    const connectedUrl = 'wss://connected.example';
    const disconnectedUrl = 'wss://disconnected.example';

    for (final scenario in [
      'reachable',
      'mixed',
      'unreachable',
      'late',
      'expired',
      'rejected',
    ]) {
      test(scenario, () async {
        final firstSnapshot = Completer<void>();
        final connectedEnd = Completer<void>();
        final lateClose = Completer<void>();
        final replacementSent = Completer<void>();
        var replacementFrames = 0;
        final replacement = _FakeRelay(
          autoAck: false,
          onSend: (_) {
            if (++replacementFrames == 2) replacementSent.complete();
          },
          onClose: () async {
            lateClose.complete();
          },
        );
        final pending = Completer<LiveShareRelay>();
        final missing = _FakeRelay(
          onSend: (_) {
            if (scenario != 'mixed' && !firstSnapshot.isCompleted) {
              firstSnapshot.complete();
            }
          },
        );
        final healthy = _FakeRelay(
          onSend: (message) {
            if (Event.deserialize(message).kind != shareLastKnownKind) return;
            if (!firstSnapshot.isCompleted) {
              firstSnapshot.complete();
            } else {
              connectedEnd.complete();
            }
          },
        );
        final nextRelay = _FakeRelay();
        var attempts = 0;
        final mix = scenario == 'mixed';
        final cubit = buildCubit(
          relayUrls: [disconnectedUrl, if (mix) connectedUrl],
          publishFlushTimeout: const Duration(milliseconds: 250),
          relayConnector: (url) async {
            if (url == connectedUrl) return healthy;
            attempts++;
            if (attempts == 1) return missing;
            if (attempts > 2) return nextRelay;
            if (scenario == 'unreachable' ||
                scenario == 'late' ||
                scenario == 'expired' ||
                mix) {
              return pending.future;
            }
            return replacement;
          },
        );
        addTearDown(cubit.close);
        await startRecording();
        final ready = cubit.stream.firstWhere(
          (state) => state.connectedRelays == (mix ? 2 : 1),
        );
        final link = ShareLink.parse((await cubit.start())!);
        await ready;
        await recording.score(fixAt(startedAt.add(const Duration(seconds: 1))));
        await firstSnapshot.future.timeout(const Duration(seconds: 1));
        final disconnected = cubit.stream.firstWhere(
          (state) => state.connectedRelays == (mix ? 1 : 0),
        );
        if (scenario == 'rejected') {
          missing.addIncoming(_relayOk(false, 'auth-required: fixture'));
        } else {
          await missing.close();
        }
        await disconnected;

        final stopped = cubit.stop();
        if (scenario == 'late') {
          expect(identical(cubit.stop(), stopped), isTrue);
        }
        if (scenario == 'expired') {
          clock.advance(LiveShareCubit.shareLifetime);
          pending.complete(replacement);
        }
        if (mix) {
          await connectedEnd.future.timeout(const Duration(milliseconds: 200));
          expect(replacement.sent, isEmpty);
          pending.complete(replacement);
        }
        if (scenario == 'reachable' || mix) {
          await replacementSent.future.timeout(const Duration(seconds: 1));
          expect(replacement.closed, isFalse);
          replacement.ack(replacement.sent.first);
          await Future<void>.delayed(Duration.zero);
          expect(replacement.closed, isFalse);
          replacement.ack(replacement.sent.last);
        }
        await stopped.timeout(const Duration(seconds: 1));
        expect(cubit.state.status, LiveShareStatus.idle);
        expect(
          attempts,
          scenario == 'rejected' ? 1 : 2,
          reason: 'one attempt between disconnect and idle unless rejected',
        );

        if (scenario == 'unreachable' ||
            scenario == 'expired' ||
            scenario == 'rejected') {
          expect(replacement.sent, isEmpty);
          if (scenario == 'expired') {
            await lateClose.future.timeout(const Duration(seconds: 1));
            expect(replacement.closed, isTrue);
          }
          return;
        }
        if (scenario == 'late') {
          final nextReady = cubit.stream.firstWhere(
            (state) => state.connectedRelays == 1,
          );
          final next = ShareLink.parse((await cubit.start())!);
          await nextReady;
          expect(next.publisherPublicKey, isNot(link.publisherPublicKey));
          pending.complete(replacement);
          await lateClose.future.timeout(const Duration(seconds: 1));
          expect(replacement.sent, isEmpty);
          expect(nextRelay.closed, isFalse);
          expect(cubit.state.status, LiveShareStatus.active);
          expect(attempts, 3);
          return;
        }

        final events = replacement.sent.map(Event.deserialize).toList();
        expect(events.map((event) => event.kind), [
          shareLiveKind,
          shareLastKnownKind,
        ]);
        final keys = deriveShareKeys(shareSecret: link.shareSecret);
        final finalUpdate = await decryptShareUpdate(
          payload: events.first.content,
          recipientSecretKey: keys.recipientSecretKey,
          publisherPublicKey: link.publisherPublicKey,
        );
        final finalSnapshot = await decryptShareSnapshot(
          payload: events.last.content,
          recipientSecretKey: keys.recipientSecretKey,
          publisherPublicKey: link.publisherPublicKey,
        );
        expect(finalUpdate.finished, isTrue);
        expect(finalSnapshot.updates.last.finished, isTrue);
        expect(
          finalSnapshot.updates.last.position.time,
          finalUpdate.position.time,
        );
        expect(replacement.closed, isTrue);
        if (mix) {
          expect(
            replacement.sent,
            healthy.sent.sublist(healthy.sent.length - 2),
          );
        }
      });
    }
  });

  test(
    'stop reaches idle and closes other relays despite a stalled close',
    () async {
      final releaseClose = Completer<void>();
      final slowRelay = _FakeRelay(onClose: () => releaseClose.future);
      final cubit = buildCubit(
        relayUrls: ['wss://slow.example', 'wss://healthy.example'],
        relayConnector: (url) async => url.contains('slow') ? slowRelay : relay,
      );
      addTearDown(cubit.close);
      await cubit.start();

      final stopping = cubit.stop();
      try {
        await Future<void>.delayed(Duration.zero);
        expect(cubit.state.status, LiveShareStatus.idle);
        expect(relay.closed, isTrue);
        await stopping.timeout(const Duration(seconds: 2));
      } finally {
        releaseClose.complete();
        await stopping;
      }
    },
  );

  test('a throwing close does not prevent other relay cleanup', () async {
    final broken = _FakeRelay(onClose: () => throw StateError('close failed'));
    final cubit = buildCubit(
      relayUrls: ['wss://broken.example', 'wss://healthy.example'],
      relayConnector: (url) async => url.contains('broken') ? broken : relay,
    );
    addTearDown(cubit.close);
    await cubit.start();

    await cubit.stop();

    expect(cubit.state.status, LiveShareStatus.idle);
    expect(relay.closed, isTrue);
  });

  test('overlapping stops detach each relay only once', () async {
    final releaseClose = Completer<void>();
    final closeEntered = Completer<void>();
    final oldRelay = _FakeRelay(
      onClose: () {
        if (!closeEntered.isCompleted) closeEntered.complete();
        return releaseClose.future;
      },
    );
    final cubit = buildCubit(relayConnector: (_) async => oldRelay);
    addTearDown(cubit.close);
    await cubit.start();

    final stopping = cubit.stop();
    await closeEntered.future;
    final stoppingAgain = cubit.stop();
    try {
      await Future<void>.delayed(Duration.zero);
      expect(oldRelay.closeCalls, 1);
    } finally {
      releaseClose.complete();
      await Future.wait([stopping, stoppingAgain]);
    }
  });

  test('old cleanup cannot close a new relay at the same URL', () async {
    final cancelEntered = Completer<void>();
    final releaseCancel = Completer<void>();
    final oldRelay = _FakeRelay(
      onCancel: () {
        cancelEntered.complete();
        return releaseCancel.future;
      },
    );
    var connections = 0;
    final cubit = buildCubit(
      relayConnector: (_) async => connections++ == 0 ? oldRelay : relay,
    );
    addTearDown(cubit.close);
    await cubit.start();
    oldRelay.addIncoming(_relayOk(false, 'auth-required: fixture'));
    await cancelEntered.future;

    try {
      await cubit.stop().timeout(const Duration(seconds: 2));
      final newLink = await cubit.start();
      expect(newLink, isNotNull);
      releaseCancel.complete();
      await Future<void>.delayed(Duration.zero);

      expect(relay.closed, isFalse);
      expect(cubit.state.link, newLink);
      expect(cubit.state.connectedRelays, 1);
    } finally {
      if (!releaseCancel.isCompleted) releaseCancel.complete();
    }
  });

  test('rejects starts as soon as close begins', () async {
    final cubit = buildCubit();
    final closing = cubit.close();
    final link = await cubit.start();
    await closing;

    expect(link, isNull);
    expect(relayConnections, 0);
  });

  test('opens each distinct configured relay only once in order', () async {
    const urls = ['wss://relay.example/Path', 'wss://relay.example/path'];
    final opened = <String>[];
    final cubit = buildCubit(
      relayUrls: [urls.first, urls.last, urls.first],
      relayConnector: (url) async {
        opened.add(url);
        return _FakeRelay();
      },
    );
    addTearDown(cubit.close);

    final link = (await cubit.start())!;
    expect(opened, urls);
    expect(ShareLink.parse(link).relays, urls);
    expect(cubit.state.totalRelays, urls.length);
  });

  test('share expires while paused without a new fix', () async {
    await startRecording();
    final cubit = buildCubit();
    addTearDown(cubit.close);
    void Function()? expire;
    final link = (await runZoned(
      cubit.start,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) {
          if (delay == LiveShareCubit.shareLifetime) expire = callback;
          return parent.createTimer(zone, delay, callback);
        },
      ),
    ))!;
    await recording.score(fixAt(startedAt.add(const Duration(seconds: 1))));
    clock.advance(const Duration(seconds: 2));
    await recording.pause();
    await Future<void>.delayed(Duration.zero);
    expect(
      (await decryptLiveUpdates(link)).last.position.status,
      SharePointStatus.paused,
    );
    expect(recording.state.isPaused, isTrue);
    expect(cubit.state.isActive, isTrue);

    clock.advance(LiveShareCubit.shareLifetime);
    expire?.call();
    await Future<void>.delayed(Duration.zero);

    expect(cubit.state.status, LiveShareStatus.idle);
    expect(relay.closed, isTrue);
  });

  test(
    'does not reconnect after expiry even before the expiry timer fires',
    () async {
      final cubit = buildCubit();
      addTearDown(cubit.close);
      void Function()? reconnect;
      await runZoned(
        cubit.start,
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, delay, callback) {
            final timer = parent.createTimer(zone, delay, callback);
            if (delay == const Duration(seconds: 1)) {
              reconnect = () {
                timer.cancel();
                callback();
              };
            }
            return timer;
          },
        ),
      );
      await relay.close();
      await Future<void>.delayed(Duration.zero);
      expect(reconnect, isNotNull);

      clock.advance(LiveShareCubit.shareLifetime);
      reconnect!();
      await Future<void>.delayed(Duration.zero);

      expect(relayConnections, 1);
      expect(cubit.state.status, LiveShareStatus.idle);
    },
  );

  test('slow relay catch-up cannot replace the final snapshot', () async {
    final connecting = Completer<LiveShareRelay>();
    final initialSnapshot = Completer<void>();
    final catchUpEncrypting = Completer<void>();
    final releaseCatchUp = Completer<String>.sync();
    final ordinaryUpdate = Completer<void>();
    var publishingAfterCatchUp = false;
    String? finalContent;
    final healthy = _FakeRelay(
      onSend: (message) {
        final event = Event.deserialize(message);
        if (event.kind == shareLastKnownKind && !initialSnapshot.isCompleted) {
          initialSnapshot.complete();
        }
        if (event.kind == shareLiveKind &&
            publishingAfterCatchUp &&
            !ordinaryUpdate.isCompleted) {
          ordinaryUpdate.complete();
        }
      },
    );
    late String initialContent;
    final slow = _FakeRelay(
      onSend: (message) {
        if (Event.deserialize(message).content == finalContent) {
          releaseCatchUp.complete(initialContent);
        }
      },
    );
    final cubit = buildCubit(
      relayUrls: ['wss://healthy.example', 'wss://slow.example'],
      relayConnector: (url) async =>
          url.contains('slow') ? await connecting.future : healthy,
      encryptSnapshot:
          ({
            required snapshot,
            required publisherSecretKey,
            required recipientPublicKey,
          }) {
            if (initialSnapshot.isCompleted &&
                !snapshot.updates.last.finished) {
              catchUpEncrypting.complete();
              return releaseCatchUp.future;
            }
            return encryptShareSnapshot(
              snapshot: snapshot,
              publisherSecretKey: publisherSecretKey,
              recipientPublicKey: recipientPublicKey,
            ).then((content) {
              if (snapshot.updates.last.finished) {
                finalContent = content;
              } else {
                initialContent = content;
              }
              return content;
            });
          },
    );
    addTearDown(cubit.close);
    await startRecording();
    final link = (await cubit.start())!;
    await recording.score(fixAt(startedAt.add(const Duration(seconds: 1))));
    const deadline = Duration(seconds: 2);
    await initialSnapshot.future.timeout(deadline);
    connecting.complete(slow);
    await catchUpEncrypting.future.timeout(deadline);

    try {
      publishingAfterCatchUp = true;
      await recording.score(fixAt(startedAt.add(const Duration(seconds: 12))));
      await ordinaryUpdate.future.timeout(deadline);
      await cubit.stop().timeout(deadline);
      expect(releaseCatchUp.isCompleted, isTrue);
    } finally {
      if (!releaseCatchUp.isCompleted) releaseCatchUp.complete(initialContent);
    }
    final lastSnapshot = slow.sent
        .map(Event.deserialize)
        .lastWhere((event) => event.kind == shareLastKnownKind);
    final descriptor = ShareLink.parse(link);
    final snapshot = await decryptShareSnapshot(
      payload: lastSnapshot.content,
      recipientSecretKey: deriveShareKeys(
        shareSecret: descriptor.shareSecret,
      ).recipientSecretKey,
      publisherPublicKey: descriptor.publisherPublicKey,
    );
    expect(snapshot.updates.last.finished, isTrue);
  });

  test('stopping announces the end, once, and in the snapshot too', () async {
    await startRecording();
    final cubit = buildCubit();
    addTearDown(cubit.close);
    final link = (await cubit.start())!;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    unawaited(
      recording.score(fixAt(startedAt.add(const Duration(seconds: 1)))),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));

    unawaited(recording.stop());
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final updates = await decryptLiveUpdates(link);
    expect(updates.last.finished, isTrue);
    expect(
      updates.where((update) => update.finished),
      hasLength(1),
      reason: 'the recording stream keeps emitting; the end is announced once',
    );

    // A viewer opening the link afterwards only has the snapshot to read.
    final descriptor = ShareLink.parse(link);
    final keys = deriveShareKeys(shareSecret: descriptor.shareSecret);
    final snapshotEvent = relay.sent
        .map(Event.deserialize)
        .lastWhere((event) => event.kind == shareLastKnownKind);
    final snapshot = await decryptShareSnapshot(
      payload: snapshotEvent.content,
      recipientSecretKey: keys.recipientSecretKey,
      publisherPublicKey: descriptor.publisherPublicKey,
    );
    expect(snapshot.updates.last.finished, isTrue);

    expect(cubit.state.isActive, isFalse);
    expect(relay.closed, isTrue);
  });

  test(
    'the terminal snapshot replaces a snapshot sent in the same second',
    () async {
      await startRecording();
      final firstSnapshot = Completer<void>();
      relay = _FakeRelay(
        onSend: (_) {
          if (relay.sent.length == 2) firstSnapshot.complete();
        },
      );
      final cubit = buildCubit();
      addTearDown(cubit.close);
      final connected = cubit.stream.firstWhere(
        (state) => state.connectedRelays == 1,
      );
      await cubit.start();
      await connected;
      await recording.score(fixAt(startedAt));
      await firstSnapshot.future.timeout(const Duration(seconds: 2));
      await cubit.stop();

      final snapshots = relay.sent
          .map(Event.deserialize)
          .where((event) => event.kind == shareLastKnownKind)
          .toList();
      final second = startedAt.millisecondsSinceEpoch ~/ 1000;
      expect(snapshots.map((event) => event.createdAt), [second, second + 1]);
    },
  );

  test('publishes pause and resume without waiting for another fix', () async {
    await startRecording();
    final cubit = buildCubit();
    addTearDown(cubit.close);
    final link = (await cubit.start())!;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    unawaited(
      recording.score(fixAt(startedAt.add(const Duration(seconds: 1)))),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    relay.sent.clear();

    clock.advance(const Duration(seconds: 2));
    unawaited(recording.pause());
    await Future<void>.delayed(const Duration(milliseconds: 40));
    clock.advance(const Duration(seconds: 3));
    unawaited(recording.pause());
    await Future<void>.delayed(const Duration(milliseconds: 40));

    final updates = await decryptLiveUpdates(link);
    expect(updates.map((update) => update.position.status), [
      SharePointStatus.paused,
      SharePointStatus.active,
    ]);
    expect(updates.map((update) => update.position.time), [
      startedAt.add(const Duration(seconds: 2)),
      startedAt.add(const Duration(seconds: 5)),
    ]);
    expect(updates.map((update) => update.startedAt), {startedAt});
  });

  test('a share that no relay has answered is not reconnecting', () async {
    await startRecording();
    final cubit = LiveShareCubit(
      recording: recording,
      relayConnector: (_) async => throw StateError('no network'),
      clock: clock,
      random: Random(7),
      viewerBase: 'http://localhost:8080',
      relayUrls: const ['wss://relay.example'],
    );
    addTearDown(cubit.close);

    await cubit.start();
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(cubit.state.isActive, isTrue);
    expect(cubit.state.connectedRelays, 0);
    // The distinction the button reads: nothing has ever had this link.
    expect(cubit.state.everConnected, isFalse);
  });

  test('a relay that answered once leaves the share reconnecting', () async {
    await startRecording();
    final cubit = buildCubit();
    addTearDown(cubit.close);

    await cubit.start();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.connectedRelays, 1);
    expect(cubit.state.everConnected, isTrue);

    await relay.close();
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(cubit.state.connectedRelays, 0);
    expect(cubit.state.everConnected, isTrue);
  });

  test('publishes anonymously after a NIP-42 challenge', () async {
    await startRecording();
    final snapshotSent = Completer<void>();
    relay = _FakeRelay(
      onSend: (message) {
        final event = Event.deserialize(message);
        relay.addIncoming(_relayOk(true, '', id: event.id));
        if (event.kind == shareLastKnownKind && !snapshotSent.isCompleted) {
          snapshotSent.complete();
        }
      },
    );
    final cubit = buildCubit();
    addTearDown(cubit.close);
    final connected = cubit.stream.firstWhere(
      (state) => state.connectedRelays == 1,
    );
    await cubit.start();
    await connected;
    final beforeChallenge = cubit.state;
    relay.addIncoming('["AUTH","challenge"]');
    await Future<void>.delayed(Duration.zero);

    expect(cubit.state, same(beforeChallenge));
    expect(relay.closed, isFalse);
    expect(relay.sent, isEmpty, reason: 'never answer the challenge');

    await recording.score(fixAt(startedAt.add(const Duration(seconds: 1))));
    await snapshotSent.future.timeout(const Duration(seconds: 2));
    expect(relay.sent.map((message) => Event.deserialize(message).kind), [
      shareLiveKind,
      shareLastKnownKind,
    ]);
    expect(cubit.state.connectedRelays, 1);
    expect(cubit.state.rejectedRelays, 0);
    expect(cubit.state.error, isNull);
    expect(relayConnections, 1);
  });

  for (final reason in ['auth-required', 'restricted', 'blocked']) {
    test('rejects a challenged relay on a real $reason refusal', () async {
      final cubit = buildCubit();
      addTearDown(cubit.close);
      final connected = cubit.stream.firstWhere(
        (state) => state.connectedRelays == 1,
      );
      final oneSecondTimers = <Timer>[];
      await runZoned(
        cubit.start,
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, delay, callback) {
            final timer = parent.createTimer(zone, delay, callback);
            if (delay == const Duration(seconds: 1)) oneSecondTimers.add(timer);
            return timer;
          },
        ),
      );
      await connected;
      relay.addIncoming('["AUTH","challenge"]');
      await Future<void>.delayed(Duration.zero);
      expect(cubit.state.connectedRelays, 1);
      expect(cubit.state.rejectedRelays, 0);
      expect(relay.sent, isEmpty);

      final rejected = cubit.stream.firstWhere(
        (state) => state.rejectedRelays == 1,
      );
      relay.addIncoming(_relayOk(false, '$reason: fixture'));
      final state = await rejected;
      await Future<void>.delayed(Duration.zero);
      expect(state.connectedRelays, 0);
      expect(state.error, contains('rejected anonymous publishing'));
      expect(relay.closed, isTrue);
      expect(oneSecondTimers.where((timer) => timer.isActive), isEmpty);
      await cubit.stop();
      expect(relayConnections, 1);
    });
  }

  test('bounds and sanitizes untrusted relay rejection text', () async {
    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.start();
    final controls = String.fromCharCodes([
      for (var i = 0; i <= 0x1f; i++) i,
      for (var i = 0x7f; i <= 0x9f; i++) i,
      for (var i = 0x202a; i <= 0x202e; i++) i,
      for (var i = 0x2066; i <= 0x2069; i++) i,
      0x200e,
      0x200f,
      0x61c,
    ]);
    final cleanReason = 'invalid: ${'🚲' * 111}';
    final error = cubit.stream.firstWhere((state) => state.error != null);
    relay.addIncoming(
      jsonEncode([
        'OK',
        'unused-event-id',
        false,
        '$controls${cleanReason}tail',
      ]),
    );

    expect((await error).error, 'Relay rejected an update: $cleanReason');
  });

  test('WebSocket connect times out and closes a stalled upgrade', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final accepted = server.first;
    final connecting = expectLater(
      HttpOverrides.runWithHttpOverrides(
        () => WebSocketLiveShareRelay.connect(
          'ws://${server.address.address}:${server.port}',
          connectTimeout: const Duration(milliseconds: 250),
        ),
        _RealHttpOverrides(),
      ),
      throwsA(isA<TimeoutException>()),
    );
    final socket = await accepted.timeout(const Duration(seconds: 2));
    addTearDown(socket.destroy);
    final disconnected = socket.drain<void>().timeout(
      const Duration(seconds: 2),
    );

    await connecting;
    await disconnected;
  });

  test('relay transport ignores binary frames before parsing', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final upgraded = server.first.then(WebSocketTransformer.upgrade);
    final relay = await HttpOverrides.runWithHttpOverrides(
      () => WebSocketLiveShareRelay.connect(
        'ws://${server.address.address}:${server.port}',
      ),
      _RealHttpOverrides(),
    );
    addTearDown(relay.close);
    final peer = await upgraded;
    addTearDown(peer.close);
    final received = relay.messages.take(2).toList();
    const first = '["NOTICE","first"]';
    const last = '["NOTICE","last"]';
    peer
      ..add(first)
      ..add(utf8.encode('["NOTICE","binary"]'))
      ..add(last);
    expect(await received.timeout(const Duration(seconds: 2)), [first, last]);
  });

  test('one failed relay does not block healthy relay delivery', () async {
    await startRecording();
    final failed = _FakeRelay(throwOnSend: true);
    final healthy = _FakeRelay();
    final cubit = LiveShareCubit(
      recording: recording,
      relayConnector: (url) async => url.contains('failed') ? failed : healthy,
      clock: clock,
      random: Random(7),
      viewerBase: 'http://localhost:8080',
      relayUrls: const ['wss://failed.example', 'wss://healthy.example'],
    );
    addTearDown(cubit.close);

    await cubit.start();
    unawaited(
      recording.score(fixAt(startedAt.add(const Duration(seconds: 1)))),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(failed.closed, isTrue);
    expect(healthy.sent, isNotEmpty);
    expect(healthy.sent.map(Event.deserialize).first.kind, shareLiveKind);
  });

  test('stopping the recording also stops the share', () async {
    final sent = Completer<void>();
    relay = _FakeRelay(
      autoAck: false,
      onSend: (_) {
        if (relay.sent.length == 2) sent.complete();
      },
    );
    await startRecording();
    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.start();
    await recording.score(fixAt(startedAt.add(const Duration(seconds: 1))));
    await sent.future.timeout(const Duration(seconds: 1));

    await recording.stop().timeout(const Duration(seconds: 1));
    expect(recording.state.activity, isNull);
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.isActive, isTrue);
    expect(relay.closed, isFalse);
    expect(relay.sent, hasLength(4));
    final stopped = cubit.stop();
    relay.ack(relay.sent[2]);
    relay.ack(relay.sent[3]);
    await stopped.timeout(const Duration(seconds: 1));
    expect(cubit.state.isActive, isFalse);
    expect(relay.closed, isTrue);
  });
}

// This test connects only to its own loopback server, not Flutter's mock HTTP
// client (which fails HTTP upgrades without ever opening a socket).
class _RealHttpOverrides extends HttpOverrides {}

class _ManualRecording implements RecordingSession {
  final _changes = StreamController<RecordingState>.broadcast();

  @override
  RecordingState state = const RecordingState();

  void show(RecordingState value) {
    state = value;
    _changes.add(value);
  }

  @override
  Stream<RecordingState> watch() => _changes.stream;

  @override
  Future<void> close() => _changes.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRelay implements LiveShareRelay {
  _FakeRelay({
    this.autoAck = true,
    this.throwOnSend = false,
    this.onClose,
    this.onSend,
    Future<void> Function()? onCancel,
  }) : _incoming = onCancel == null
           ? StreamController<String>.broadcast()
           : StreamController<String>(onCancel: onCancel);

  final StreamController<String> _incoming;
  final List<String> sent = [];
  final bool throwOnSend;
  final bool autoAck;
  final Future<void> Function()? onClose;
  final void Function(String)? onSend;
  int closeCalls = 0;
  bool closed = false;

  void addIncoming(String message) => _incoming.add(message);

  void ack(String frame, {bool accepted = true, String reason = ''}) =>
      addIncoming(_relayOk(accepted, reason, id: Event.deserialize(frame).id));

  @override
  Stream<String> get messages => _incoming.stream;

  @override
  void send(String message) {
    if (closed) throw StateError('relay already closed');
    if (throwOnSend) throw StateError('relay send failed');
    sent.add(message);
    if (autoAck) ack(message);
    onSend?.call(message);
  }

  @override
  Future<void> close() async {
    closeCalls++;
    if (closed) return;
    closed = true;
    // A single-subscription fake can be waiting on a separately gated cancel.
    final streamClosed = _incoming.close();
    if (_incoming.stream.isBroadcast) await streamClosed;
    await onClose?.call();
  }
}
