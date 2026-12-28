import 'dart:async';

import 'package:activity_profile/activity_profile.dart';
import 'package:diagnostics/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:activities/activities.dart';
import 'package:activities/testing.dart';
import 'package:furtive/views/map_camera.dart';
import 'package:furtive/app/bottom_navigation_widget.dart';
import 'package:furtive/app/global.dart';
import 'package:furtive/app/lock_screen_controller.dart';
import 'package:furtive/app/lock_screen_navigation.dart';
import 'package:furtive/app/startup_gate.dart';
import 'package:furtive/features/share/live_share_control.dart';
import 'package:map_view/map_view.dart';
import 'package:furtive/features/map/widgets/hold_to_confirm_button.dart';
import 'package:furtive/features/activities/bloc/activities_bloc.dart';
import 'package:furtive/features/activities/bloc/activities_event.dart';
import 'package:furtive/features/activities/bloc/activities_state.dart';
import 'package:furtive/features/activities/pages/activities_list_page.dart';
import 'package:furtive/features/activities/pages/activity_detail_page.dart';
import 'package:furtive/features/activities/import_activity_from_gpx_use_case.dart';
import 'package:furtive/features/map/bloc/map_bloc.dart';
import 'package:furtive/features/map/bloc/map_event.dart';
import 'package:furtive/features/map/bloc/map_state.dart';
import 'package:furtive/features/map/pages/map_page.dart';
import 'package:furtive/app/recording_bloc.dart';
import 'package:furtive/app/recording_event.dart';
import 'package:recording_session/recording_session.dart';
import 'package:preferences/preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:furtive/features/permissions/bloc/permissions_bloc.dart';
import 'package:furtive/features/permissions/bloc/permissions_event.dart';
import 'package:furtive/features/permissions/permission_entity.dart';
import 'package:furtive/features/permissions/permission_repository.dart';
import 'package:furtive/features/permissions/pages/permissions_page.dart';
import 'package:furtive/features/share/live_share_cubit.dart';
import 'package:furtive/features/settings/settings_page.dart';
import 'package:share_plus_platform_interface/share_plus_platform_interface.dart';
import 'package:furtive/l10n/app_localizations.dart';
import 'package:geo/geo.dart';
import 'package:location/location.dart';
import 'package:location/testing.dart';
import 'package:wall_clock/wall_clock.dart';

import 'support/fakes.dart';

