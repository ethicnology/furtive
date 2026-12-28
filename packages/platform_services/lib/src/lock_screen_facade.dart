import 'package:diagnostics/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Toggles whether MainActivity may be shown on top of the Android lock
/// screen (native side in MainActivity.kt).
///
/// The manifest keeps it hidden on cold start until the app permits visibility
/// for an ongoing recording. Android API 27+ uses `Activity.setShowWhenLocked`;
/// API 24–26 uses `FLAG_SHOW_WHEN_LOCKED`.
///
/// No-op on every non-Android platform. Never throws; reports failure instead.
class LockScreenFacade {
  static const _channel = MethodChannel('app.furtive/lock_screen');

  /// A denied, cancelled or missing native reply never authorizes navigation.
  /// With [prompt] off, leave the current screen alone if the device is locked.
  Future<bool> unlockForNavigation({bool prompt = true}) async {
    if (defaultTargetPlatform != TargetPlatform.android) return true;
    try {
      return await _channel.invokeMethod<bool>('unlockForNavigation', prompt) ??
          false;
    } catch (error, stack) {
      logs.warning(
        'Lock screen unlockForNavigation',
        error: error,
        trace: stack,
      );
      return false;
    }
  }

  Future<bool> setShowWhenLocked(bool enabled) async {
    if (defaultTargetPlatform != TargetPlatform.android) return true;
    try {
      await _channel.invokeMethod<void>('setShowWhenLocked', enabled);
      return true;
    } catch (error, stack) {
      logs.severe('Lock screen setShowWhenLocked', error: error, trace: stack);
      return false;
    }
  }
}
