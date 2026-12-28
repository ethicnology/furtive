import 'dart:async';
import 'package:diagnostics/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:platform_services/platform_services.dart';
import 'package:furtive/app/global.dart';
import 'package:furtive/app/legacy_preferences.dart';
import 'package:furtive/app/locale_cubit.dart';
import 'package:furtive/app/lock_screen_controller.dart';
import 'package:furtive/app/lock_screen_navigation.dart';
import 'package:furtive/features/map/bloc/map_bloc.dart';
import 'package:furtive/features/offline_maps/map_storage.dart';
import 'package:furtive/features/offline_maps/offline_maps_cubit.dart';
import 'package:furtive/features/activities/bloc/activities_bloc.dart';
import 'package:furtive/features/permissions/bloc/permissions_bloc.dart';
import 'package:furtive/app/startup_gate.dart';
import 'package:furtive/app/recording_bloc.dart';
import 'package:furtive/features/share/live_share_cubit.dart';
import 'package:furtive/l10n/app_localizations.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:path_provider/path_provider.dart';
import 'package:preferences/preferences.dart';
import 'package:ui_kit/ui_kit.dart';
import 'app/locator.dart';

void main() {
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      // Load intl date-format symbols for every locale we ship. Without this,
      // DateFormat.yMd('zh').format(...) throws LocaleDataException for any
      // non-en locale.
      await initializeDateFormatting();
      await Global.init();

      final appDir = await getApplicationDocumentsDirectory();
      logs = MyLogs.init(directory: appDir, context: Global.diagnosticContext);
      await logs.ensureLogsExist();

      // On iOS, excluding Documents and Library/Application Support covers
      // app.sqlite, preferences.sqlite, future SQLite journals and sidecars,
      // logs.tsv, offline_areas.json and mbgl-offline.db without migrating
      // existing files or waiting for new ones to appear.
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final paths = [appDir.path];
        try {
          final supportDir = await getApplicationSupportDirectory();
          await supportDir.create(recursive: true);
          paths.add(supportDir.path);
        } catch (e, st) {
          logs.warning(
            'Failed to prepare Application Support for backup exclusion',
            error: e,
            trace: st,
          );
        }
        // Still exclude Documents if Application Support could not be prepared.
        unawaited(BackupExclusionFacade().excludeFromBackup(paths));
      }

      // Diagnostic-only: log why the previous process instance disappeared
      // (see docs/AUDIT-2026-07.md §1.2 [P2-e]). Cannot recover a lost recording,
      // but turns "my run died for no reason" reports into something
      // diagnosable — a genuine OS/OEM kill (LOW_MEMORY, SIGNALED, FREEZER,
      // ANR) is persisted as a WARNING; anything else (user-initiated exit,
      // clean shutdown) is left as routine INFO, unrecorded on disk.
      // What the platform answers about location, through the legacy API
      // geolocator asks and the modern one that replaced it. Logged on every
      // launch rather than only on failure: when a device insists location is
      // off while the user sees the toggle on, this line is the difference
      // between a diagnosis and a guess.
      unawaited(
        LocationProviderDiagnostics.describe().then(
          (state) => logs.config('Location providers: $state'),
        ),
      );

      // Tiles fetched while simply using the map are evictable, and the
      // renderer's own default budget is small enough that a route looked at
      // often does not survive. Raising it is what lets a habitual run draw
      // without a signal, without anyone having downloaded anything.
      unawaited(applyAmbientCacheBudget());

      unawaited(
        ProcessExitFacade().lastExitReason().then((exit) {
          if (exit == null) return;
          if (exit.isUnexpectedKill) {
            logs.warning('Previous process exit: $exit');
          } else {
            logs.info('Previous process exit: $exit');
          }
        }),
      );

      // Best-effort: purge any share-card PNG / GPX export left over from a
      // previous session so a one-off sharer doesn't keep a location-bearing
      // temp file sitting around indefinitely (each call site also purges
      // its own leftovers, but only on its NEXT invocation — see
      // FileSystemFacade.purgeStaleTempFiles).
      unawaited(FileSystemFacade.purgeStaleTempFiles());

      // Register DB + blocs. LocaleCubit is registered separately below
      // because its initial state requires a DB read first.
      Locator.setup();

      // One-time handover: until 1.4 the settings lived in the recording
      // database, beside every GPS fix. They have their own store now, and
      // this is the only place that knows both.
      //
      // Offered, not forced: adoptIfEmpty refuses once anything has been
      // stored, so a second launch — or a user who has since changed a
      // setting — cannot be overwritten by a stale row. Failure is
      // survivable rather than silent: the new store falls back to its
      // defaults, so the worst case is the onboarding wizard showing again,
      // not a lost recording.
      try {
        final carried = await const LegacyPreferences().read();
        if (carried != null &&
            await PreferencesRepository().adoptIfEmpty(carried)) {
          logs.config('Preferences carried over from the recording database');
        }
      } catch (e, st) {
        logs.severe('Preferences handover failed', error: e, trace: st);
      }

      // Read the stored locale override so LocaleCubit is correct on frame 1.
      // On first launch the row doesn't exist yet (beforeOpen runs lazily on
      // first query), so fetch() may throw — fall back to system locale.
      Locale? storedLocale;
      try {
        final prefs = await PreferencesRepository().fetch();
        if (prefs.uiLocale != null) {
          storedLocale = parseLocaleTag(prefs.uiLocale!);
        }
      } catch (e, st) {
        logs.warning('Failed to read locale preference', error: e, trace: st);
      }
      getIt.registerSingleton<LocaleCubit>(LocaleCubit(storedLocale));

      // Watch the persisted preference after the handover, before the UI can
      // start or resume a recording.
      final lockScreen = LockScreenNavigation(getIt<LockScreenController>());

      FlutterError.onError = (FlutterErrorDetails details) {
        logs.severe(
          'Flutter error',
          error: details.exception,
          trace: details.stack,
        );
      };

      runApp(MyApp(lockScreen: lockScreen));
    },
    (error, stack) {
      // logs is assigned partway through startup; if something before that
      // throws, calling logs here would raise LateInitializationError and mask
      // the real error. Fall back to debugPrint.
      try {
        logs.severe(error.toString(), error: error, trace: stack);
      } catch (_) {
        debugPrint('Unhandled startup error: $error\n$stack');
      }
    },
  );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key, required this.lockScreen});

  final LockScreenNavigation lockScreen;

  @override
  Widget build(BuildContext context) {
    return MultiBlocProvider(
      providers: [
        // .value because the locator owns the bloc lifetimes — BlocProvider
        // must not close them on widget disposal.
        BlocProvider<LocaleCubit>.value(value: getIt<LocaleCubit>()),
        BlocProvider<RecordingBloc>.value(value: getIt<RecordingBloc>()),
        BlocProvider<LiveShareCubit>.value(value: getIt<LiveShareCubit>()),
        BlocProvider<MapBloc>.value(value: getIt<MapBloc>()),
        BlocProvider<OfflineMapsCubit>.value(value: getIt<OfflineMapsCubit>()),
        BlocProvider<ActivitiesBloc>.value(value: getIt<ActivitiesBloc>()),
        BlocProvider<PermissionsBloc>.value(value: getIt<PermissionsBloc>()),
      ],
      child: BlocBuilder<LocaleCubit, Locale?>(
        builder: (context, locale) => MaterialApp(
          // onGenerateTitle ensures the title in the OS task switcher is
          // localised every time the locale changes.
          onGenerateTitle: (context) => AppLocalizations.of(context).appTitle,
          theme: appTheme,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: locale,
          navigatorObservers: [lockScreen],
          scaffoldMessengerKey: lockScreen.messengerKey,
          home: StartupGate(lockScreen: lockScreen),
        ),
      ),
    );
  }
}
