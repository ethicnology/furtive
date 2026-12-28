import 'dart:async';

import 'package:diagnostics/diagnostics.dart';
import 'package:platform_services/platform_services.dart';
import 'package:preferences/preferences.dart';
import 'package:recording_session/recording_session.dart';

/// Keeps the Android activity off the lock screen unless the user opted in
/// and only the live map is visible during a recording, paused or not.
class LockScreenController {
  LockScreenController({
    required RecordingSession recording,
    required PreferencesRepository preferences,
  }) : _isRecording = recording.state.activity != null {
    _recordingSubscription = recording.watch().listen(
      (state) {
        _isRecording = state.activity != null;
        _apply();
      },
      onError: (Object error, StackTrace stack) {
        _isRecording = false;
        logs.severe('Lock screen recording watch', error: error, trace: stack);
        _apply();
      },
    );
    // The first emission contains the stored preference (or its default).
    _preferencesSubscription = preferences.watch().listen(
      (prefs) {
        _showOnLockScreen = prefs.showOnLockScreen;
        _apply();
      },
      onError: (Object error, StackTrace stack) {
        _showOnLockScreen = false;
        logs.severe(
          'Lock screen preferences watch',
          error: error,
          trace: stack,
        );
        _apply();
      },
    );
    _apply();
  }

  final _lockScreen = LockScreenFacade();
  late final StreamSubscription<RecordingState> _recordingSubscription;
  late final StreamSubscription<PreferencesEntity> _preferencesSubscription;
  bool _isRecording;
  bool _showOnLockScreen = false;
  bool _mapVisible = false;
  bool? _lastRequested;
  int _requestRevision = 0;

  void setMapVisible(bool visible) {
    _mapVisible = visible;
    _apply();
  }

  void _apply() {
    final enabled = _showOnLockScreen && _isRecording && _mapVisible;
    if (_lastRequested == enabled) return;
    _lastRequested = enabled;
    unawaited(_setVisibility(enabled, ++_requestRevision));
  }

  Future<void> _setVisibility(bool enabled, int revision) async {
    final applied = await _lockScreen.setShowWhenLocked(enabled);
    // A failed request can be retried on the next stream event, but an older
    // reply must not invalidate a newer request.
    if (!applied && revision == _requestRevision) _lastRequested = null;
  }

  Future<void> dispose() => Future.wait<void>([
    _recordingSubscription.cancel(),
    _preferencesSubscription.cancel(),
  ]);
}
