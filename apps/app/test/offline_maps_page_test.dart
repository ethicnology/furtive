import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:furtive/features/offline_maps/offline_ledger.dart';
import 'package:furtive/features/offline_maps/offline_maps_cubit.dart';
import 'package:furtive/features/offline_maps/offline_maps_page.dart';
import 'package:furtive/l10n/app_localizations.dart';
import 'package:geo/geo.dart';
import 'package:map_view/map_view.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ui_kit/ui_kit.dart';

/// The screen owns none of the work, so the cubit is the whole seam: every
/// test here drives the page by the state it is handed and reads back what
/// it asked the cubit to do.
class _FakeCubit extends OfflineMapsCubit {
  final calls = <String>[];
  final downloads = <Map<String, Object?>>[];
  Set<int> busyRegions = const {};

  void show(OfflineMapsState value) => emit(value);

  @override
  Future<void> open() async => calls.add('open');

  @override
  Future<void> refresh() async => calls.add('refresh');

  @override
  Future<void> download({
    required String styleUrl,
    required GeoBounds bounds,
    required double minZoom,
    required double maxZoom,
    required String name,
    required String key,
  }) async {
    downloads.add({
      'styleUrl': styleUrl,
      'bounds': bounds,
      'minZoom': minZoom,
      'maxZoom': maxZoom,
      'name': name,
      'key': key,
    });
  }

  @override
  Future<void> clearCache() async => calls.add('clearCache');

  @override
  Future<void> deleteArea(List<int> regionIds) async =>
      calls.add('delete:${regionIds.join(",")}');

  @override
  bool isDownloadingInto(int id) => busyRegions.contains(id);

  @override
  void failureReported() {
    calls.add('failureReported');
    super.failureReported();
  }
}

class _RegionStore extends Fake implements OfflineTiles {
  final regions = <int, OfflineArea>{
    1: const OfflineArea(id: 1, name: 'Saved area', key: 'same'),
    2: const OfflineArea(id: 2, name: 'Saved area', key: 'same'),
  };
  final deletes = <int>[];
  bool refuse = false;

  final attempts = <StreamController<OfflineProgress>>[];
  Future<void> Function()? cancelDownload;

  @override
  Stream<OfflineProgress> download({
    required String styleUrl,
    required GeoBounds bounds,
    required double minZoom,
    required double maxZoom,
    required String name,
    String key = '',
  }) {
    final controller = StreamController<OfflineProgress>(
      onCancel: () async => cancelDownload?.call(),
    );
    attempts.add(controller);
    regions[attempts.length + 2] = OfflineArea(
      id: attempts.length + 2,
      name: name,
      key: key,
    );
    return controller.stream;
  }

  @override
  Future<List<OfflineArea>> list() async => regions.values.toList();

  @override
  Future<void> delete(int id) async {
    deletes.add(id);
    if (refuse) throw Exception('Database I/O error');
    if (regions.remove(id) == null) throw Exception('Region not found');
  }

  @override
  void dispose() {}
}

OfflineProgress _progress({
  int done = 10,
  int total = 100,
  int bytes = 2 * 1024 * 1024,
  bool estimate = false,
  bool complete = false,
  int? regionId,
}) => OfflineProgress(
  tilesDone: done,
  tilesTotal: total,
  bytes: bytes,
  isEstimate: estimate,
  isComplete: complete,
  regionId: regionId,
);