class _Map extends Cubit<MapState> implements MapBloc {
  _Map(super.initialState);
  final events = <MapEvent>[];
  void update(MapState value) => emit(value);
  @override
  void add(MapEvent event) => events.add(event);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Recording extends Cubit<RecordingState> implements RecordingBloc {
  _Recording() : super(const RecordingState());
  final events = <RecordingEvent>[];
  void update(RecordingState value) => emit(value);
  @override
  void add(RecordingEvent event) => events.add(event);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _WatchRecording implements RecordingSession {
  _WatchRecording(this.recording);
  final _Recording recording;

  @override
  RecordingState get state => recording.state;
  @override
  Stream<RecordingState> watch() => recording.stream;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OptedIn extends PreferencesRepository {
  _OptedIn() : super.inMemory();

  @override
  Stream<PreferencesEntity> watch() => Stream.value(
    PreferencesEntity(
      mapTheme: MapThemeEntity.dark,
      hasCompletedOnboarding: true,
    ),
  );
}

class _RecoveryPreferences extends _OptedIn {
  bool fail = false;

  @override
  Future<PreferencesEntity> fetch() async {
    if (fail) throw StateError('Preferences are unavailable');
    return PreferencesEntity(
      mapTheme: MapThemeEntity.dark,
      hasCompletedOnboarding: true,
    );
  }
}

class _RecoveryPermissions extends PermissionRepository {
  bool granted = false;

  @override
  Future<List<PermissionEntity>> getPermissions() async => [
    PermissionEntity(
      name: 'Location',
      description: '',
      permission: Permission.locationWhenInUse,
      isGranted: granted,
      isPermanentlyDenied: false,
      isOptional: false,
    ),
  ];
}

class _Activities extends Cubit<ActivitiesState> implements ActivitiesBloc {
  _Activities() : super(const ActivitiesState());
  final events = <ActivitiesEvent>[];
  @override
  void add(ActivitiesEvent event) => events.add(event);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Sharing extends Cubit<LiveShareState> implements LiveShareCubit {
  _Sharing() : super(const LiveShareState());
  var stopped = 0;
  var cleared = 0;
  final starts = <String?>[];
  void update(LiveShareState value) => emit(value);
  @override
  bool get isConfigured => true;
  @override
  Future<String?> start({String? password}) async {
    starts.add(password);
    const link = 'https://viewer.example/share/#v1.explicit';
    emit(const LiveShareState(status: LiveShareStatus.active, link: link));
    return link;
  }

  @override
  Future<void> stop() async {
    stopped++;
    emit(const LiveShareState());
  }

  @override
  void clearError() => cleared++;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Stands in for the OS share sheet, which a widget test has none of.
///
/// Extends the platform class rather than mocking a channel because
/// `SharePlus.instance` reads `SharePlatform.instance` once, and the token
/// check refuses anything that is not a real subclass.
class _FakeSharePlatform extends SharePlatform {
  /// Mutable, and installed once: `SharePlus.instance` is a static final that
  /// reads `SharePlatform.instance` the first time anything shares, so a
  /// second instance assigned later would never be reached.
  ShareResultStatus status = ShareResultStatus.success;
  var calls = 0;

  @override
  Future<ShareResult> share(ShareParams params) async {
    calls++;
    return ShareResult('test', status);
  }
}

class _Renderer implements MapView {
  final moves = <(PositionEntity, double)>[];
  var builds = 0;
  var disposed = false;
  PositionEntity? centre;
  MapTrack? track;
  late VoidCallback gesture;
  @override
  String get name => 'test';
  @override
  double? get currentZoom => 12;
  @override
  void moveTo(PositionEntity centre, double zoom) => moves.add((centre, zoom));
  @override
  Future<void> dispose() async {
    disposed = true;
  }

  @override
  Widget build({
    required String? styleUrl,
    required MapTrack? track,
    required PositionEntity? initialCentre,
    required double initialZoom,
    required double maxZoom,
    required bool showUserLocation,
    required VoidCallback onUserGesture,
    bool controlsOnLeft = false,
    bool fitTrackBounds = false,
    PositionEntity? userPosition,
    double? deviceHeading,
    VoidCallback? onStyleLoaded,
  }) {
    builds++;
    centre = initialCentre;
    this.track = track;
    gesture = onUserGesture;
    return const SizedBox.expand(key: ValueKey('map-surface'));
  }
}

void main() {
  late _Map map;
  late _Recording recording;
  late _Activities activities;
  late _Sharing sharing;
  late _Renderer renderer;
  final position = PositionEntity(latitude: 45, longitude: -72, elevation: 100);
  final started = DateTime.utc(2026, 9, 4);
  ActivityEntity activity({bool points = false}) => ActivityEntity(
    id: 'run',
    name: 'Morning run',
    description: '',
    createdAt: started,
    startedAt: started,
    stoppedAt: null,
    points: points
        ? [
            ActivityPointEntity(
              position: position,
              time: started,
              status: ActivityPointStatusEntity.active,
            ),
          ]
        : [],
  );

  final sheet = _FakeSharePlatform();
  setUpAll(() => SharePlatform.instance = sheet);
  setUp(() {
    sheet.calls = 0;
    map = _Map(MapState(styleUrl: 'test-style', userLocation: position));
    recording = _Recording();
    activities = _Activities();
    sharing = _Sharing();
    renderer = _Renderer();
  });
  tearDown(() async {
    await map.close();
    await recording.close();
    await activities.close();
    await sharing.close();
  });

  /// What the page reported when the recording it was showing ended.
  final ceased = <({ActivityEntity activity, bool mapWasVisible})>[];
  setUp(ceased.clear);

  Future<void> mount(
    WidgetTester tester, {
    ValueNotifier<int>? tab,
    Locale locale = const Locale('en'),
  }) async {
    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider<MapBloc>.value(value: map),
          BlocProvider<RecordingBloc>.value(value: recording),
          BlocProvider<ActivitiesBloc>.value(value: activities),
          BlocProvider<LiveShareCubit>.value(value: sharing),
        ],
        child: MaterialApp(
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: MapPage(
            mapView: renderer,
            selectedTab: tab,
            // The control is the share feature's; the page is where it is
            // shown, which is why these tests still reach it from here.
            shareControlBuilder: LiveShareControl.maybe,
            onRecordingCeased: (activity, {required mapWasVisible}) =>
                ceased.add((activity: activity, mapWasVisible: mapWasVisible)),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  for (final failsOnce in [false, true]) {
    testWidgets(
      failsOnce
          ? 'permission recovery reports a preferences read failure and can retry'
          : 'permission recovery Continue reaches the home shell',
      (tester) async {
        final prefs = _RecoveryPreferences();
        final permissionSource = _RecoveryPermissions();
        final permissions = PermissionsBloc(permissions: permissionSource);
        final controller = LockScreenController(
          recording: _WatchRecording(recording),
          preferences: prefs,
        );
        final lockScreen = LockScreenNavigation(controller);
        addTearDown(() async {
          lockScreen.dispose();
          await controller.dispose();
          await permissions.close();
          await prefs.close();
        });
        // No native map view is needed for the destination shell assertion.
        map.update(const MapState(loadingStatus: LoadingStatus.loadingMap));
        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<PermissionsBloc>.value(value: permissions),
              BlocProvider<MapBloc>.value(value: map),
              BlocProvider<RecordingBloc>.value(value: recording),
              BlocProvider<ActivitiesBloc>.value(value: activities),
              BlocProvider<LiveShareCubit>.value(value: sharing),
            ],
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: StartupGate(lockScreen: lockScreen, preferences: prefs),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(PermissionsPage), findsOneWidget);
        expect(find.byType(StartupGate), findsNothing);
        permissionSource.granted = true;
        permissions.add(const LoadPermissions());
        await tester.pumpAndSettle();

        prefs.fail = failsOnce;
        await tester.tap(find.text('Continue'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        if (failsOnce) {
          expect(
            find.textContaining('Preferences are unavailable'),
            findsOneWidget,
          );
          expect(find.byType(PermissionsPage), findsOneWidget);
          prefs.fail = false;
          await tester.tap(find.text('Continue'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
        }
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump();
        expect(find.byType(BottomNavigationWidget), findsOneWidget);
        expect(find.byType(PermissionsPage), findsNothing);
      },
    );
  }

  testWidgets(
    'initialization waits for configuration then shows a tileless map',
    (tester) async {
      map.update(const MapState(loadingStatus: LoadingStatus.loadingMap));
      await mount(tester);
      expect(map.events.whereType<InitMap>(), hasLength(1));
      expect(find.text('Loading map…'), findsOneWidget);
      expect(find.byKey(const ValueKey('map-surface')), findsNothing);
      map.update(const MapState());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('map-surface')), findsOneWidget);
      expect(find.text('Waiting for GPS'), findsOneWidget);
      expect(renderer.centre, isNull);
      await tester.pumpWidget(const SizedBox());
      expect(renderer.disposed, isTrue);
    },
  );

  testWidgets(
    'Follow centres on the accepted fix and gestures cancel following',
    (tester) async {
      await mount(tester);
      await tester.tap(find.text('Follow'));
      expect(renderer.moves.single, (position, MapCamera.maxZoom));
      expect(map.events.last, isA<ToggleFollowUser>());
      map.update(map.state.copyWith(isFollowingUser: true));
      await tester.pumpAndSettle();
      expect(find.text('Following'), findsOneWidget);
      renderer.gesture();
      expect(map.events.last, isA<StopFollowingUser>());
      final next = PositionEntity(
        latitude: 45.001,
        longitude: -72,
        elevation: 100,
      );
      map.update(map.state.copyWith(userLocation: next));
      await tester.pump();
      expect(renderer.moves.last, (next, 12));
    },
  );

  testWidgets(
    'activity picker dispatches the selected type and Start uses current selection',
    (tester) async {
      await mount(tester);
      await tester.tap(find.text('Walk'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Run'));
      await tester.pumpAndSettle();
      expect(
        (map.events.last as SelectActivityType).activityType,
        ActivityTypeEntity.run,
      );
      map.update(
        map.state.copyWith(selectedActivityType: ActivityTypeEntity.run),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start'));
      expect(
        (recording.events.last as StartRecording).activityType,
        ActivityTypeEntity.run,
      );
    },
  );

  testWidgets(
    'recording actions toggle pause and require a sustained hold to stop',
    (tester) async {
      recording.update(RecordingState(activity: activity()));
      await mount(tester);
      await tester.tap(find.text('Pause'));
      expect(recording.events.last, isA<PauseRecording>());
      recording.update(recording.state.copyWith(isPaused: true));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Resume'));
      expect(recording.events.whereType<PauseRecording>(), hasLength(2));
      final hold = find.byType(HoldToConfirmButton);
      await tester.tap(hold);
      await tester.pump();
      expect(recording.events.whereType<StopRecording>(), isEmpty);
      final gesture = await tester.startGesture(tester.getCenter(hold));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(recording.events.whereType<StopRecording>(), hasLength(1));
    },
  );

  testWidgets(
    'elapsed ticks do not rebuild the map and first recorded point centres it',
    (tester) async {
      recording.update(RecordingState(activity: activity()));
      await mount(tester);
      final builds = renderer.builds;
      recording.update(
        recording.state.copyWith(elapsedTime: const Duration(seconds: 7)),
      );
      await tester.pump();
      expect(renderer.builds, builds);
      recording.update(
        recording.state.copyWith(activity: activity(points: true)),
      );
      await tester.pump();
      expect(renderer.track!.positions, hasLength(1));
      expect(renderer.moves.last, (position, MapCamera.maxZoom));
    },
  );

  testWidgets('recording failure remains visible until explicitly dismissed', (
    tester,
  ) async {
    await mount(tester);
    recording.update(
      const RecordingState(error: AppError('database unavailable')),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('No activity is currently recording.'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 10));
    expect(find.byType(MaterialBanner), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    expect(recording.events.last, isA<ClearRecordingError>());
  });

  testWidgets('map errors and tracking gaps are shown and acknowledged once', (
    tester,
  ) async {
    await mount(tester);
    map.update(
      map.state.copyWith(error: const AppError('Location unavailable')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Location unavailable'), findsOneWidget);
    expect(map.events.last, isA<ClearError>());
    recording.update(const RecordingState(trackingGap: Duration(seconds: 45)));
    await tester.pumpAndSettle();
    expect(recording.events.last, isA<ClearTrackingGap>());
    expect(find.byType(SnackBar), findsOneWidget);
  });

  testWidgets(
    'live share password can be revealed and cancelling does not start sharing',
    (tester) async {
      await mount(tester);
      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        isTrue,
      );
      await tester.enterText(find.byType(TextField), 'test password');
      await tester.tap(find.byTooltip('Show password'));
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        isFalse,
      );
      await tester.tap(find.byTooltip('Hide password'));
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        isTrue,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(sharing.state.isActive, isFalse);
    },
  );

  testWidgets(
    'live share distinguishes preparation, a first connection, a lost one and a live one, and can stop',
    (tester) async {
      await mount(tester);
      sharing.update(const LiveShareState(status: LiveShareStatus.starting));
      await tester.pump();
      await tester.pump();
      final preparing = find.widgetWithText(FloatingActionButton, 'Preparing…');
      expect(tester.widget<FloatingActionButton>(preparing).onPressed, isNull);
      sharing.update(const LiveShareState(status: LiveShareStatus.active));
      await tester.pumpAndSettle();
      // Nothing has answered yet, so there is nothing to reconnect to.
      expect(find.text('Connecting…'), findsOneWidget);
      sharing.update(
        const LiveShareState(
          status: LiveShareStatus.active,
          everConnected: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Reconnecting…'), findsOneWidget);
      sharing.update(
        const LiveShareState(
          status: LiveShareStatus.active,
          connectedRelays: 1,
          everConnected: true,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connected'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(sharing.stopped, 1);
      expect(find.text('Share'), findsOneWidget);
    },
  );

  for (final (locale, status, title) in [
    ('en', 'Connected', 'Share live location'),
    ('fr', 'Connecté', 'Partager la position en direct'),
  ]) {
    testWidgets('the connected button announces live sharing in $locale', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        sharing.update(
          const LiveShareState(
            status: LiveShareStatus.active,
            connectedRelays: 1,
            everConnected: true,
          ),
        );
        await mount(tester, locale: Locale(locale));
        await tester.pumpAndSettle();
        final button = find.widgetWithText(FloatingActionButton, status);
        expect(
          tester.getSemantics(button),
          isSemantics(
            label: '$title\n$status',
            isButton: true,
            hasTapAction: true,
          ),
        );
      } finally {
        semantics.dispose();
      }
    });
  }

  testWidgets('a link handed over before any relay answers says so', (
    tester,
  ) async {
    sheet.status = ShareResultStatus.success;
    await mount(tester);
    sharing.update(
      const LiveShareState(
        status: LiveShareStatus.active,
        link: 'https://viewer.example/share/#v1.test',
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Connecting…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share activity'));
    await tester.pumpAndSettle();

    expect(sheet.calls, 1);
    // The sheet reported a successful send, so nothing here is about the
    // sheet: the link left the device while no relay had it.
    expect(
      find.text(
        'Nothing is published yet — the link stays blank until a relay answers.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('a link handed over while a relay has it only says it is live', (
    tester,
  ) async {
    sheet.status = ShareResultStatus.dismissed;
    await mount(tester);
    sharing.update(
      const LiveShareState(
        status: LiveShareStatus.active,
        link: 'https://viewer.example/share/#v1.test',
        connectedRelays: 1,
        everConnected: true,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Connected'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share activity'));
    await tester.pumpAndSettle();

    expect(find.text('Live sharing is still active.'), findsOneWidget);
    expect(find.textContaining('Nothing is published yet'), findsNothing);
  });

  for (final replaced in [false, true]) {
    testWidgets(
      're-share with ${replaced ? 'a replaced' : 'an expired'} link requires a new explicit choice',
      (tester) async {
        await mount(tester);
        sharing.update(
          const LiveShareState(
            status: LiveShareStatus.active,
            link: 'https://viewer.example/share/#v1.old',
            connectedRelays: 1,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Connected'));
        await tester.pumpAndSettle();
        sharing.update(
          replaced
              ? const LiveShareState(
                  status: LiveShareStatus.active,
                  link: 'https://viewer.example/share/#v1.replacement',
                  connectedRelays: 1,
                )
              : const LiveShareState(),
        );
        await tester.tap(find.text('Share activity'));
        await tester.pumpAndSettle();

        expect(sharing.starts, isEmpty);
        expect(sheet.calls, 0);
        final password = find.widgetWithText(TextField, 'Optional password');
        expect(password, findsOneWidget);
        if (replaced) {
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(sharing.state.link, endsWith('.replacement'));
          return;
        }
        await tester.enterText(password, 'new test password');
        await tester.tap(find.text('Share activity'));
        await tester.pumpAndSettle();
        expect(sharing.starts, ['new test password']);
        expect(sheet.calls, 1);
      },
    );
  }

  testWidgets('the shell refreshes the list and opens the finished recording', (
    tester,
  ) async {
    final pushes = _Pushes();
    // The consequence of a recording ending spans two journeys, so it lives
    // in the shell. Mounted here rather than in a file of its own because the
    // fakes a shell needs are the ones this file already has.
    recording.update(RecordingState(activity: activity()));
    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider<MapBloc>.value(value: map),
          BlocProvider<RecordingBloc>.value(value: recording),
          BlocProvider<ActivitiesBloc>.value(value: activities),
          BlocProvider<LiveShareCubit>.value(value: sharing),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          navigatorObservers: [pushes],
          home: BottomNavigationWidget(mapView: renderer),
        ),
      ),
    );
    // Bounded pumps rather than pumpAndSettle: the shell also mounts the
    // activity list and the settings page, whose own loads never settle in a
    // test that has not faked them.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    recording.update(const RecordingState());
    // Deliver the recording state without rendering the newly pushed route.
    // The detail page owns style validation and has its own tests.
    await tester.idle();

    expect(activities.events.whereType<FetchActivities>(), hasLength(1));
    expect(pushes.routes, hasLength(1));
    expect(find.byType(ActivityDetailPage), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  Future<
    ({
      LockScreenNavigation guard,
      GlobalKey<NavigatorState> navigator,
      List<bool> flags,
      List<bool> prompts,
      List<Completer<bool>> replies,
    })
  >
  mountGuardedShell(
    WidgetTester tester, {
    ActivityEntity? initialActivity,
    ActivitiesBloc? activitiesSource,
  }) async {
    Global.app = PackageInfo(
      appName: 'Furtive',
      packageName: 'com.ethicnology.furtive',
      version: '1.5.0',
      buildNumber: '5',
    );
    const channel = MethodChannel('app.furtive/lock_screen');
    final messenger = tester.binding.defaultBinaryMessenger;
    final flags = <bool>[];
    final prompts = <bool>[];
    final replies = <Completer<bool>>[];
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setShowWhenLocked') {
        flags.add(call.arguments as bool);
        return null;
      }
      expect(call.method, 'unlockForNavigation');
      prompts.add(call.arguments as bool);
      final result = Completer<bool>();
      replies.add(result);
      return result.future;
    });
    final preferences = _OptedIn();
    recording.update(RecordingState(activity: initialActivity ?? activity()));
    final controller = LockScreenController(
      recording: _WatchRecording(recording),
      preferences: preferences,
    );
    final guard = LockScreenNavigation(controller);
    final navigator = GlobalKey<NavigatorState>();
    addTearDown(() async {
      guard.dispose();
      await controller.dispose();
      await preferences.close();
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    });
    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider<MapBloc>.value(value: map),
          BlocProvider<RecordingBloc>.value(value: recording),
          BlocProvider<ActivitiesBloc>.value(
            value: activitiesSource ?? activities,
          ),
          BlocProvider<LiveShareCubit>.value(value: sharing),
        ],
        child: MaterialApp(
          navigatorKey: navigator,
          navigatorObservers: [guard],
          scaffoldMessengerKey: guard.messengerKey,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BottomNavigationWidget(
            mapView: renderer,
            lockScreen: guard,
            stoppedActivityDetailBuilder: (activity) => ActivityDetailPage(
              activity: activity,
              mapView: _Renderer(),
              loadMapStyle: () async => null,
              loadMilestoneInterval: () async => 1,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return (
      guard: guard,
      navigator: navigator,
      flags: flags,
      prompts: prompts,
      replies: replies,
    );
  }

  testWidgets('Undo survives the return to the idle map after holding Stop', (
    tester,
  ) async {
    final db = inMemoryDatabase();
    final clock = FixedClock(started);
    final repo = ActivityRepository(
      local: ActivityLocalDataSource(db: db, clock: clock),
      clock: clock,
    );
    final location = FakeLocationRepository(currentLocation: position);
    final session = RecordingSession(
      activities: repo,
      score: ScoreActivityUseCase(activities: repo, clock: clock),
      ensureBackgroundTracking: EnsureBackgroundTrackingUseCase(
        location: location,
      ),
      clock: clock,
    );
    final activitiesSource = ActivitiesBloc(
      activities: repo,
      importGpx: ImportActivityFromGpxUseCase(activities: repo),
    );
    addTearDown(db.close);
    addTearDown(location.dispose);
    addTearDown(session.close);
    addTearDown(activitiesSource.close);
    await tester.runAsync(() async {
      await session.start();
      await session.score(position);
      clock.advance(const Duration(seconds: 5));
    });
    final id = session.state.activity!.id;
    final shell = await mountGuardedShell(
      tester,
      initialActivity: session.state.activity,
      activitiesSource: activitiesSource,
    );
    await tester.pumpAndSettle();
    expect(shell.flags.last, isTrue);
    final stop = find.byType(HoldToConfirmButton).hitTestable();
    expect(stop, findsOneWidget);
    final gesture = await tester.startGesture(tester.getCenter(stop));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await gesture.up();
    expect(recording.events.whereType<StopRecording>(), hasLength(1));
    // Bridge the widget's command to the real store without mixing the
    // animation's fake clock and Drift's asynchronous stop transaction.
    final saved = (await tester.runAsync(() async {
      await session.stop();
      return repo.fetchSingle(id);
    }))!;
    recording.update(const RecordingState());
    await tester.pumpAndSettle();
    expect(saved.stoppedAt, isNotNull);
    expect(shell.prompts, [false]);
    shell.replies.single.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(ActivityDetailPage), findsOneWidget);
    expect(shell.flags.last, isFalse);

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete activity'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.byType(ActivityDetailPage), findsNothing);
    expect(find.byType(MapPage).hitTestable(), findsOneWidget);
    expect(await tester.runAsync(repo.fetchSummaries), isEmpty);
    final undo = find.widgetWithText(SnackBarAction, 'Undo').hitTestable();
    expect(undo, findsOneWidget, reason: 'the detail just popped onto the map');

    // Android may briefly lose focus without locking when the shade opens.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 5));
    expect(undo, findsOneWidget);
    await tester.tap(undo);
    await tester.pumpAndSettle();
    expect(
      (await tester.runAsync(() => repo.fetchSingle(id)))!.stoppedAt,
      saved.stoppedAt,
    );
    expect(shell.flags.last, isFalse);

    shell.guard.messengerKey.currentState!.showSnackBar(
      const SnackBar(content: Text('Activity history error')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Activity history error'), findsOneWidget);
    // Starting a recording arms the keyguard flag without a route change.
    recording.update(RecordingState(activity: activity()));
    await tester.pumpAndSettle();
    expect(shell.flags.last, isTrue);
    expect(find.text('Activity history error'), findsNothing);
  });

  testWidgets('guarded live share keeps its snackbar and Stop action', (
    tester,
  ) async {
    final shell = await mountGuardedShell(tester);
    sheet.status = ShareResultStatus.dismissed;
    sharing.update(
      const LiveShareState(
        status: LiveShareStatus.active,
        link: 'https://viewer.example/share/#v1.test',
        connectedRelays: 1,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connected'));
    shell.replies.single.complete(true);
    await tester.pumpAndSettle();
    shell.guard.messengerKey.currentState!.showSnackBar(
      const SnackBar(content: Text('Activity history error')),
    );
    await tester.tap(find.text('Share activity'));
    await tester.pumpAndSettle();

    expect(sheet.calls, 1);
    expect(shell.flags.last, isTrue);
    expect(find.text('Activity history error'), findsNothing);
    expect(find.text('Live sharing is still active.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 9));
    await tester.tap(find.widgetWithText(SnackBarAction, 'Stop'));
    expect(sharing.stopped, 1);
  });

  testWidgets('live-share reminder expires without stopping the share', (
    tester,
  ) async {
    final shell = await mountGuardedShell(tester);
    sheet.status = ShareResultStatus.dismissed;
    sharing.update(
      const LiveShareState(
        status: LiveShareStatus.active,
        link: 'https://viewer.example/share/#v1.test',
        connectedRelays: 1,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connected'));
    shell.replies.single.complete(true);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share activity'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SnackBarAction, 'Stop'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SnackBarAction, 'Stop'), findsNothing);
    expect(sharing.stopped, 0);
  });

  testWidgets('activity Undo survives temporary loss of window focus', (
    tester,
  ) async {
    final shell = await mountGuardedShell(tester);
    await tester.tap(find.text('Activities'));
    shell.replies.single.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(ActivitiesListPage).hitTestable(), findsOneWidget);
    expect(shell.flags.last, isFalse);

    var didUndo = false;
    shell.guard.messengerKey.currentState!.showSnackBar(
      SnackBar(
        content: const Text('Deleted'),
        action: SnackBarAction(label: 'Undo', onPressed: () => didUndo = true),
      ),
    );
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(find.widgetWithText(SnackBarAction, 'Undo'), findsOneWidget);
    await tester.tap(find.widgetWithText(SnackBarAction, 'Undo'));
    expect(didUndo, isTrue);
  });

  testWidgets('horizontal pointer scroll waits for authorization at pixel 0', (
    tester,
  ) async {
    final shell = await mountGuardedShell(tester);
    final controller = tester
        .widget<PageView>(find.byType(PageView))
        .controller!;
    tester.binding.handlePointerEvent(
      const PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: Offset(400, 360),
        scrollDelta: Offset(650, 0),
      ),
    );
    expect(controller.position.pixels, 0);
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.position.pixels, 0);
    expect(shell.replies, hasLength(1));
    shell.replies.single.complete(true);
    await tester.pumpAndSettle();
    expect(controller.page, 1);
  });

  testWidgets('tap from the map waits for the unlock result', (tester) async {
    final (:guard, :navigator, :flags, :prompts, :replies) =
        await mountGuardedShell(tester);
    expect(flags, [false, true]);
    await tester.tap(find.text('Activities'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      tester
          .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
          .currentIndex,
      0,
    );
    expect(find.text('Pause').hitTestable(), findsOneWidget);
    expect(find.byType(ActivitiesListPage).hitTestable(), findsNothing);
    expect(prompts, [true]);

    // A missing answer only holds this action, not the recording controls,
    // another tap, or rendering. Cancellation and channel errors also deny.
    await tester.tap(find.text('Pause'));
    expect(recording.events.last, isA<PauseRecording>());
    await tester.tap(find.text('Activities'));
    replies.last.complete(false);
    await tester.pump();
    expect(flags.last, isTrue);
    await tester.tap(find.text('Share'));
    replies.last.completeError(PlatformException(code: 'unavailable'));
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.text('Share'));
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing);
    replies.last.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(flags.last, isFalse);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(flags.last, isTrue);

    await tester.tap(find.text('Activities'));
    final firstTap = replies.last;
    await tester.tap(find.text('Settings'));
    final secondTap = replies.last;
    firstTap.complete(true);
    secondTap.complete(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ActivitiesListPage).hitTestable(), findsOneWidget);
    expect(find.byType(SettingsPage).hitTestable(), findsNothing);
    expect(flags.last, isFalse);
    await tester.tap(find.text('Map'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(flags.last, isTrue);

    final beforeDrag = prompts.length;
    await tester.dragFrom(const Offset(400, 360), const Offset(-320, 0));
    await tester.pumpAndSettle();
    expect(prompts.length, beforeDrag + 1);
    expect(find.text('Pause').hitTestable(), findsOneWidget);
    replies.last.complete(false);

    await tester.tap(find.text('Settings'));
    expect(find.text('Preferences'), findsNothing);
    replies.last.complete(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Preferences').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Map'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(flags.last, isTrue);

    // Routes not started by the shell are still observed, and the flag
    // stays off until the overlay's reverse animation ends.
    final mapContext = tester.element(find.byType(MapPage));
    for (final open in <void Function()>[
      () => navigator.currentState!.push<void>(
        MaterialPageRoute(builder: (_) => const Text('Other route')),
      ),
      () => showModalBottomSheet<void>(
        context: mapContext,
        builder: (_) => const Text('Sheet'),
      ),
    ]) {
      open();
      await tester.pumpAndSettle();
      expect(flags.last, isFalse);
      navigator.currentState!.pop();
      await tester.pump();
      expect(flags.last, isFalse);
      await tester.pumpAndSettle();
      expect(flags.last, isTrue);
    }

    var undo = false;
    final snackbar = guard.messengerKey.currentState!.showSnackBar(
      SnackBar(
        content: const Text('Deleted'),
        action: SnackBarAction(label: 'Undo', onPressed: () => undo = true),
      ),
    );
    guard.messengerKey.currentState!.showSnackBar(
      const SnackBar(content: Text('Queued error')),
    );
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(await snackbar.closed, isNot(SnackBarClosedReason.action));
    expect(undo, isFalse);
    expect(find.text('Deleted'), findsNothing);
    expect(find.text('Queued error'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

    recording.update(const RecordingState());
    await tester.pump();
    expect(prompts.last, isFalse);
    expect(flags.last, isFalse);
    replies.last.complete(false);
    await tester.pump();
    expect(find.byType(ActivityDetailPage), findsNothing);
    expect(
      tester
          .widget<BottomNavigationBar>(find.byType(BottomNavigationBar))
          .currentIndex,
      0,
    );
  });

  testWidgets('stopping reports the finished recording, once', (tester) async {
    // What happens next is the shell's business now. This page's job is to
    // say that the recording it was showing ended, and to answer the one
    // question only it can: whether the user was looking at the map.
    recording.update(RecordingState(activity: activity()));
    await mount(tester);
    recording.update(const RecordingState());
    await tester.pumpAndSettle();

    expect(ceased, hasLength(1));
    expect(ceased.single.mapWasVisible, isTrue);
  });

  testWidgets('stopping from another tab reports it as not visible', (
    tester,
  ) async {
    // The State is kept alive across tab switches, so the route alone cannot
    // answer this: all three PageView children share one ModalRoute.
    final tab = ValueNotifier(1);
    addTearDown(tab.dispose);
    recording.update(RecordingState(activity: activity()));
    await mount(tester, tab: tab);
    recording.update(const RecordingState());
    await tester.pumpAndSettle();

    expect(ceased, hasLength(1));
    expect(ceased.single.mapWasVisible, isFalse);
    expect(find.byType(MapPage), findsOneWidget);
  });
}

/// Records the routes pushed after the first, which is the home route.
class _Pushes extends NavigatorObserver {
  final routes = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previous) {
    if (previous != null) routes.add(route);
  }
}
