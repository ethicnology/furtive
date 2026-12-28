import 'package:bloc_concurrency/bloc_concurrency.dart';
import 'package:diagnostics/diagnostics.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:furtive/features/preferences/bloc/preferences_event.dart';
import 'package:furtive/features/preferences/bloc/preferences_state.dart';
import 'package:preferences/preferences.dart';

class PreferencesBloc extends Bloc<PreferencesEvent, PreferencesState> {
  PreferencesBloc._({
    required PreferencesState initialState,
    PreferencesRepository? preferences,
  }) : _preferences = preferences ?? PreferencesRepository(),
       super(initialState) {
    on<LoadPreferences>(_onLoadPreferences);
    // Writes are serialised: every Change* handler auto-dispatches one, and
    // concurrent processing could persist a stale snapshot over a newer one
    // (two rapid toggles, second write landing first). sequential() queues
    // them in dispatch order, so the last toggle always wins.
    on<UpdatePreferences>(_onUpdatePreferences, transformer: sequential());
    on<ChangeMapTheme>(_onChangeMapTheme);
    on<ChangeUiLocale>(_onChangeUiLocale);
    on<ChangeMapTilesEnabled>(_onChangeMapTilesEnabled);
    on<ChangeShowOnLockScreen>(_onChangeShowOnLockScreen);
    on<ChangeMapControlsOnLeft>(_onChangeMapControlsOnLeft);
    on<ChangeMapMilestoneInterval>(_onChangeMapMilestoneInterval);
    on<ChangeRecordingDetail>(_onChangeRecordingDetail);
  }

  final PreferencesRepository _preferences;

  /// Async factory: the initial state needs a storage read, which a constructor
  /// cannot await. [repository] is injectable for tests.
  static Future<PreferencesBloc> create({
    PreferencesRepository? repository,
  }) async {
    final repo = repository ?? PreferencesRepository();
    final preferences = await repo.fetch();
    return PreferencesBloc._(
      initialState: PreferencesState(
        preferences: preferences,
        persisted: preferences,
      ),
      preferences: repo,
    );
  }

  Future<void> _onLoadPreferences(
    LoadPreferences event,
    Emitter<PreferencesState> emit,
  ) async {
    emit(state.copyWith(isLoading: true));
    try {
      final preferences = await _preferences.fetch();
      emit(
        state.copyWith(
          preferences: preferences,
          persisted: preferences,
          isLoading: false,
        ),
      );
    } catch (e) {
      emit(state.copyWith(error: AppError(e.toString()), isLoading: false));
    }
  }

  /// Applies an edit optimistically, then persists it: there is no Apply
  /// button — every change takes effect (and is stored) immediately. The
  /// write itself runs in _onUpdatePreferences, serialised with every other
  /// pending write; a failure rolls the control back to the persisted value
  /// and surfaces a snackbar.
  void _applyChange(
    PreferencesEntity Function(PreferencesEntity) update,
    Emitter<PreferencesState> emit,
  ) {
    final newPreferences = update(state.preferences);
    emit(state.copyWith(preferences: newPreferences));
    add(UpdatePreferences(newPreferences));
  }

  void _onChangeMapTheme(
    ChangeMapTheme event,
    Emitter<PreferencesState> emit,
  ) => _applyChange((p) => p.copyWith(mapTheme: event.theme), emit);

  void _onChangeUiLocale(
    ChangeUiLocale event,
    Emitter<PreferencesState> emit,
  ) => _applyChange((p) => p.copyWith(uiLocale: event.languageCode), emit);

  void _onChangeMapTilesEnabled(
    ChangeMapTilesEnabled event,
    Emitter<PreferencesState> emit,
  ) => _applyChange((p) => p.copyWith(mapTilesEnabled: event.enabled), emit);

  void _onChangeShowOnLockScreen(
    ChangeShowOnLockScreen event,
    Emitter<PreferencesState> emit,
  ) => _applyChange((p) => p.copyWith(showOnLockScreen: event.enabled), emit);

  void _onChangeMapControlsOnLeft(
    ChangeMapControlsOnLeft event,
    Emitter<PreferencesState> emit,
  ) => _applyChange((p) => p.copyWith(mapControlsOnLeft: event.onLeft), emit);

  void _onChangeRecordingDetail(
    ChangeRecordingDetail event,
    Emitter<PreferencesState> emit,
  ) => _applyChange((p) => p.copyWith(recordingDetail: event.detail), emit);

  void _onChangeMapMilestoneInterval(
    ChangeMapMilestoneInterval event,
    Emitter<PreferencesState> emit,
  ) => _applyChange(
    (p) => p.copyWith(mapMilestoneIntervalKm: event.intervalKm),
    emit,
  );

  Future<void> _onUpdatePreferences(
    UpdatePreferences event,
    Emitter<PreferencesState> emit,
  ) async {
    // Consumers watch the persisted settings and apply their own changes.
    emit(state.copyWith(isSaving: true, error: null, saveCompleted: null));
    try {
      await _preferences.store(event.preferences);
    } catch (e, s) {
      logs.severe('$UpdatePreferences', error: e, trace: s);
      emit(
        state.copyWith(
          // Roll the control back to the last-persisted value so the UI never
          // shows a setting that isn't actually stored — unless a newer edit
          // is already queued behind this write, in which case its own write
          // settles the final value and rolling back would clobber it.
          preferences: state.preferences == event.preferences
              ? state.persisted
              : state.preferences,
          isSaving: false,
          saveCompleted: false,
          error: e is AppError ? e : AppError(e.toString()),
        ),
      );
      return;
    }

    emit(
      state.copyWith(
        // Do NOT write preferences: event.preferences here — a newer Change*
        // may already have moved state.preferences past this write while it
        // was queued, and stamping the older snapshot back would flicker the
        // control. state.preferences is always >= this write's snapshot.
        persisted: event.preferences,
        isSaving: false,
        saveCompleted: true,
      ),
    );
  }
}