void main() {
  late _FakeCubit cubit;

  setUp(() => cubit = _FakeCubit());
  tearDown(() => cubit.close());

  Future<void> pump(
    WidgetTester tester, {
    Future<String?> Function()? style,
    PositionEntity? Function()? position,
    OfflineMapsCubit? using,
  }) async {
    // Tall enough for the whole screen to lay out: it is a list of five
    // sections, and the last of them is the one that says what is kept.
    tester.view.physicalSize = const Size(1000, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      BlocProvider<OfflineMapsCubit>.value(
        value: using ?? cubit,
        child: MaterialApp(
          theme: appTheme,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: OfflineMapsPage(
            styleUrl: style ?? () async => 'https://tiles.example/style.json',
            currentPosition: position ?? () => null,
          ),
        ),
      ),
    );
    // Not pumpAndSettle: the page opens on its loading state, whose spinner
    // never settles. Each test settles once it has handed over a state.
    await tester.pump();
  }

  const idle = OfflineMapsState(loading: false, storageBytes: 1048576);

  group('download watchdog', () {
    late _RegionStore store;
    late OfflineMapsCubit running;

    void watchdogTest(
      String description,
      Future<void> Function(WidgetTester) body,
    ) {
      testWidgets(description, (tester) async {
        const paths = MethodChannel('plugins.flutter.io/path_provider');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(paths, (_) async => null);
        addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
        store = _RegionStore();
        running = OfflineMapsCubit(tiles: store);
        try {
          await body(tester);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          if (!running.isClosed) await running.close();
          for (final attempt in store.attempts) {
            if (!attempt.isClosed) unawaited(attempt.close());
          }
        }
      });
    }

    Future<void> start() => running.download(
      styleUrl: 'https://tiles.example/style.json',
      bounds: const GeoBounds(west: 0, south: 0, east: 1, north: 1),
      minZoom: 10,
      maxZoom: 15,
      name: '10 km',
      key: 'watchdog',
    );

    const limit = Duration(seconds: 60);

    watchdogTest('silent stall shows the error and enables Download', (
      tester,
    ) async {
      await pump(tester, using: running);
      await start();
      store.attempts.single.add(_progress(regionId: 3));
      await tester.pump();
      final button = find.widgetWithText(ElevatedButton, 'Download').first;
      expect(tester.widget<ElevatedButton>(button).onPressed, isNull);
      await tester.pump(const Duration(seconds: 59));
      expect(running.isDownloading, isTrue);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('Download failed'), findsOneWidget);
      expect(tester.widget<ElevatedButton>(button).onPressed, isNotNull);
      expect(running.isDownloading, isFalse);
      expect(running.state.areas.map((area) => area.id), contains(3));
      expect(store.deletes, isEmpty);
      expect(store.attempts, hasLength(1));
    });

    watchdogTest('slow tile or byte gains reset the watchdog', (tester) async {
      await start();
      for (final update in [
        _progress(done: 0, bytes: 1),
        _progress(done: 1, bytes: 1),
        _progress(done: 1, bytes: 2),
      ]) {
        await tester.pump(const Duration(seconds: 59));
        store.attempts.single.add(update);
        await tester.pump();
        expect(running.isDownloading, isTrue);
        expect(running.state.failed, isFalse);
      }
      await tester.pump(const Duration(seconds: 59));
      store.attempts.single.add(_progress(done: 1, bytes: 2));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(running.state.failed, isTrue);
    });

    watchdogTest('stream done without completion reports failure', (
      tester,
    ) async {
      await start();
      unawaited(store.attempts.single.close());
      await tester.pump();
      expect(running.state.failed, isTrue);
      expect(running.isDownloading, isFalse);
    });

    watchdogTest('manual restart waits for cancel, then sweeps on success', (
      tester,
    ) async {
      final cancelled = Completer<void>();
      store.cancelDownload = () => cancelled.future;
      await start();
      store.attempts.single.add(_progress(regionId: 3));
      await tester.pump();
      try {
        await tester.pump(limit);
        await start();
        expect(store.attempts, hasLength(1));
      } finally {
        cancelled.complete();
      }
      await tester.pump();
      expect(running.state.failed, isTrue);
      expect(store.deletes, isEmpty);
      await start();
      expect(store.attempts, hasLength(2));
      store.attempts.last.add(_progress(complete: true, regionId: 4));
      await tester.pump();
      expect(running.state.failed, isFalse);
      expect(store.deletes, [3]);
      expect(running.state.areas.map((area) => area.id), contains(4));
      await tester.pump(limit);
      expect(running.state.failed, isFalse);
    });

    watchdogTest('closing leaves no watchdog timer', (tester) async {
      await start();
      await running.close();
      // The widget binding fails this test if a timer is still pending.
      expect(running.isClosed, isTrue);
      expect(running.state.failed, isFalse);
    });
  });

  testWidgets('the store is opened once, and a spinner stands in until it is', (
    tester,
  ) async {
    await pump(tester);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(cubit.calls, ['open']);
  });

  testWidgets('a device without offline support says so instead of offering', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(const OfflineMapsState(loading: false, supported: false));
    await tester.pumpAndSettle();
    expect(
      find.text('Offline areas are not available on this device'),
      findsOneWidget,
    );
    // None of the controls exist to be pressed.
    expect(find.widgetWithText(ElevatedButton, 'Download'), findsNothing);
  });

  testWidgets('an empty store offers a radius and keeps nothing', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(idle);
    await tester.pumpAndSettle();
    expect(find.text('Keep the area around me'), findsOneWidget);
    expect(find.text('Radius: 10 km'), findsOneWidget);
    expect(find.text('No areas kept yet'), findsOneWidget);
    expect(find.text('Map storage'), findsOneWidget);
    expect(find.text('1.0 MB on this device'), findsOneWidget);
  });

  testWidgets('the radius states its cost, and only once there is a fix', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(idle);
    await tester.pumpAndSettle();
    // No position: nothing to count, because the rectangle is centred on the
    // user. Saying 0 would be a measurement. Scoped to the card, because the
    // storage card below counts tiles for a different reason.
    final card = find.ancestor(
      of: find.text('Keep the area around me'),
      matching: find.byType(Card),
    );
    expect(
      find.descendant(of: card, matching: find.textContaining('tiles')),
      findsNothing,
    );
  });

  testWidgets('the cost is exact and grows with the square of the radius', (
    tester,
  ) async {
    await pump(
      tester,
      position: () =>
          PositionEntity(latitude: 45.5, longitude: -73.6, elevation: 20),
    );
    cubit.show(idle);
    await tester.pumpAndSettle();
    // Geometry, not an estimate: 823 tiles in the pyramid plus the 395 fixed
    // resources every download carries.
    expect(find.text('1218 tiles'), findsOneWidget);
    final slider = tester.getRect(find.byType(Slider));
    await tester.tapAt(Offset(slider.right - 1, slider.center.dy));
    await tester.pumpAndSettle();
    // Ten times the radius is a hundred times the area, and the figure has
    // to say so before anyone commits to it.
    expect(find.text('Radius: 100 km'), findsOneWidget);
    expect(find.text('73627 tiles'), findsOneWidget);
  });

  testWidgets('asking without a fix reports it rather than downloading', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(idle);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Download').first);
    await tester.pumpAndSettle();
    expect(find.text('No position yet — wait for GPS'), findsOneWidget);
    expect(cubit.downloads, isEmpty);
  });

  testWidgets('a radius download carries the rectangle, name and identity', (
    tester,
  ) async {
    await pump(
      tester,
      position: () =>
          PositionEntity(latitude: 45.5, longitude: -73.6, elevation: 20),
    );
    cubit.show(idle);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Download').first);
    await tester.pumpAndSettle();
    final sent = cubit.downloads.single;
    expect(sent['name'], '10 km');
    expect(sent['minZoom'], 10.0);
    expect(sent['maxZoom'], 15.0);
    final bounds = sent['bounds']! as GeoBounds;
    expect(bounds.north, greaterThan(bounds.south));
    expect(bounds.east, greaterThan(bounds.west));
    // Rounded so that asking again produces the same string: that is what
    // lets a second attempt be recognised as the same area.
    expect(sent['key'], startsWith('45.500,-73.600@10/10.0-15.0@'));
    // The style is part of the identity but never written down in full —
    // the URL carries the API key.
    expect(sent['key'], isNot(contains('tiles.example')));
  });

  testWidgets('a build with tiles off has nothing to keep', (tester) async {
    await pump(
      tester,
      style: () async => null,
      position: () =>
          PositionEntity(latitude: 45.5, longitude: -73.6, elevation: 20),
    );
    cubit.show(idle);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Download').first);
    await tester.pumpAndSettle();
    expect(
      find.text('Tiles are off, so there is nothing to keep'),
      findsOneWidget,
    );
    expect(cubit.downloads, isEmpty);
  });

  testWidgets('a style that cannot be resolved is a failed download', (
    tester,
  ) async {
    await pump(
      tester,
      style: () async => throw StateError('offline'),
      position: () =>
          PositionEntity(latitude: 45.5, longitude: -73.6, elevation: 20),
    );
    cubit.show(idle);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Download').first);
    await tester.pumpAndSettle();
    expect(find.text('Download failed'), findsOneWidget);
    expect(cubit.downloads, isEmpty);
  });

  testWidgets('a running download is named once, above both cards', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(
      idle.copyWith(
        download: OfflineDownload(name: 'France', progress: _progress()),
      ),
    );
    await tester.pumpAndSettle();
    // Its own card, not inside the radius card — which would have labelled a
    // country download "keep the area around me".
    expect(find.text('France'), findsOneWidget);
    expect(find.text('10 of 100 tiles · 2.0 MB'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      closeTo(0.1, 1e-9),
    );
  });

  testWidgets('nothing else can be asked for while one download runs', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(
      idle.copyWith(
        download: OfflineDownload(name: '10 km', progress: _progress()),
      ),
    );
    await tester.pumpAndSettle();
    for (final button in tester.widgetList<ElevatedButton>(
      find.widgetWithText(ElevatedButton, 'Download'),
    )) {
      expect(button.onPressed, isNull);
    }
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Clear cache'))
          .onPressed,
      isNull,
    );
  });

  testWidgets('clearing the cache leaves the kept areas alone', (tester) async {
    await pump(tester);
    cubit.show(idle);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Clear cache'));
    await tester.pumpAndSettle();
    expect(cubit.calls, contains('clearCache'));
  });

  testWidgets('a kept area reports what it cost and can be deleted', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(
      idle.copyWith(
        areas: const [OfflineArea(id: 7, name: '10 km', key: 'a')],
        costs: const {
          'a': OfflineAreaCost(tiles: 1213, bytes: 8 * 1024 * 1024),
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('10 km'), findsOneWidget);
    expect(find.text('8.0 MB · 1213 tiles'), findsOneWidget);
    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(cubit.calls, contains('delete:7'));
  });

  for (final refuse in [false, true]) {
    testWidgets(
      refuse
          ? 'a confirmed delete still reports a storage error'
          : 'one confirmation removes the whole area even if an ID is gone',
      (tester) async {
        const paths = MethodChannel('plugins.flutter.io/path_provider');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(paths, (_) async => null);
        addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
        final store = _RegionStore()..refuse = refuse;
        final actual = OfflineMapsCubit(tiles: store);
        addTearDown(actual.close);
        await pump(tester, using: actual);
        await tester.pumpAndSettle();
        expect(find.text('Saved area'), findsOneWidget);
        await tester.tap(find.byTooltip('Delete'));
        await tester.pumpAndSettle();
        if (!refuse) store.regions.remove(1);
        await tester.tap(find.widgetWithText(TextButton, 'Delete'));
        await tester.pumpAndSettle();
        if (refuse) {
          expect(store.deletes, [1]);
          expect(find.text('Saved area'), findsOneWidget);
          expect(find.text('Could not update offline maps.'), findsOneWidget);
        } else {
          expect(find.text('Saved area'), findsNothing);
          expect(store.deletes, [1, 2]);
          expect(find.byType(SnackBar), findsNothing);
        }
      },
    );
  }

  testWidgets('an unfinished area says how far it got', (tester) async {
    await pump(tester);
    cubit.show(
      idle.copyWith(
        areas: const [OfflineArea(id: 1, name: '50 km', key: 'b')],
        costs: const {
          'b': OfflineAreaCost(
            tiles: 1940,
            bytes: 17 * 1024 * 1024,
            expected: 18935,
            complete: false,
          ),
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('10% · 17.0 MB · 1940 tiles'), findsOneWidget);
  });

  testWidgets('an unfinished area whose total was never known says only that', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(
      idle.copyWith(
        areas: const [OfflineArea(id: 1, name: '50 km', key: 'b')],
        costs: const {
          'b': OfflineAreaCost(
            tiles: 500,
            bytes: 4 * 1024 * 1024,
            complete: false,
          ),
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('4.0 MB · 500 tiles · unfinished'), findsOneWidget);
  });

  testWidgets('an area kept by a build that recorded nothing shows no cost', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(
      idle.copyWith(
        areas: const [OfflineArea(id: 4, name: '', key: '')],
      ),
    );
    await tester.pumpAndSettle();
    // No name either: the id stands in rather than an empty row.
    expect(find.text('#4'), findsOneWidget);
    expect(find.textContaining('MB ·'), findsNothing);
  });

  testWidgets('the region being written into cannot be deleted', (
    tester,
  ) async {
    await pump(tester);
    cubit.busyRegions = const {9};
    cubit.show(
      idle.copyWith(
        areas: const [OfflineArea(id: 9, name: '10 km', key: 'c')],
        download: OfflineDownload(
          name: '10 km',
          progress: _progress(regionId: 9),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.delete_outline_rounded),
          )
          .onPressed,
      isNull,
    );
  });

  testWidgets('several attempts at one area are a single row', (tester) async {
    await pump(tester);
    cubit.show(
      idle.copyWith(
        areas: const [
          OfflineArea(id: 1, name: '50 km', key: 'same'),
          OfflineArea(id: 2, name: '50 km', key: 'same'),
        ],
        costs: const {'same': OfflineAreaCost(tiles: 10, bytes: 1024)},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('50 km'), findsOneWidget);
    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    expect(cubit.calls.where((call) => call.startsWith('delete:')), isEmpty);
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(cubit.calls.where((call) => call.startsWith('delete:')), isEmpty);
    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();
    // Deleting the row removes every region holding it, not just one.
    expect(cubit.calls, contains('delete:1,2'));
  });

  testWidgets('a failure is reported once and then cleared', (tester) async {
    await pump(tester);
    cubit.show(idle);
    await tester.pumpAndSettle();
    cubit.show(idle.copyWith(failed: true));
    await tester.pumpAndSettle();
    expect(find.text('Download failed'), findsOneWidget);
    expect(cubit.calls, contains('failureReported'));
  });

  testWidgets('a storage failure uses a storage-specific message', (
    tester,
  ) async {
    await pump(tester);
    cubit.show(idle);
    await tester.pumpAndSettle();
    cubit.show(idle.copyWith(storageFailed: true));
    await tester.pumpAndSettle();
    expect(find.text('Could not update offline maps.'), findsOneWidget);
    expect(find.text('Download failed'), findsNothing);
    expect(cubit.calls, contains('failureReported'));
  });

  testWidgets('the radius moves in tens, up to a hundred', (tester) async {
    await pump(tester);
    cubit.show(idle);
    await tester.pumpAndSettle();
    final slider = tester.getRect(find.byType(Slider));
    await tester.tapAt(Offset(slider.right - 1, slider.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('Radius: 100 km'), findsOneWidget);
  });
}
