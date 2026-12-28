import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:activity_profile/activity_profile.dart';
import 'package:wall_clock/wall_clock.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:activities/testing.dart';
import 'package:activities/activities.dart';
import 'package:furtive/app/locator.dart';
import 'package:furtive/features/activities/import_activity_from_gpx_use_case.dart';

class _GrowingGpxFile extends Fake implements File {
  var readPastLimit = false;

  @override
  Uri get uri => Uri.file('/test.gpx');

  @override
  Future<int> length() async => 32;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async =>
      '<gpx><trkpt lat="0" lon="0"/></gpx>';

  @override
  Stream<List<int>> openRead([int? start, int? end]) async* {
    final chunk = Uint8List(64 * 1024)..fillRange(0, 64 * 1024, 0x20);
    for (var i = 0; i < 160; i++) {
      yield chunk;
    }
    yield [0x20]; // The file grows one byte beyond 10 MiB during the read.
    readPastLimit = true;
    yield [0x20];
  }
}

/// End-to-end test of ImportActivityFromGpxUseCase — exercises the real
/// parse → segment-stitch → persist path against an in-memory database.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LocalDatabase db;
  late Directory tmp;

  setUp(() async {
    db = LocalDatabase.forTesting(NativeDatabase.memory());
    LocalDatabase.installSharedForTesting(db);
    tmp = await Directory.systemTemp.createTemp('furtive_gpx_test');
  });

  tearDown(() async {
    await db.close();
    await getIt.reset();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<File> writeGpx(String body) async {
    final f = File('${tmp.path}/test.gpx');
    await f.writeAsString(body);
    return f;
  }

  test(
    'rejects cumulative distance that would generate too many splits',
    () async {
      final file = await writeGpx('''
<gpx><trk><trkseg>
  <trkpt lat="0" lon="0"/>
  <trkpt lat="0" lon="165"/>
  <trkpt lat="0" lon="0"/>
  <trkpt lat="0" lon="165"/>
</trkseg></trk></gpx>''');
      await expectLater(
        ImportActivityFromGpxUseCase()(file),
        throwsA(isA<GpxParseError>()),
      );
      expect(await db.select(db.activities).get(), isEmpty);
    },
  );

  test(
    'the validated GPX distance survives subsecond ties in SQLite',
    () async {
      final file = await writeGpx('''
<gpx><trk><trkseg>
  <trkpt lat="0" lon="0"><time>2026-12-27T10:00:00.100Z</time></trkpt>
  <trkpt lat="0" lon="165"><time>2026-12-27T10:00:00.400Z</time></trkpt>
  <trkpt lat="0" lon="0"><time>2026-12-27T10:00:00.200Z</time></trkpt>
  <trkpt lat="0" lon="165"><time>2026-12-27T10:00:00.500Z</time></trkpt>
  <trkpt lat="0" lon="0"><time>2026-12-27T10:00:00.300Z</time></trkpt>
  <trkpt lat="0" lon="165"><time>2026-12-27T10:00:00.600Z</time></trkpt>
</trkseg></trk></gpx>''');
      final repository = ActivityRepository(
        local: ActivityLocalDataSource(db: db),
      );
      final imported = await ImportActivityFromGpxUseCase(
        activities: repository,
      )(file);
      expect(imported.activeDistanceMeters, lessThan(40075000));
      final reloaded = await repository.fetchSingle(imported.id);
      expect(reloaded.activeDistanceMeters, imported.activeDistanceMeters);
      expect(reloaded.points.map((p) => p.position.longitude), [
        0,
        0,
        0,
        165,
        165,
        165,
      ]);
    },
  );

  test('imports points with implausible or missing-data elevation', () async {
    final file = await writeGpx('''
<gpx><trk><trkseg>
  <trkpt lat="0" lon="0"><ele>-1e308</ele></trkpt>
  <trkpt lat="0" lon="1"><ele>1e308</ele></trkpt>
  <trkpt lat="0" lon="2"><ele>-32768</ele></trkpt>
  <trkpt lat="0" lon="3"><ele>-9999</ele></trkpt>
</trkseg></trk></gpx>''');
    final imported = await ImportActivityFromGpxUseCase()(file);
    expect(imported.points.map((point) => point.position.elevation), [
      0,
      0,
      0,
      0,
    ]);
    expect(imported.activeElevationGain, 0);
    expect(await db.select(db.activities).get(), hasLength(1));
  });

  test('imports a long flight and derives its splits', () async {
    final file = await writeGpx('''
<gpx><trk><type>flight</type><trkseg>
  <trkpt lat="51" lon="0"><ele>120</ele><time>2026-12-27T10:00:00Z</time></trkpt>
  <trkpt lat="53" lon="-40"><ele>12400</ele><time>2026-12-27T13:00:00Z</time></trkpt>
  <trkpt lat="41" lon="-74"><ele>30</ele><time>2026-12-27T17:00:00Z</time></trkpt>
</trkseg></trk></gpx>''');
    final imported = await ImportActivityFromGpxUseCase()(file);
    expect(imported.activeDistanceInKm, greaterThan(5000));
    expect(imported.kmSplits.length, greaterThan(5000));
    expect(imported.activeElevationGain.isFinite, isTrue);
  });

  test(
    'rejects oversized streamed bytes despite a small reported size',
    () async {
      final file = _GrowingGpxFile();

      await expectLater(
        ImportActivityFromGpxUseCase()(file),
        throwsA(
          isA<GpxParseError>().having(
            (e) => e.message,
            'message',
            contains('too large'),
          ),
        ),
      );
      expect(file.readPastLimit, isFalse);
      expect(await db.select(db.activities).get(), isEmpty);
    },
  );

  test('malformed UTF-8 is reported as an invalid GPX file', () async {
    final file = File('${tmp.path}/invalid.gpx');
    await file.writeAsBytes([0xff]);

    await expectLater(
      ImportActivityFromGpxUseCase()(file),
      throwsA(isA<GpxParseError>()),
    );
  });

  test('trims and truncates metadata without splitting emoji', () async {
    final namePrefix = '${'a' * 119}🚲';
    final descriptionPrefix = '${'b' * 1999}🌄';
    final file = await writeGpx('''
<gpx>
  <metadata><name>  ${namePrefix}x  </name><desc>  ${descriptionPrefix}y  </desc></metadata>
  <trk><trkseg><trkpt lat="0" lon="0"/></trkseg></trk>
</gpx>''');

    final activity = await ImportActivityFromGpxUseCase()(file);
    expect(activity.name, namePrefix);
    expect(activity.description, descriptionPrefix);
    final row = await db.select(db.activities).getSingle();
    expect(row.name, namePrefix);
    expect(row.description, descriptionPrefix);
  });

  test(
    'rejects track and route elements above the default point cap',
    () async {
      expect(maxGpxTrackPoints, 200000);
      final points = '<trkpt/>' * 200000;
      final file = await writeGpx('''
<gpx xmlns:x="http://www.topografix.com/GPX/1/1">
  <trk><trkseg>$points</trkseg></trk>
  <rte><x:rtept lat="0" lon="0"/></rte>
</gpx>''');

      await expectLater(
        ImportActivityFromGpxUseCase()(file),
        throwsA(
          isA<GpxParseError>().having(
            (e) => e.message,
            'message',
            contains('200000'),
          ),
        ),
      );
      expect(await db.select(db.activityPoints).get(), isEmpty);
    },
  );

  test('rejects recursive segments that would duplicate points', () async {
    final file = await writeGpx('''
<gpx><trk><trkseg><trkseg>
  <trkpt lat="0" lon="0"/>
</trkseg></trkseg></trk></gpx>''');

    await expectLater(
      ImportActivityFromGpxUseCase()(file),
      throwsA(
        isA<GpxParseError>().having(
          (e) => e.message,
          'message',
          contains('Nested <trkseg>'),
        ),
      ),
    );
    expect(await db.select(db.activityPoints).get(), isEmpty);
  });

  test('rejects excessively deep XML', () async {
    final file = await writeGpx(
      '<gpx>${'<extensions>' * 64}${'</extensions>' * 64}</gpx>',
    );

    await expectLater(
      ImportActivityFromGpxUseCase()(file),
      throwsA(
        isA<GpxParseError>().having(
          (e) => e.message,
          'message',
          contains('nesting is too deep'),
        ),
      ),
    );
  });

  test('single-segment import marks every point active', () async {
    final file = await writeGpx('''
<?xml version="1.0"?>
<gpx version="1.1" creator="t" xmlns="http://www.topografix.com/GPX/1/1">
  <trk><trkseg>
    <trkpt lat="0" lon="0"><time>2026-01-01T00:00:00Z</time></trkpt>
    <trkpt lat="0" lon="0.001"><time>2026-01-01T00:00:10Z</time></trkpt>
  </trkseg></trk>
</gpx>''');

    final activity = await ImportActivityFromGpxUseCase()(file);
    expect(activity.points.length, 2);
    expect(
      activity.points.every(
        (p) => p.status == ActivityPointStatusEntity.active,
      ),
      isTrue,
    );
    expect(activity.activeDistanceMeters, closeTo(111.32, 2));
  });

  test('imports metadata description and a standard track type', () async {
    final file = await writeGpx('''
<?xml version="1.0"?>
<gpx version="1.1" creator="t" xmlns="http://www.topografix.com/GPX/1/1">
  <metadata><name>Morning ride</name><desc>River path</desc></metadata>
  <trk><type>cycling</type><trkseg>
    <trkpt lat="0" lon="0"><time>2026-01-01T00:00:00Z</time></trkpt>
    <trkpt lat="0" lon="0.001"><time>2026-01-01T00:00:10Z</time></trkpt>
  </trkseg></trk>
</gpx>''');

    final activity = await ImportActivityFromGpxUseCase()(file);

    expect(activity.name, 'Morning ride');
    expect(activity.description, 'River path');
    expect(activity.activityType, ActivityTypeEntity.bike);
  });

  test('missing times are synthesized from the injected clock', () async {
    final file = await writeGpx('''
<?xml version="1.0"?>
<gpx version="1.1" creator="t" xmlns="http://www.topografix.com/GPX/1/1">
  <trk><trkseg>
    <trkpt lat="0" lon="0"/>
    <trkpt lat="0" lon="0.001"/>
  </trkseg></trk>
</gpx>''');
    final now = DateTime.utc(2026, 7, 29, 12);

    final activity = await ImportActivityFromGpxUseCase(clock: FixedClock(now))(
      file,
    );

    expect(activity.points.map((p) => p.time), [
      now,
      now.add(const Duration(seconds: 1)),
    ]);
  });

  test('multi-segment import does not bridge the gap between segments', () async {
    // Two segments ~111 km apart. The straight-line jump between them must NOT
    // count as travelled distance (GPX <trkseg> = discontinuity).
    final file = await writeGpx('''
<?xml version="1.0"?>
<gpx version="1.1" creator="t" xmlns="http://www.topografix.com/GPX/1/1">
  <trk>
    <trkseg>
      <trkpt lat="0" lon="0"><time>2026-01-01T00:00:00Z</time></trkpt>
      <trkpt lat="0" lon="0.001"><time>2026-01-01T00:00:10Z</time></trkpt>
    </trkseg>
    <trkseg>
      <trkpt lat="0" lon="1.000"><time>2026-01-01T00:00:20Z</time></trkpt>
      <trkpt lat="0" lon="1.001"><time>2026-01-01T00:00:30Z</time></trkpt>
      <trkpt lat="0" lon="1.002"><time>2026-01-01T00:00:40Z</time></trkpt>
    </trkseg>
  </trk>
</gpx>''');

    final activity = await ImportActivityFromGpxUseCase()(file);

    // 2 (seg1) + 2 (signalLost gap brackets) + 3 (seg2) = 7.
    expect(activity.points.length, 7);
    // The gap is bracketed by two signalLost boundaries: a duplicate of
    // seg1's last point (lon 0.001) and one of seg2's first (lon 1.000).
    final lost = activity.points
        .where((p) => p.status == ActivityPointStatusEntity.signalLost)
        .toList();
    expect(lost.length, 2);
    expect(lost.first.position.longitude, closeTo(0.001, 1e-9));
    expect(lost.last.position.longitude, closeTo(1.000, 1e-9));

    // Active distance = seg1 (~111 m) + seg2's TWO active legs (~222 m) = ~333,
    // NOT the ~111 km jump across the discontinuity, and not under-counting
    // seg2's first leg.
    expect(activity.activeDistanceMeters, closeTo(333, 5));

    // The gap carries its own metrics: ~10 s of signal lost (minus the 2µs
    // taken by the brackets) and the ~111 km straight line as an informative
    // distance — neither leaks into the active stats.
    expect(activity.signalLostDuration.inSeconds, 9); // 10s - 2µs floors to 9
    expect(activity.signalLostDistanceMeters, closeTo(111195, 500));
    expect(activity.activeDuration, const Duration(seconds: 30));
  });

  test('separate <trk> blocks are also treated as discontinuities', () async {
    final file = await writeGpx('''
<?xml version="1.0"?>
<gpx version="1.1" creator="t" xmlns="http://www.topografix.com/GPX/1/1">
  <trk><trkseg>
    <trkpt lat="0" lon="0"><time>2026-01-01T00:00:00Z</time></trkpt>
    <trkpt lat="0" lon="0.001"><time>2026-01-01T00:00:10Z</time></trkpt>
  </trkseg></trk>
  <trk><trkseg>
    <trkpt lat="0" lon="2.000"><time>2026-01-01T00:00:20Z</time></trkpt>
    <trkpt lat="0" lon="2.001"><time>2026-01-01T00:00:30Z</time></trkpt>
  </trkseg></trk>
</gpx>''');

    final activity = await ImportActivityFromGpxUseCase()(file);
    final lost = activity.points.where(
      (p) => p.status == ActivityPointStatusEntity.signalLost,
    );
    expect(lost.length, 2);
    expect(activity.activeDistanceMeters, closeTo(222.6, 5));
  });

  test('startedAt/stoppedAt use min/max over all points, not document order — '
      'a file with out-of-chronological-order <trk> blocks (e.g. concatenated '
      'recordings) must not report stoppedAt before startedAt', () async {
    final file = await writeGpx('''
<?xml version="1.0"?>
<gpx version="1.1" creator="t" xmlns="http://www.topografix.com/GPX/1/1">
  <trk><trkseg>
    <trkpt lat="0" lon="1.000"><time>2026-01-01T01:00:00Z</time></trkpt>
    <trkpt lat="0" lon="1.001"><time>2026-01-01T01:00:10Z</time></trkpt>
  </trkseg></trk>
  <trk><trkseg>
    <trkpt lat="0" lon="0.000"><time>2026-01-01T00:00:00Z</time></trkpt>
    <trkpt lat="0" lon="0.001"><time>2026-01-01T00:00:10Z</time></trkpt>
  </trkseg></trk>
</gpx>''');

    final activity = await ImportActivityFromGpxUseCase()(file);
    expect(activity.startedAt, DateTime.parse('2026-01-01T00:00:00Z'));
    expect(activity.stoppedAt, DateTime.parse('2026-01-01T01:00:10Z'));
  });

  test('out-of-chronological-order <trk> blocks do not bridge the gap into '
      'active distance/duration (regression: document-order bracketing used '
      'to leave only a stray boundary point once the entity re-sorts by '
      'time, counting the ~111 km jump and ~1 h span as active)', () async {
    final file = await writeGpx('''
<?xml version="1.0"?>
<gpx version="1.1" creator="t" xmlns="http://www.topografix.com/GPX/1/1">
  <trk><trkseg>
    <trkpt lat="0" lon="1.000"><time>2026-01-01T01:00:00Z</time></trkpt>
    <trkpt lat="0" lon="1.001"><time>2026-01-01T01:00:10Z</time></trkpt>
  </trkseg></trk>
  <trk><trkseg>
    <trkpt lat="0" lon="0.000"><time>2026-01-01T00:00:00Z</time></trkpt>
    <trkpt lat="0" lon="0.001"><time>2026-01-01T00:00:10Z</time></trkpt>
  </trkseg></trk>
</gpx>''');

    final activity = await ImportActivityFromGpxUseCase()(file);

    // Exactly the same shape as the chronologically-ordered multi-<trk>
    // test: 2 signalLost boundary points bracketing the gap.
    final lost = activity.points.where(
      (p) => p.status == ActivityPointStatusEntity.signalLost,
    );
    expect(lost.length, 2);

    // Each <trk> is a ~111 m leg (0.001 deg of longitude at the equator).
    // Active distance must be ~222 m total, NOT the ~111 km jump between
    // lon 0.001 and lon 1.000 that document-order bracketing let through.
    expect(activity.activeDistanceMeters, closeTo(222.6, 5));
    // Active duration must be the sum of the two 10 s legs, NOT the ~1 h
    // wall-clock span between the two out-of-order tracks.
    expect(activity.activeDuration, const Duration(seconds: 20));
  });

  test('a file with no track points is rejected', () async {
    final file = await writeGpx('''
<?xml version="1.0"?>
<gpx version="1.1" creator="t" xmlns="http://www.topografix.com/GPX/1/1">
  <metadata><name>empty</name></metadata>
</gpx>''');
    expect(
      () => ImportActivityFromGpxUseCase()(file),
      throwsA(isA<GpxNoPointsError>()),
    );
  });
}
