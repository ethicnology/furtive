import 'dart:async';

import 'package:platform_services/platform_services.dart';
import 'package:preferences/preferences.dart';
import 'package:recording_session/recording_session.dart';

/// Keeps the Android activity off the lock screen unless the user opted in
/// and a recording is in progress, including while it is paused.
class LockScreenController {
  LockScreenController({
    required RecordingSession recording,
    required PreferencesRepository preferences,
  }) : _isRecording = recording.state.activity != null {
    _recordingSubscription = recording
        .watch()
        .map((state) => state.activity != null)
        .distinct()
        .listen((isRecording) {
          _isRecording = isRecording;
          _apply();
        });
    // The first emission contains the stored preference (or its default).
    _preferencesSubscription = preferences
        .watch()
        .map((prefs) => prefs.showOnLockScreen)
        .distinct()
        .listen((showOnLockScreen) {
          _showOnLockScreen = showOnLockScreen;
          _apply();
        });
    _apply();
  }

  final _lockScreen = LockScreenFacade();
  late final StreamSubscription<bool> _recordingSubscription;
  late final StreamSubscription<bool> _preferencesSubscription;
  bool _isRecording;
  bool _showOnLockScreen = false;
  bool? _lastApplied;

  void _apply() {
    final enabled = _showOnLockScreen && _isRecording;
    if (_lastApplied == enabled) return;
    _lastApplied = enabled;
    unawaited(_lockScreen.setShowWhenLocked(enabled));
  }

  Future<void> dispose() => Future.wait<void>([
    _recordingSubscription.cancel(),
    _preferencesSubscription.cancel(),
  ]);
}
