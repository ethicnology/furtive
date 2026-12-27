import 'dart:io';

import 'package:activities/activities.dart';
import 'package:activities/testing.dart';
import 'package:diagnostics/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:furtive/app/lock_screen_controller.dart';
import 'package:location/location.dart';
import 'package:location/testing.dart';
import 'package:preferences/preferences.dart';
import 'package:recording_session/recording_session.dart';
import 'package:wall_clock/wall_clock.dart';

import 'support/fakes.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('app.furtive/lock_screen');
  final startedAt = DateTime.utc(2026, 7, 31, 10);
  late LocalDatabase db;
  late FixedClock clock;
  late FakeLocationRepository location;
  late PreferencesRepository preferences;
  late RecordingSession recording;
  late List<bool> calls;
  late Directory logDirectory;

  RecordingSession newSession() {
    final activities = ActivityRepository(
      local: ActivityLocalDataSource(db: db, clock: clock),
      clock: clock,
    );
    return RecordingSession(
      activities: activities,
      score: ScoreActivityUseCase(activities: activities, clock: clock),
      ensureBackgroundTracking: EnsureBackgroundTrackingUseCase(
        location: location,
      ),
      clock: clock,
    );
  }

  setUpAll(() {
    logDirectory = Directory.systemTemp.createTempSync(
      'furtive_lock_screen_test',
    );
    logs = MyLogs.init(directory: logDirectory);
  });

  tearDownAll(() async {
    await logs.flush();
    await logDirectory.delete(recursive: true);
  });

  setUp(() {
    db = inMemoryDatabase();
    clock = FixedClock(startedAt);
    location = FakeLocationRepository(currentLocation: fixAt(startedAt));
    preferences = PreferencesRepository.inMemory();
    recording = newSession();
    calls = [];
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'setShowWhenLocked');
      calls.add(call.arguments as bool);
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
    await recording.close();
    await preferences.close();
    await location.dispose();
    await db.close();
  });

  LockScreenController startController() {
    final controller = LockScreenController(
      recording: recording,
      preferences: preferences,
    );
    addTearDown(controller.dispose);
    return controller;
  }

  Future<void> drainUpdates() => Future<void>.delayed(Duration.zero);

  Future<void> setPreference(bool enabled) async {
    final current = await preferences.fetch();
    await preferences.store(current.copyWith(showOnLockScreen: enabled));
    await drainUpdates();
  }

  test('cold start idle stays hidden when enabling the preference', () async {
    await setPreference(false);
    startController();
    await drainUpdates();
    expect(calls, [false]);

    await setPreference(true);
    expect(calls, [false]);
  });

  test('start and stop toggle visibility; fixes and pauses do not', () async {
    await setPreference(true);
    startController();
    await drainUpdates();
    expect(calls, [false]);

    await recording.start();
    await drainUpdates();
    expect(calls, [false, true]);

    for (var i = 1; i <= 3; i++) {
      await recording.score(fixAt(startedAt.add(Duration(seconds: i))));
    }
    expect(recording.state.activity!.points, hasLength(3));
    await drainUpdates();
    expect(calls, [false, true]);

    await recording.pause();
    await drainUpdates();
    expect(recording.state.isPaused, isTrue);
    expect(calls, [false, true]);

    await recording.pause();
    await drainUpdates();
    expect(recording.state.isPaused, isFalse);
    expect(calls, [false, true]);

    await recording.stop();
    await drainUpdates();
    expect(calls, [false, true, false]);
  });

  test('a persisted preference change takes effect mid-recording', () async {
    await setPreference(true);
    startController();
    await recording.start();
    await drainUpdates();
    expect(calls, [false, true]);

    await setPreference(false);
    expect(calls, [false, true, false]);

    await setPreference(true);
    expect(calls, [false, true, false, true]);
  });

  test('cold start restores visibility for an ongoing recording', () async {
    await setPreference(true);
    await recording.start();
    await recording.score(fixAt(startedAt));
    await recording.close();
    recording = newSession();
    startController();

    await recording.resumeOngoing();
    await drainUpdates();

    expect(recording.state.activity, isNotNull);
    expect(calls, [false, true]);
  });

  test('disposing cancels both subscriptions', () async {
    await setPreference(true);
    final controller = LockScreenController(
      recording: recording,
      preferences: preferences,
    );
    await recording.start();
    await drainUpdates();
    expect(calls, [false, true]);

    await controller.dispose();
    await setPreference(false);
    await recording.stop();
    await drainUpdates();
    expect(calls, [false, true]);
  });
}
