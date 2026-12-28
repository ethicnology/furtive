import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:activities/testing.dart';
import 'package:activities/activities.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'secure_delete scrubs cascaded coordinates from the SQLite file',
    () async {
      final tmp = await Directory.systemTemp.createTemp(
        'furtive_secure_delete',
      );
      addTearDown(() => tmp.delete(recursive: true));
      final file = File('${tmp.path}/activities.sqlite');
      final raw = sqlite3.open(file.path)
        ..execute('PRAGMA secure_delete = OFF');
      final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
      addTearDown(db.close);
      final setting = await db.customSelect('PRAGMA secure_delete').getSingle();

      final t = DateTime.utc(2026, 1, 1, 12);
      const latitude = 48.123456789123;
      const longitude = -2.987654321987;
      await ActivityLocalDataSource(db: db).store(
        ActivityModel(
          id: 'gps',
          name: 'Track',
          description: '',
          createdAt: t,
          startedAt: t,
          stoppedAt: t,
          points: [
            ActivityPointModel(
              latitude: latitude,
              longitude: longitude,
              elevation: 0,
              time: t,
              status: ActivityPointsStatusColumn.active,
            ),
          ],
        ),
      );

      // SQLite encodes non-integral REAL values as big-endian binary64.
      String coordinateBytes(double value) => String.fromCharCodes(
        (ByteData(8)..setFloat64(0, value, Endian.big)).buffer.asUint8List(),
      );
      Future<String> readDatabaseBytes() async =>
          String.fromCharCodes(await file.readAsBytes());

      final beforeDelete = await readDatabaseBytes();
      expect(beforeDelete.contains(coordinateBytes(latitude)), isTrue);
      expect(beforeDelete.contains(coordinateBytes(longitude)), isTrue);

      // Delete the parent directly to exercise the FK cascade as well.
      await db.delete(db.activities).go();
      expect(await db.select(db.activities).get(), isEmpty);
      expect(await db.select(db.activityPoints).get(), isEmpty);
      final afterDelete = await readDatabaseBytes();
      expect(afterDelete.contains(coordinateBytes(latitude)), isFalse);
      expect(afterDelete.contains(coordinateBytes(longitude)), isFalse);
      expect(setting.read<int>('secure_delete'), 1);
    },
  );

  group('v9 recording checkpoint migration', () {
    Database legacyDatabase() {
      final raw = sqlite3.openInMemory();
      raw.execute('''
        CREATE TABLE preferences (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          map_theme TEXT NOT NULL,
          has_completed_onboarding INTEGER NOT NULL DEFAULT 0,
          ui_locale TEXT NULL,
          last_shown_changelog_version TEXT NULL,
          map_tiles_enabled INTEGER NOT NULL DEFAULT 1,
          show_on_lock_screen INTEGER NOT NULL DEFAULT 1,
          map_controls_on_left INTEGER NOT NULL DEFAULT 0,
          last_activity_type TEXT NOT NULL DEFAULT 'walk',
          recording_detail TEXT NOT NULL DEFAULT 'balanced'
        );
        INSERT INTO preferences (id, map_theme) VALUES (1, 'dark');
        CREATE TABLE activities (
          id TEXT NOT NULL PRIMARY KEY,
          name TEXT NOT NULL,
          description TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          started_at INTEGER NOT NULL,
          stopped_at INTEGER NULL,
          distance_meters REAL NOT NULL DEFAULT -1,
          active_duration_ms INTEGER NOT NULL DEFAULT -1,
          activity_type TEXT NOT NULL DEFAULT 'unknown'
        );
        INSERT INTO activities VALUES
          ('legacy', 'Track', '', 1000, 1000, NULL, 42, 15000, 'walk');
        PRAGMA user_version = 9;
      ''');
      return raw;
    }

    test('adds the milestone interval a v9 preferences table lacks', () async {
      // The one column that only a database sitting at exactly 9 receives
      // from an additive step: anything older is rebuilt from
      // newPreferenceColumns by the v9 TableMigration and already has it.
      // Aggregating the two in-flight revisions into v10 is precisely the
      // change that could have dropped this path, so it is asserted here.
      final raw = legacyDatabase();
      expect(
        raw.select("PRAGMA table_info('preferences')").map((r) => r['name']),
        isNot(contains('map_milestone_interval_km')),
        reason: 'the fixture must really be a v9 table',
      );

      final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
      addTearDown(db.close);
      final row = await (db.select(
        db.preferences,
      )..where((t) => t.id.equals(1))).getSingle();

      expect(row.mapMilestoneIntervalKm, 1);
      expect(raw.select('PRAGMA user_version').single.values.single, 10);
    });

    test(
      'preserves legacy activity and round-trips precise pause commands',
      () async {
        final raw = legacyDatabase();
        final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
        addTearDown(db.close);
        final local = ActivityLocalDataSource(db: db);
        expect(await local.fetchRecordingCheckpoint('legacy'), isNull);
        final row = await db.select(db.activities).getSingle();
        expect(row.name, 'Track');
        expect(row.distanceMeters, 42);
        expect(row.activeDurationMs, 15000);
        expect(row.activityType, ActivityTypeColumn.walk);
        expect(raw.select('PRAGMA user_version').single.values.single, 10);

        final pausedAt = DateTime.utc(2026, 9, 22, 12, 0, 10, 250);
        const completed = Duration(seconds: 8, milliseconds: 125);
        await local.saveRecordingCheckpoint(
          'legacy',
          pausedAt: pausedAt,
          completedPauses: completed,
        );
        expect(await local.fetchRecordingCheckpoint('legacy'), (
          pausedAt: pausedAt,
          completedPauses: completed,
        ));
        await local.saveRecordingCheckpoint(
          'legacy',
          pausedAt: null,
          completedPauses: completed + const Duration(seconds: 20),
        );
        expect(await local.fetchRecordingCheckpoint('legacy'), (
          pausedAt: null,
          completedPauses: completed + const Duration(seconds: 20),
        ));
        raw.execute(
          "UPDATE activities SET stopped_at = 2000 WHERE id = 'legacy'",
        );
        await expectLater(
          local.saveRecordingCheckpoint(
            'legacy',
            pausedAt: pausedAt,
            completedPauses: Duration.zero,
          ),
          throwsA(isA<Exception>()),
        );
        expect(
          (await local.fetchRecordingCheckpoint('legacy'))!.pausedAt,
          isNull,
        );
      },
    );

    test(
      'rolls back the first column when the second alteration fails',
      () async {
        final raw = legacyDatabase();
        raw.execute(
          'ALTER TABLE activities ADD COLUMN recording_completed_pause_ms INTEGER',
        );
        final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
        addTearDown(db.close);
        await expectLater(db.select(db.activities).get(), throwsA(anything));
        final names = raw
            .select("PRAGMA table_info('activities')")
            .map((row) => row['name']);
        expect(names, isNot(contains('recording_paused_at_ms')));
        expect(raw.select('PRAGMA user_version').single.values.single, 9);
      },
    );
  });

  group('v2 -> current migration', () {
    test(
      'adds new columns with defaults and preserves existing rows',
      () async {
        // Build a v2-shaped database and stamp user_version = 2 so opening
        // LocalDatabase runs every onUpgrade step in sequence (2->3->4).
        final raw = sqlite3.openInMemory();
        raw.execute('''
        CREATE TABLE preferences (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          map_theme TEXT NOT NULL,
          map_language TEXT NOT NULL,
          accuracy_in_meters INTEGER NOT NULL,
          has_completed_onboarding INTEGER NOT NULL DEFAULT 0
            CHECK ("has_completed_onboarding" IN (0, 1)),
          ui_locale TEXT NULL,
          last_shown_changelog_version TEXT NULL
        );
      ''');
        raw.execute('''
        CREATE TABLE activities (
          id TEXT NOT NULL PRIMARY KEY,
          name TEXT NOT NULL,
          description TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          started_at INTEGER NOT NULL,
          stopped_at INTEGER NULL
        );
      ''');
        // activity_points predates every migration exercised here — v2/v3/v4
        // never touched it — but v5 (below) adds columns to it, so the fake
        // "device on v2" schema needs it present, as a real device would.
        raw.execute('''
        CREATE TABLE activity_points (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          latitude REAL NOT NULL,
          longitude REAL NOT NULL,
          elevation REAL NOT NULL,
          time INTEGER NOT NULL,
          activity_id TEXT NOT NULL REFERENCES activities (id),
          status TEXT NOT NULL
        );
      ''');
        raw.execute('''
        INSERT INTO preferences
          (id, map_theme, map_language, accuracy_in_meters,
           has_completed_onboarding, ui_locale, last_shown_changelog_version)
        VALUES (1, 'white', 'en', 0, 1, 'fr', '1.1.0');
      ''');
        raw.execute('''
        INSERT INTO activities
          (id, name, description, created_at, started_at, stopped_at)
        VALUES ('old', 'Track', '', 1000, 1000, 2000);
      ''');
        raw.execute('''
        INSERT INTO activity_points
          (latitude, longitude, elevation, time, activity_id, status)
        VALUES (48.0, 2.0, 100, 1000, 'old', 'active');
      ''');
        raw.execute('PRAGMA user_version = 2;');

        final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
        addTearDown(db.close);

        // First query triggers the migration.
        final prefs = await (db.select(
          db.preferences,
        )..where((t) => t.id.equals(1))).getSingle();

        expect(db.schemaVersion, 10);
        // Existing preferences survive untouched.
        expect(prefs.mapTheme, MapThemeColumn.white);
        expect(prefs.hasCompletedOnboarding, isTrue);
        expect(prefs.uiLocale, 'fr');
        expect(prefs.lastShownChangelogVersion, '1.1.0');
        // v4 aggregate columns added with the -1 "not computed" sentinel; the
        // existing activity row is preserved.
        final activity = await (db.select(
          db.activities,
        )..where((t) => t.id.equals('old'))).getSingle();
        expect(activity.name, 'Track');
        expect(activity.distanceMeters, -1);
        expect(activity.activeDurationMs, -1);

        // v5 quality columns added as NULL ("unknown"), not backfilled; the
        // existing point survives with its original lat/lon/elevation intact.
        final point = await (db.select(
          db.activityPoints,
        )..where((t) => t.activityId.equals('old'))).getSingle();
        expect(point.latitude, 48.0);
        expect(point.accuracy, isNull);
        expect(point.verticalAccuracy, isNull);

        // v6 map-tiles opt-out added with its true default — an upgrading
        // user keeps today's tile-fetching behaviour unless they opt out.
        expect(prefs.mapTilesEnabled, isTrue);

        // v7 lock-screen-visibility toggle, same true-default treatment.
        expect(prefs.showOnLockScreen, isTrue);

        // v9 rebuilt the preferences table without map_language. Every
        // assertion above already ran against the post-v9 row, so they double
        // as proof the rebuild copied the data across rather than reseeding
        // defaults; this checks the column itself is actually gone.
        final columns = raw
            .select("SELECT name FROM pragma_table_info('preferences')")
            .map((r) => r['name'] as String)
            .toSet();
        expect(columns, isNot(contains('map_language')));
        expect(columns, contains('map_theme'));
      },
    );

    test(
      'v8 drops trace_points/trace_metadatas, purging any residual '
      'third-party trace data the removed local-store feature accumulated',
      () async {
        final raw = sqlite3.openInMemory();
        raw.execute('''
        CREATE TABLE preferences (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          map_theme TEXT NOT NULL,
          map_language TEXT NOT NULL,
          accuracy_in_meters INTEGER NOT NULL,
          has_completed_onboarding INTEGER NOT NULL DEFAULT 0
            CHECK ("has_completed_onboarding" IN (0, 1)),
          ui_locale TEXT NULL,
          last_shown_changelog_version TEXT NULL,
          check_updates INTEGER NOT NULL DEFAULT 1
            CHECK ("check_updates" IN (0, 1)),
          map_tiles_enabled INTEGER NOT NULL DEFAULT 1
            CHECK ("map_tiles_enabled" IN (0, 1)),
          show_on_lock_screen INTEGER NOT NULL DEFAULT 1
            CHECK ("show_on_lock_screen" IN (0, 1))
        );
      ''');
        raw.execute('''
        CREATE TABLE activities (
          id TEXT NOT NULL PRIMARY KEY,
          name TEXT NOT NULL,
          description TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          started_at INTEGER NOT NULL,
          stopped_at INTEGER NULL,
          distance_meters REAL NOT NULL DEFAULT -1,
          active_duration_ms INTEGER NOT NULL DEFAULT -1
        );
      ''');
        raw.execute('''
        CREATE TABLE activity_points (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          latitude REAL NOT NULL,
          longitude REAL NOT NULL,
          elevation REAL NOT NULL,
          time INTEGER NOT NULL,
          activity_id TEXT NOT NULL REFERENCES activities (id),
          status TEXT NOT NULL,
          accuracy REAL NULL,
          vertical_accuracy REAL NULL
        );
      ''');
        // The tables the removed local-trace-store feature used to write —
        // present on any real device that had panned the map before this
        // fix, with leftover third-party OSM data still in them.
        raw.execute('''
        CREATE TABLE trace_metadatas (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          description TEXT NOT NULL,
          url TEXT NOT NULL
        );
      ''');
        raw.execute('''
        CREATE TABLE trace_points (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          latitude REAL NOT NULL,
          longitude REAL NOT NULL,
          elevation REAL NULL,
          time INTEGER NULL,
          trace_id INTEGER NOT NULL REFERENCES trace_metadatas (id)
        );
      ''');
        raw.execute('''
        INSERT INTO preferences (id, map_theme, map_language, accuracy_in_meters)
        VALUES (1, 'white', 'en', 0);
      ''');
        raw.execute('''
        INSERT INTO trace_metadatas (id, name, description, url)
        VALUES (1, 'Some OSM trace', '', 'https://example.com');
      ''');
        raw.execute('''
        INSERT INTO trace_points (latitude, longitude, trace_id)
        VALUES (48.0, 2.0, 1);
      ''');
        raw.execute('PRAGMA user_version = 7;');

        final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
        addTearDown(db.close);

        // First query triggers the migration.
        await (db.select(
          db.preferences,
        )..where((t) => t.id.equals(1))).getSingle();
        expect(db.schemaVersion, 10);

        final remainingTables = raw
            .select(
              "SELECT name FROM sqlite_master WHERE type='table' AND "
              "name IN ('trace_points', 'trace_metadatas')",
            )
            .map((row) => row['name'] as String)
            .toList();
        expect(remainingTables, isEmpty);
      },
    );

    test(
      'v1 -> current: the from < 2 step (add columns, backfill, create '
      'indices) actually runs and survives a full replay to schemaVersion',
      () async {
        // v1 predates hasCompletedOnboarding/uiLocale/lastShownChangelogVersion
        // and the two hot-column indices — nothing in this suite exercises
        // the `if (from < 2)` block otherwise (every other fixture starts at
        // user_version 2 or 7).
        final raw = sqlite3.openInMemory();
        raw.execute('''
        CREATE TABLE preferences (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          map_theme TEXT NOT NULL,
          map_language TEXT NOT NULL,
          accuracy_in_meters INTEGER NOT NULL
        );
      ''');
        raw.execute('''
        CREATE TABLE activities (
          id TEXT NOT NULL PRIMARY KEY,
          name TEXT NOT NULL,
          description TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          started_at INTEGER NOT NULL,
          stopped_at INTEGER NULL
        );
      ''');
        raw.execute('''
        CREATE TABLE activity_points (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          latitude REAL NOT NULL,
          longitude REAL NOT NULL,
          elevation REAL NOT NULL,
          time INTEGER NOT NULL,
          activity_id TEXT NOT NULL REFERENCES activities (id),
          status TEXT NOT NULL
        );
      ''');
        raw.execute('''
        INSERT INTO preferences (id, map_theme, map_language, accuracy_in_meters)
        VALUES (1, 'dark', 'en', 0);
      ''');
        raw.execute('''
        INSERT INTO activities (id, name, description, created_at, started_at, stopped_at)
        VALUES ('v1', 'Track', '', 1000, 1000, 2000);
      ''');
        raw.execute('PRAGMA user_version = 1;');

        final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
        addTearDown(db.close);

        final prefs = await (db.select(
          db.preferences,
        )..where((t) => t.id.equals(1))).getSingle();

        expect(db.schemaVersion, 10);
        // v2 backfill: existing users skip onboarding and get the changelog
        // sentinel; fresh installs (not this path) get the column defaults.
        expect(prefs.hasCompletedOnboarding, isTrue);
        expect(prefs.lastShownChangelogVersion, '0.0.0');
        expect(prefs.uiLocale, isNull);
        // v6/v7 defaults preserved through the full replay from v1.
        expect(prefs.mapTilesEnabled, isTrue);
        expect(prefs.showOnLockScreen, isTrue);

        final activity = await (db.select(
          db.activities,
        )..where((t) => t.id.equals('v1'))).getSingle();
        expect(activity.distanceMeters, -1);

        // The v2 step's createIndex calls didn't throw / silently no-op.
        final indexNames = raw
            .select(
              "SELECT name FROM sqlite_master WHERE type='index' AND "
              "name IN ('idx_activity_points_activity_id', "
              "'idx_activities_started_at')",
            )
            .map((row) => row['name'] as String)
            .toList();
        expect(indexNames, hasLength(2));
      },
    );

    test('refuses to open a database with a newer schema version than '
        'this build knows about (downgrade guard)', () async {
      // Simulates sideloading an older APK/IPA over a DB written by a newer
      // version — without a guard, drift would silently no-op every
      // migration step and stamp the LOWER version into user_version,
      // corrupting the version bookkeeping (see M1 in the audit).
      final raw = sqlite3.openInMemory();
      raw.execute('''
        CREATE TABLE preferences (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          map_theme TEXT NOT NULL,
          map_language TEXT NOT NULL,
          accuracy_in_meters INTEGER NOT NULL
        );
      ''');
      raw.execute('PRAGMA user_version = 99;');

      final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
      addTearDown(db.close);

      expect(() => db.select(db.preferences).get(), throwsA(isA<StateError>()));
    });

    test(
      'v9 drops both dead preference columns, check_updates and accuracy_in_meters',
      () async {
        // The in-app GitHub update check is gone, so its opt-out column must go
        // too — a dropped feature leaving a column behind is how a schema
        // accumulates dead weight nobody dares touch later.
        //
        // Asserts the schema, not a value: reading the column back would only
        // prove drift stopped mapping it, which is also true if the column is
        // still sitting in SQLite.
        final raw = sqlite3.openInMemory();
        raw.execute('''
        CREATE TABLE preferences (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          map_theme TEXT NOT NULL DEFAULT 'light',
          accuracy_in_meters INTEGER NOT NULL DEFAULT 25,
          has_completed_onboarding INTEGER NOT NULL DEFAULT 0,
          ui_locale TEXT NULL,
          last_shown_changelog_version TEXT NULL,
          check_updates INTEGER NOT NULL DEFAULT 1,
          map_tiles_enabled INTEGER NOT NULL DEFAULT 1,
          show_on_lock_screen INTEGER NOT NULL DEFAULT 1
        );
      ''');
        // A real v8 database has this table, and the v9 step adds a column to
        // it. Without it here the fixture would only exercise half the upgrade.
        raw.execute('''
        CREATE TABLE activities (
          id TEXT NOT NULL PRIMARY KEY,
          name TEXT NOT NULL,
          description TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          started_at INTEGER NOT NULL,
          stopped_at INTEGER NULL,
          distance_meters REAL NOT NULL DEFAULT -1,
          active_duration_ms INTEGER NOT NULL DEFAULT -1
        );
      ''');
        raw.execute(
          "INSERT INTO preferences (map_theme, ui_locale, check_updates) "
          "VALUES ('dark', 'fr', 0);",
        );
        // A real v8 database has this table, and the v9 step rebuilds it to put
        // ON DELETE CASCADE on the foreign key. Without it here the fixture would
        // only exercise part of the upgrade.
        raw.execute('''
        CREATE TABLE activity_points (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          latitude REAL NOT NULL,
          longitude REAL NOT NULL,
          elevation REAL NOT NULL,
          time INTEGER NOT NULL,
          activity_id TEXT NOT NULL REFERENCES activities (id),
          status TEXT NOT NULL,
          -- Added by the v5 step, so a real v8 database has them.
          accuracy REAL NULL,
          vertical_accuracy REAL NULL
        );
      ''');
        raw.execute('PRAGMA user_version = 8;');

        final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
        addTearDown(db.close);

        // Force the migration to run.
        final prefs = await (db.select(
          db.preferences,
        )..where((t) => t.id.equals(1))).getSingle();

        final columns = raw
            .select('PRAGMA table_info(preferences)')
            .map((row) => row['name'] as String)
            .toSet();
        expect(
          columns,
          isNot(contains('check_updates')),
          reason: 'v9 must drop the column, not merely stop reading it',
        );
        // The residue of a user-facing GPS precision setting removed some
        // versions ago: always written as 0, threaded through the entity, model
        // and data source, and never read to drive anything. Its history is the
        // argument for exposing sampling as an intent (recordingDetail) rather
        // than as raw numbers.
        expect(
          columns,
          isNot(contains('accuracy_in_meters')),
          reason: 'the dead precision setting goes in the same rebuild',
        );
        // Both dropped by ONE table rebuild. They were two separate migration
        // steps making the identical call on the identical table until the
        // release history showed neither had ever shipped.
        expect(
          columns,
          containsAll(<String>[
            'map_controls_on_left',
            'last_activity_type',
            'recording_detail',
          ]),
          reason: 'and the new preferences arrive in that same rebuild',
        );
        // The rebuild must not lose the columns that are still in use.
        expect(prefs.mapTheme, MapThemeColumn.dark);
        expect(prefs.uiLocale, 'fr');
        expect(prefs.mapTilesEnabled, isTrue);
      },
    );

    test('v9 records an activity type, leaving existing activities unknown '
        'rather than guessing one', () async {
      // Backfilling a guess (everything was a walk) would silently restate
      // what every past recording meant — and the type is not cosmetic, it is
      // what sizes the sampling interval and the quality gate. `unknown` maps
      // to the permissive generic profile, which is the honest default.
      final raw = sqlite3.openInMemory();
      raw.execute('''
        CREATE TABLE preferences (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          map_theme TEXT NOT NULL DEFAULT 'light',
          accuracy_in_meters INTEGER NOT NULL DEFAULT 25,
          has_completed_onboarding INTEGER NOT NULL DEFAULT 0,
          ui_locale TEXT NULL,
          last_shown_changelog_version TEXT NULL,
          check_updates INTEGER NOT NULL DEFAULT 1,
          map_tiles_enabled INTEGER NOT NULL DEFAULT 1,
          show_on_lock_screen INTEGER NOT NULL DEFAULT 1
        );
      ''');
      raw.execute('''
        CREATE TABLE activities (
          id TEXT NOT NULL PRIMARY KEY,
          name TEXT NOT NULL,
          description TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          started_at INTEGER NOT NULL,
          stopped_at INTEGER NULL,
          distance_meters REAL NOT NULL DEFAULT -1,
          active_duration_ms INTEGER NOT NULL DEFAULT -1
        );
      ''');
      raw.execute(
        "INSERT INTO activities (id, name, description, created_at, "
        "started_at) VALUES ('old-run', 'Track', '', 1700000000, 1700000000);",
      );
      // A real v8 database has this table, and the v9 step rebuilds it to put
      // ON DELETE CASCADE on the foreign key. Without it here the fixture would
      // only exercise part of the upgrade.
      raw.execute('''
        CREATE TABLE activity_points (
          id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
          latitude REAL NOT NULL,
          longitude REAL NOT NULL,
          elevation REAL NOT NULL,
          time INTEGER NOT NULL,
          activity_id TEXT NOT NULL REFERENCES activities (id),
          status TEXT NOT NULL,
          -- Added by the v5 step, so a real v8 database has them.
          accuracy REAL NULL,
          vertical_accuracy REAL NULL
        );
      ''');
      raw.execute('PRAGMA user_version = 8;');

      final db = LocalDatabase.forTesting(NativeDatabase.opened(raw));
      addTearDown(db.close);

      final row = await (db.select(
        db.activities,
      )..where((t) => t.id.equals('old-run'))).getSingle();
      expect(row.activityType, ActivityTypeColumn.unknown);
      expect(row.name, 'Track', reason: 'the rest of the row survives');
    });
  });

  group('fresh database (onCreate + beforeOpen)', () {
    late LocalDatabase db;

    setUp(() {
      db = LocalDatabase.forTesting(NativeDatabase.memory());
      LocalDatabase.installSharedForTesting(db);
    });

    tearDown(() async {
      LocalDatabase.installSharedForTesting(null);
      await db.close();
    });

    test('seeds a default preferences row', () async {
      final row = await (db.select(
        db.preferences,
      )..where((t) => t.id.equals(1))).getSingle();
      expect(row.mapTheme, MapThemeColumn.dark);
      expect(row.hasCompletedOnboarding, isFalse);
    });

    test('foreign keys are enforced (orphan point insert rejected)', () async {
      expect(
        () => db
            .into(db.activityPoints)
            .insert(
              ActivityPointsCompanion.insert(
                activityId: 'does-not-exist',
                latitude: 1,
                longitude: 1,
                elevation: 0,
                time: DateTime.utc(2026),
                status: ActivityPointsStatusColumn.active,
              ),
            ),
        throwsA(isA<SqliteException>()),
      );
    });

    test('store() drops non-finite points but keeps the activity', () async {
      final ds = ActivityLocalDataSource();
      final t = DateTime.utc(2026, 1, 1, 12);
      await ds.store(
        ActivityModel(
          id: 'a1',
          name: 'Track',
          description: '',
          createdAt: t,
          startedAt: t,
          stoppedAt: t,
          points: [
            ActivityPointModel(
              latitude: double.nan,
              longitude: 2,
              elevation: 0,
              time: t,
              status: ActivityPointsStatusColumn.active,
            ),
            ActivityPointModel(
              latitude: 48.0,
              longitude: 2.0,
              elevation: 10,
              time: t.add(const Duration(seconds: 1)),
              status: ActivityPointsStatusColumn.active,
            ),
          ],
        ),
      );

      final fetched = await ds.fetchSingle('a1');
      expect(fetched.points.length, 1, reason: 'NaN point must be dropped');
      expect(fetched.points.single.latitude, 48.0);
    });

    test(
      'fetchSummaries returns stored aggregates computed at store()',
      () async {
        final ds = ActivityLocalDataSource();
        final t = DateTime.utc(2026, 1, 1, 12);
        await ds.store(
          ActivityModel(
            id: 's1',
            name: 'Track',
            description: '',
            createdAt: t,
            startedAt: t,
            stoppedAt: t.add(const Duration(seconds: 10)),
            points: [
              ActivityPointModel(
                latitude: 0,
                longitude: 0,
                elevation: 0,
                time: t,
                status: ActivityPointsStatusColumn.active,
              ),
              ActivityPointModel(
                latitude: 0,
                longitude: 0.001, // ~111 m east at the equator
                elevation: 0,
                time: t.add(const Duration(seconds: 10)),
                status: ActivityPointsStatusColumn.active,
              ),
            ],
          ),
        );

        final summaries = await ds.fetchSummaries();
        expect(summaries.length, 1);
        expect(summaries.single.activeDistanceMeters, closeTo(111.32, 1));
        expect(summaries.single.activeDuration, const Duration(seconds: 10));
      },
    );

    test(
      'in-progress activity (no stoppedAt) shows live stats, unpersisted',
      () async {
        final ds = ActivityLocalDataSource();
        final t = DateTime.utc(2026, 1, 1, 12);
        // Mid-recording: points exist but the activity hasn't been ceased.
        await ds.store(
          ActivityModel(
            id: 'live',
            name: 'Track',
            description: '',
            createdAt: t,
            startedAt: t,
            stoppedAt: null,
            points: [
              ActivityPointModel(
                latitude: 0,
                longitude: 0,
                elevation: 0,
                time: t,
                status: ActivityPointsStatusColumn.active,
              ),
              ActivityPointModel(
                latitude: 0,
                longitude: 0.001,
                elevation: 0,
                time: t.add(const Duration(seconds: 10)),
                status: ActivityPointsStatusColumn.active,
              ),
            ],
          ),
        );

        // The list shows live-computed distance, not 0.
        final summaries = await ds.fetchSummaries();
        expect(summaries.single.activeDistanceMeters, closeTo(111.32, 1));

        // ...and the row keeps the -1 sentinel (not persisted) so it recomputes
        // again next time until the activity is ceased.
        final row = await (db.select(
          db.activities,
        )..where((a) => a.id.equals('live'))).getSingle();
        expect(row.distanceMeters, -1);
        expect(row.activeDurationMs, -1);
      },
    );

    test('cease() persists aggregates and stamps stoppedAt', () async {
      final ds = ActivityLocalDataSource();
      final t = DateTime.utc(2026, 1, 1, 12);
      await ds.store(
        ActivityModel(
          id: 'c1',
          name: 'Track',
          description: '',
          createdAt: t,
          startedAt: t,
          stoppedAt: null, // in progress
          points: [
            ActivityPointModel(
              latitude: 0,
              longitude: 0,
              elevation: 0,
              time: t,
              status: ActivityPointsStatusColumn.active,
            ),
            ActivityPointModel(
              latitude: 0,
              longitude: 0.001,
              elevation: 0,
              time: t.add(const Duration(seconds: 10)),
              status: ActivityPointsStatusColumn.active,
            ),
          ],
        ),
      );

      await ds.cease('c1');

      final row = await (db.select(
        db.activities,
      )..where((a) => a.id.equals('c1'))).getSingle();
      expect(row.stoppedAt, isNotNull);
      // Aggregates are now persisted (no longer the -1 sentinel).
      expect(row.distanceMeters, closeTo(111.32, 1));
      expect(row.activeDurationMs, const Duration(seconds: 10).inMilliseconds);
    });

    test('signalLost boundary points survive a DB round-trip (regression: '
        'SQLite truncates DateTime to whole seconds, so the ±1µs boundary '
        'pair ties exactly with its anchor point once reloaded — this only '
        'segments correctly if the read is ordered `id ASC` and the entity '
        'sort is STABLE, breaking the tie by that insertion order)', () async {
      final ds = ActivityLocalDataSource();
      final t = DateTime.utc(2026, 1, 1, 12);
      // Mirrors ScoreActivityUseCase's gapFrom bracketing: an active run,
      // a signalLost pair duplicating the points either side of a 600 s
      // gap (offsets truncated away by SQLite, deliberately NOT set to
      // distinct seconds here — the whole point is that they tie), then
      // the active run resumes.
      await ds.store(
        ActivityModel(
          id: 'gap1',
          name: 'Track',
          description: '',
          createdAt: t,
          startedAt: t,
          stoppedAt: null,
          points: [
            ActivityPointModel(
              latitude: 0,
              longitude: 0,
              elevation: 0,
              time: t,
              status: ActivityPointsStatusColumn.active,
            ),
            ActivityPointModel(
              latitude: 0,
              longitude: 0.001,
              elevation: 0,
              time: t.add(const Duration(seconds: 10)),
              status: ActivityPointsStatusColumn.active,
            ),
            // signalLost boundary #1: duplicate of the point above.
            ActivityPointModel(
              latitude: 0,
              longitude: 0.001,
              elevation: 0,
              time: t.add(const Duration(seconds: 10)),
              status: ActivityPointsStatusColumn.signalLost,
            ),
            // signalLost boundary #2: duplicate of the point below.
            ActivityPointModel(
              latitude: 0,
              longitude: 0.011,
              elevation: 0,
              time: t.add(const Duration(seconds: 610)),
              status: ActivityPointsStatusColumn.signalLost,
            ),
            ActivityPointModel(
              latitude: 0,
              longitude: 0.011,
              elevation: 0,
              time: t.add(const Duration(seconds: 610)),
              status: ActivityPointsStatusColumn.active,
            ),
            ActivityPointModel(
              latitude: 0,
              longitude: 0.012,
              elevation: 0,
              time: t.add(const Duration(seconds: 620)),
              status: ActivityPointsStatusColumn.active,
            ),
          ],
        ),
      );

      final fetched = ActivityModel.toEntity(await ds.fetchSingle('gap1'));
      expect(fetched.segments.length, 3);
      expect(fetched.signalLostSegments.length, 1);
      // The 600 s gap must be excluded from active duration, not
      // silently folded back in by a misordered segment.
      expect(fetched.activeDuration, const Duration(seconds: 20));
      expect(fetched.signalLostDuration, const Duration(seconds: 600));

      // cease()'s persisted aggregate must agree with the live
      // recomputation above — this is exactly the stored-vs-live
      // divergence a misordered segment would introduce.
      await ds.cease('gap1');
      final row = await (db.select(
        db.activities,
      )..where((a) => a.id.equals('gap1'))).getSingle();
      expect(row.activeDurationMs, const Duration(seconds: 20).inMilliseconds);
    });

    test('score() drops a late fix for an already-ceased activity', () async {
      final ds = ActivityLocalDataSource();
      final t = DateTime.utc(2026, 1, 1, 12);
      await ds.store(
        ActivityModel(
          id: 's1',
          name: 'Track',
          description: '',
          createdAt: t,
          startedAt: t,
          stoppedAt: null,
          points: [
            ActivityPointModel(
              latitude: 0,
              longitude: 0,
              elevation: 0,
              time: t,
              status: ActivityPointsStatusColumn.active,
            ),
          ],
        ),
      );

      await ds.cease('s1');

      // A GPS fix that was already queued when the user tapped Stop: it must be
      // dropped, not landed past stoppedAt where it would desync the stored
      // aggregates from the points actually in the DB.
      await ds.score('s1', [
        ActivityPointModel(
          latitude: 0,
          longitude: 0.001,
          elevation: 0,
          time: t.add(const Duration(seconds: 10)),
          status: ActivityPointsStatusColumn.active,
        ),
      ]);

      final single = await ds.fetchSingle('s1');
      expect(single.points.length, 1);
    });

    test(
      'fetchOngoing returns the newest un-ceased activity with its points',
      () async {
        final ds = ActivityLocalDataSource();
        final t = DateTime.utc(2026, 1, 1, 12);
        // The live run must have a *recent* last fix to be resumable: an ongoing
        // row whose newest fix is older than the stale window is treated as an
        // abandoned/crashed recording and auto-ceased instead. Anchor it to now.
        final now = DateTime.now().toUtc();

        // An older ceased run — must be ignored.
        await ds.store(
          ActivityModel(
            id: 'ceased',
            name: 'Track',
            description: '',
            createdAt: t,
            startedAt: t,
            stoppedAt: t.add(const Duration(minutes: 30)),
            points: const [],
          ),
        );
        // The run the user is mid-recording when the OS kills the app.
        await ds.store(
          ActivityModel(
            id: 'live',
            name: 'Track',
            description: '',
            createdAt: now.subtract(const Duration(minutes: 5)),
            startedAt: now.subtract(const Duration(minutes: 5)),
            stoppedAt: null,
            points: [
              ActivityPointModel(
                latitude: 0,
                longitude: 0,
                elevation: 0,
                time: now.subtract(const Duration(minutes: 5)),
                status: ActivityPointsStatusColumn.active,
              ),
              ActivityPointModel(
                latitude: 0,
                longitude: 0.001,
                elevation: 0,
                time: now.subtract(const Duration(minutes: 4, seconds: 50)),
                status: ActivityPointsStatusColumn.active,
              ),
            ],
          ),
        );

        final ongoing = await ds.fetchOngoing();
        expect(ongoing, isNotNull);
        expect(ongoing!.id, 'live');
        expect(ongoing.stoppedAt, isNull);
        // Points written before the kill are restored for the resumed run.
        expect(ongoing.points.length, 2);
      },
    );

    test(
      'fetchOngoing auto-ceases a stale ongoing run and returns null',
      () async {
        final ds = ActivityLocalDataSource();
        // Last fix well beyond the 12h stale window: an abandoned/crashed
        // recording, not something to resume as a bogus multi-day live run.
        final old = DateTime.now().toUtc().subtract(const Duration(days: 2));
        await ds.store(
          ActivityModel(
            id: 'stale',
            name: 'Track',
            description: '',
            createdAt: old,
            startedAt: old,
            stoppedAt: null,
            points: [
              ActivityPointModel(
                latitude: 0,
                longitude: 0,
                elevation: 0,
                time: old,
                status: ActivityPointsStatusColumn.active,
              ),
            ],
          ),
        );

        expect(await ds.fetchOngoing(), isNull);
        // The stale run is finalised, not left dangling as "in progress".
        final single = await ds.fetchSingle('stale');
        expect(single.stoppedAt, isNotNull);
      },
    );

    test(
      'fetchOngoing auto-ceases older orphans, resumes only the newest',
      () async {
        final ds = ActivityLocalDataSource();
        final now = DateTime.now().toUtc();

        // An older orphan (never ceased) left by a prior kill.
        await ds.store(
          ActivityModel(
            id: 'orphan',
            name: 'Track',
            description: '',
            createdAt: now.subtract(const Duration(hours: 2)),
            startedAt: now.subtract(const Duration(hours: 2)),
            stoppedAt: null,
            points: [
              ActivityPointModel(
                latitude: 0,
                longitude: 0,
                elevation: 0,
                time: now.subtract(const Duration(hours: 2)),
                status: ActivityPointsStatusColumn.active,
              ),
            ],
          ),
        );
        // The newest ongoing run — the resume candidate.
        await ds.store(
          ActivityModel(
            id: 'newest',
            name: 'Track',
            description: '',
            createdAt: now.subtract(const Duration(minutes: 2)),
            startedAt: now.subtract(const Duration(minutes: 2)),
            stoppedAt: null,
            points: [
              ActivityPointModel(
                latitude: 0,
                longitude: 0,
                elevation: 0,
                time: now.subtract(const Duration(minutes: 2)),
                status: ActivityPointsStatusColumn.active,
              ),
            ],
          ),
        );

        final ongoing = await ds.fetchOngoing();
        expect(ongoing, isNotNull);
        expect(ongoing!.id, 'newest');
        // The older orphan is finalised so it stops being "in progress" forever.
        final orphan = await ds.fetchSingle('orphan');
        expect(orphan.stoppedAt, isNotNull);
      },
    );

    test('fetchOngoing returns null when every activity is ceased', () async {
      final ds = ActivityLocalDataSource();
      final t = DateTime.utc(2026, 1, 1, 12);
      await ds.store(
        ActivityModel(
          id: 'done',
          name: 'Track',
          description: '',
          createdAt: t,
          startedAt: t,
          stoppedAt: t.add(const Duration(minutes: 5)),
          points: const [],
        ),
      );

      expect(await ds.fetchOngoing(), isNull);
    });

    test('the v9 foreign key cascades: deleting an activity row directly (not '
        'through delete()) no longer leaves orphan points behind', () async {
      final ds = ActivityLocalDataSource();
      final t = DateTime.utc(2026, 1, 1, 12);
      await ds.store(
        ActivityModel(
          id: 'cascade1',
          name: 'Track',
          description: '',
          createdAt: t,
          startedAt: t,
          stoppedAt: t,
          points: [
            ActivityPointModel(
              latitude: 48,
              longitude: 2,
              elevation: 0,
              time: t,
              status: ActivityPointsStatusColumn.active,
            ),
          ],
        ),
      );
      expect(await db.select(db.activityPoints).get(), isNotEmpty);

      // Bypass delete()'s transaction entirely — before v9 the FK was inert
      // metadata and this left an orphan point row pointing at nothing.
      await (db.delete(
        db.activities,
      )..where((t) => t.id.equals('cascade1'))).go();

      expect(await db.select(db.activityPoints).get(), isEmpty);
    });

    test('fetchSummaries paginates', () async {
      final ds = ActivityLocalDataSource();
      final base = DateTime.utc(2026, 1, 1, 12);
      for (var i = 0; i < 5; i++) {
        await ds.store(
          ActivityModel(
            id: 'p$i',
            name: 'Track',
            description: '',
            createdAt: base.add(Duration(days: i)),
            startedAt: base.add(Duration(days: i)),
            stoppedAt: base.add(Duration(days: i, minutes: 10)),
            points: const [],
          ),
        );
      }

      expect((await ds.fetchSummaries()).length, 5, reason: 'unbounded');
      expect((await ds.fetchSummaries(limit: 2)).length, 2);

      // Newest first, so offset walks backwards in time.
      final page1 = await ds.fetchSummaries(limit: 2);
      final page2 = await ds.fetchSummaries(limit: 2, offset: 2);
      expect(page1.map((s) => s.id), ['p4', 'p3']);
      expect(page2.map((s) => s.id), ['p2', 'p1']);
    });

    test('delete removes the activity and its points', () async {
      final ds = ActivityLocalDataSource();
      final t = DateTime.utc(2026, 1, 1, 12);
      await ds.store(
        ActivityModel(
          id: 'a2',
          name: 'Track',
          description: '',
          createdAt: t,
          startedAt: t,
          stoppedAt: t,
          points: [
            ActivityPointModel(
              latitude: 48,
              longitude: 2,
              elevation: 0,
              time: t,
              status: ActivityPointsStatusColumn.active,
            ),
          ],
        ),
      );
      await ds.delete('a2');

      final remainingPoints = await db.select(db.activityPoints).get();
      expect(remainingPoints, isEmpty);
      final remainingActivities = await db.select(db.activities).get();
      expect(remainingActivities, isEmpty);
    });
  });
}
