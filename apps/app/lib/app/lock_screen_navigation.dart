import 'dart:async';

import 'package:furtive/app/lock_screen_controller.dart';
import 'package:material_ui/material_ui.dart';
import 'package:platform_services/platform_services.dart';

/// Tracks the map's route separately from its tab, because Navigator can put
/// a popup over the map without the viewport or selected tab changing.
class LockScreenNavigation extends NavigatorObserver
    with WidgetsBindingObserver {
  LockScreenNavigation(this._controller) {
    WidgetsBinding.instance.addObserver(this);
  }

  final LockScreenController _controller;
  final _platform = LockScreenFacade();
  final messengerKey = GlobalKey<ScaffoldMessengerState>();

  ModalRoute<dynamic>? _map;
  Route<dynamic>? _top;
  bool _fillsViewport = false;
  bool _reportScheduled = false;
  bool _reportedMap = false;
  int _closing = 0;
  int _leaving = 0;
  int _acceptedActions = 0;

  bool get _mapOnly =>
      _map != null &&
      identical(_top, _map) &&
      _map!.animation?.status == AnimationStatus.completed &&
      _fillsViewport &&
      _closing == 0 &&
      _leaving == 0;

  void reportMap(ModalRoute<dynamic>? route, {required bool fillsViewport}) {
    if (!identical(route, _map)) {
      _map?.animation?.removeStatusListener(_onMapAnimation);
      _map = route;
      route?.animation?.addStatusListener(_onMapAnimation);
    }
    _fillsViewport = fillsViewport;
    _report();
  }

  void _onMapAnimation(AnimationStatus _) => _report();

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    _top = topRoute;
    _report();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is! TransitionRoute<dynamic>) return;
    _closing++;
    _report();
    unawaited(
      route.completed.then((_) {
        _closing--;
        _report();
      }),
    );
  }

  void _report() {
    if (!_mapOnly) {
      _reportedMap = false;
      _controller.setMapVisible(false);
    } else if (!_reportScheduled) {
      _reportScheduled = true;
      final binding = WidgetsBinding.instance;
      binding.addPostFrameCallback((_) {
        _reportScheduled = false;
        if (!_mapOnly) return;
        if (!_reportedMap) _clearMessages();
        _reportedMap = true;
        _controller.setMapVisible(true);
      });
      binding.ensureVisualUpdate();
    }
  }

  /// Do not suspend painting or input while the platform answers. Only the
  /// requested action waits. A second successful tap cannot run twice.
  Future<void> unlocked(
    FutureOr<void> Function() action, {
    bool prompt = true,
  }) async {
    final accepted = _acceptedActions;
    if (!await _platform.unlockForNavigation(prompt: prompt)) return;

    // Native has already disarmed the flag. Resync even if another request
    // won or the initiating widget was disposed while the user unlocked.
    _controller.setMapVisible(false);
    if (_acceptedActions != accepted) {
      _report();
      return;
    }
    _acceptedActions++;
    _leaving++;
    try {
      await action();
    } finally {
      _leaving--;
      _report();
    }
  }

  void _clearMessages() {
    messengerKey.currentState
      ?..clearSnackBars()
      ..removeCurrentSnackBar(reason: SnackBarClosedReason.timeout);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) return;
    // The notification shade can briefly take focus without hiding the
    // activity. Keep Undo away from the map, which can cover the keyguard.
    if (state == AppLifecycleState.inactive && !_mapOnly) return;
    _clearMessages();
  }

  void dispose() => WidgetsBinding.instance.removeObserver(this);
}
