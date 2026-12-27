import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Toggles whether MainActivity may be shown on top of the Android lock
/// screen (native side in MainActivity.kt).
///
/// The manifest keeps it hidden on cold start until the app permits visibility
/// for an ongoing recording. Android API 27+ uses `Activity.setShowWhenLocked`;
/// API 24–26 uses `FLAG_SHOW_WHEN_LOCKED`.
///
/// No-op on every non-Android platform. Never throws.
class LockScreenFacade {
  static const _channel = MethodChannel('app.furtive/lock_screen');

  Future<void> setShowWhenLocked(bool enabled) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('setShowWhenLocked', enabled);
    } catch (_) {
      // Best-effort — a failed toggle must not block startup or recording.
    }
  }
}
