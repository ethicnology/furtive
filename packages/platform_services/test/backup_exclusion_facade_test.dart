import 'package:diagnostics/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_services/platform_services.dart';

class _WarningLog implements MyLogs {
  final warnings = <({Object? message, Object? error})>[];

  @override
  void warning(Object? message, {Object? error, StackTrace? trace}) {
    warnings.add((message: message, error: error));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('app.furtive/backup_exclusion');
  const documents = '/sandbox/Documents';
  const support = '/sandbox/Library/Application Support';
  const paths = [documents, support];
  final facade = BackupExclusionFacade();
  late MyLogs originalLogs;
  late _WarningLog log;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    originalLogs = logs;
    logs = log = _WarningLog();
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
    logs = originalLogs;
  });

  test('iOS sends both directories and accepts a full exclusion', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return [support, documents];
    });

    await facade.excludeFromBackup(paths);

    final call = calls.single;
    expect(call.method, 'excludeFromBackup');
    expect(call.arguments, paths);
    expect(log.warnings, isEmpty);
  });

  test('iOS warns about the directory not returned as excluded', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => [documents]);

    await facade.excludeFromBackup(paths);

    final warning = log.warnings.single;
    expect(warning.message, contains(support));
    expect(warning.message, isNot(contains(documents)));
  });

  test('iOS logs a platform exception without throwing', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'failed', message: 'Cannot write flag');
    });

    await expectLater(facade.excludeFromBackup(paths), completes);

    expect(
      log.warnings.single.error,
      isA<PlatformException>().having((e) => e.code, 'code', 'failed'),
    );
  });

  test('other platforms do not call the channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    var called = false;
    messenger.setMockMethodCallHandler(channel, (_) async {
      called = true;
      return paths;
    });

    await facade.excludeFromBackup(paths);

    expect(called, isFalse);
    expect(log.warnings, isEmpty);
  });
}
