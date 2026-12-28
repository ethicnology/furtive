import 'dart:async';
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

  LockScreenController startController({
    PreferencesRepository? preferencesOverride,
    RecordingSession? recordingOverride,
    bool mapVisible = true,
  }) {
    final controller = LockScreenController(
      recording: recordingOverride ?? recording,
      preferences: preferencesOverride ?? preferences,
    );
    if (mapVisible) controller.setMapVisible(true);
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

  test('a recovered recording stays hidden without a map report', () async {
    await setPreference(true);
    await recording.start();
    final controller = startController(mapVisible: false);
    await drainUpdates();
    expect(calls, [false]);
    controller.setMapVisible(true);
    await drainUpdates();
    expect(calls, [false, true]);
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

  test('a preferences watch error hides the app until a valid value', () async {
    final watched = _WatchedPreferences();
    addTearDown(watched.close);
    final enabled = (await preferences.fetch()).copyWith(
      showOnLockScreen: true,
    );
    startController(preferencesOverride: watched);
    await recording.start();
    watched.updates.add(enabled);
    await drainUpdates();
    expect(calls, [false, true]);

    watched.updates.addError(StateError('preferences unavailable'));
    await drainUpdates();
    expect(calls, [false, true, false]);

    watched.updates.add(enabled);
    await drainUpdates();
    expect(calls, [false, true, false, true]);
  });

  test('a recording watch error hides the app until a valid value', () async {
    await setPreference(true);
    await recording.start();
    final watched = _WatchedRecording(recording.state);
    addTearDown(watched.closeUpdates);
    startController(recordingOverride: watched);
    watched.updates.add(watched.state);
    await drainUpdates();
    expect(calls, [false, true]);

    watched.updates.addError(StateError('recording unavailable'));
    await drainUpdates();
    expect(calls, [false, true, false]);

    watched.updates.add(watched.state);
    await drainUpdates();
    expect(calls, [false, true, false, true]);
  });

  test('a failed native disable is retried on a later update', () async {
    await setPreference(true);
    startController();
    await recording.start();
    await drainUpdates();
    expect(calls, [false, true]);

    var nativeEnabled = true;
    var failOnce = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final enabled = call.arguments as bool;
      calls.add(enabled);
      if (!enabled && failOnce) {
        failOnce = false;
        throw PlatformException(code: 'disable failed');
      }
      nativeEnabled = enabled;
      return null;
    });
    await setPreference(false);
    expect(calls, [false, true, false], reason: 'no automatic retry loop');
    expect(nativeEnabled, isTrue);

    await recording.stop();
    await drainUpdates();
    expect(calls, [false, true, false, false]);
    expect(nativeEnabled, isFalse);
  });

  test('cold start restores visibility for an ongoing recording', () async {
    await setPreference(true);
    await recording.start();
    await recording.score(fixAt(startedAt));
    await recording.close();
    recording = newSession();
    final controller = startController(mapVisible: false);

    await recording.resumeOngoing();
    await drainUpdates();

    expect(recording.state.activity, isNotNull);
    expect(calls, [false]);
    controller.setMapVisible(true);
    await drainUpdates();
    expect(calls, [false, true]);
  });

  test('disposing cancels both subscriptions', () async {
    await setPreference(true);
    final controller = LockScreenController(
      recording: recording,
      preferences: preferences,
    );
    controller.setMapVisible(true);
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

class _WatchedPreferences extends PreferencesRepository {
  _WatchedPreferences() : super.inMemory();

  final updates = StreamController<PreferencesEntity>();

  @override
  Stream<PreferencesEntity> watch() => updates.stream;

  @override
  Future<void> close() async {
    await updates.close();
    await super.close();
  }
}

class _WatchedRecording implements RecordingSession {
  _WatchedRecording(this.state);

  @override
  final RecordingState state;
  final updates = StreamController<RecordingState>();

  @override
  Stream<RecordingState> watch() => updates.stream;

  Future<void> closeUpdates() => updates.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
