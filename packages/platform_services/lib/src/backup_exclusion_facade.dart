import 'package:diagnostics/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Excludes on-device files and directories from the iOS iCloud/iTunes backup via
/// `NSURLIsExcludedFromBackupKey` (set natively in AppDelegate.swift).
///
/// Android already opts the whole app out of backups (`allowBackup="false"`
/// + `backup_rules.xml` / `data_extraction_rules.xml`); iOS has no manifest-
/// level equivalent. Excluding a directory also excludes its current and
/// future contents, including SQLite journals and sidecars.
///
/// A no-op (does nothing, never throws) on every non-iOS platform: Android
/// doesn't need it (manifest-level opt-out), and the desktop/web targets
/// don't have an OS-level backup story this matters for.
class BackupExclusionFacade {
  static const _channel = MethodChannel('app.furtive/backup_exclusion');

  /// Flags existing [paths] as excluded from backup. Failures are logged
  /// without throwing, so an exclusion failure cannot block startup.
  Future<void> excludeFromBackup(List<String> paths) async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      final flagged = await _channel.invokeMethod<List<Object?>>(
        'excludeFromBackup',
        paths,
      );
      final excluded = flagged?.toSet() ?? const <Object?>{};
      final missing = paths.where((path) => !excluded.contains(path)).toList();
      if (missing.isNotEmpty) {
        logs.warning('iOS backup exclusion missed: ${missing.join(', ')}');
      }
    } catch (error, trace) {
      logs.warning('iOS backup exclusion failed', error: error, trace: trace);
    }
  }
}
