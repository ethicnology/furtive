import 'dart:async';

import 'package:activities/activities.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:furtive/app/lock_screen_navigation.dart';
import 'package:furtive/features/activities/bloc/activities_bloc.dart';
import 'package:furtive/features/activities/bloc/activities_event.dart';
import 'package:furtive/features/activities/pages/activities_list_page.dart';
import 'package:furtive/features/activities/pages/activity_detail_page.dart';
import 'package:furtive/features/logs/logs_page.dart';
import 'package:furtive/features/map/pages/map_page.dart';
import 'package:furtive/features/permissions/pages/permissions_page.dart';
import 'package:furtive/features/preferences/page.dart';
import 'package:furtive/features/offline_maps/offline_maps_page.dart';
import 'package:basemap/basemap.dart';
import 'package:furtive/features/map/bloc/map_bloc.dart';
import 'package:furtive/features/settings/settings_page.dart';
import 'package:furtive/features/share/live_share_control.dart';
import 'package:furtive/features/changelog/changelog_entries.dart';
import 'package:furtive/features/changelog/pages/changelog_page.dart';
import 'package:furtive/l10n/app_localizations.dart';
import 'package:map_view/map_view.dart';

class BottomNavigationWidget extends StatefulWidget {
  const BottomNavigationWidget({
    super.key,
    this.mapView,
    this.lockScreen,
    this.stoppedActivityDetailBuilder,
  });

  final LockScreenNavigation? lockScreen;

  /// Rendering port handed to the map, for mounting this shell without a
  /// native map. The same seam [MapPage] already exposes, and for the same
  /// reason: the orchestration this widget performs when a recording ends is
  /// otherwise only reachable by running the application.
  final MapView? mapView;

  /// Lets shell tests supply the detail screen's renderer and settings.
  final ActivityDetailPage Function(ActivityEntity)?
  stoppedActivityDetailBuilder;

  @override
  State<BottomNavigationWidget> createState() => _BottomNavigationWidgetState();
}

class _BottomNavigationWidgetState extends State<BottomNavigationWidget> {
  late final PageController _pageController;
  late final ValueNotifier<int> _selectedTab;
  late final List<Widget> _pages;
  ModalRoute<dynamic>? _route;
  bool _viewportExitAllowed = false;
  bool _askedForScroll = false;
  int _scrollRevision = 0;

  int _currentIndex = 0;

  @override
  void initState() {
    super.initState();
    _pageController = PageController()..addListener(_reportMap);
    _selectedTab = ValueNotifier(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reportMap();
    });
    _pages = [
      // Keep live-map messages separate from the root messenger that the
      // lock-screen guard clears (e.g. activity history errors and Undo).
      ScaffoldMessenger(
        child: MapPage(
          mapView: widget.mapView,
          selectedTab: _selectedTab,
          // The map has room for the control; the share journey owns it.
          runOutsideMap: _leaveMap,
          shareControlBuilder: (context) =>
              LiveShareControl.maybe(context, runOutsideMap: _leaveMap),
          // Orchestration across journeys, which is what a shell is for: the
          // activity list refreshes because a recording landed in it, and the
          // finished recording opens if the user was watching it happen.
          onRecordingCeased: (ceased, {required mapWasVisible}) {
            if (!mounted) return;
            context.read<ActivitiesBloc>().add(const FetchActivities());
            if (!mapWasVisible) return;
            unawaited(
              _leaveMap(() {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        widget.stoppedActivityDetailBuilder?.call(ceased) ??
                        ActivityDetailPage(activity: ceased),
                  ),
                );
              }, prompt: false),
            );
          },
        ),
      ),
      ActivitiesListPage(
        isVisible: () =>
            mounted &&
            _currentIndex == 1 &&
            _route?.isCurrent == true &&
            _pageController.hasClients &&
            _pageController.page == 1,
      ),
      SettingsPage(
        // The menu names its destinations; reaching them is the shell's.
        onOpenPermissions: () => _push(
          (context) => PermissionsPage(onContinue: () async => _pop(context)),
        ),
        onOpenPreferences: (() => _push((_) => const PreferencesPage())),
        onOpenLogs: () => _push((_) => const LogsPage()),
        // Every release, not just the ones newer than the user's last-seen
        // version: this is the archive, where the startup gate is the
        // announcement.
        onOpenChangelog: () => _push(
          (context) => ChangelogPage(
            releases: changelogReleases(AppLocalizations.of(context)),
          ),
        ),
        // The page downloads a style and centres on a position; neither is
        // the settings menu's to know, and neither is the page's to go and
        // fetch from another feature. The shell holds both and hands them
        // over, which is why this reads as two closures rather than an
        // import.
        onOpenOfflineMaps: () => _push(
          (_) => OfflineMapsPage(
            styleUrl: GetMapStyleUrlUseCase().call,
            currentPosition: () => context.read<MapBloc>().state.userLocation,
          ),
        ),
      ),
    ];
  }

  void _push(WidgetBuilder builder) =>
      Navigator.of(context).push(MaterialPageRoute(builder: builder));

  void _pop(BuildContext context) => Navigator.of(context).pop();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    _reportMap();
  }

  bool get _atMap => _pageController.hasClients && _pageController.page == 0;

  void _reportMap() => widget.lockScreen?.reportMap(
    _route,
    fillsViewport: _atMap && _selectedTab.value == 0 && !_viewportExitAllowed,
  );

  Future<void> _leaveMap(
    FutureOr<void> Function() action, {
    bool prompt = true,
  }) async {
    final lockScreen = widget.lockScreen;
    if (lockScreen == null) {
      await action();
    } else {
      await lockScreen.unlocked(() {
        if (mounted && _route?.isCurrent == true && _atMap) return action();
      }, prompt: prompt);
    }
  }

  void _selectTab(int index) {
    if (_atMap && index != 0) {
      unawaited(_leaveMap(() => _animateToTab(index)));
    } else {
      _animateToTab(index);
    }
  }

  void _animateToTab(int index) {
    _viewportExitAllowed = index != 0;
    _selectedTab.value = index;
    _reportMap();
    setState(() => _currentIndex = index);
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeInOut,
    );
  }

  // PageView can leave the map via a drag as well as via the bottom bar.
  // Block only the boundary crossing while the platform check is pending.
  bool _allowScrollFromMap() {
    if (_viewportExitAllowed) return true;
    if (!_askedForScroll) {
      _askedForScroll = true;
      final revision = _scrollRevision;
      unawaited(
        _leaveMap(() {
          if (revision != _scrollRevision) return;
          _viewportExitAllowed = true;
          _reportMap();
        }),
      );
    }
    return false;
  }

  bool _onScrollEnd(ScrollEndNotification notification) {
    if (notification.depth == 0) {
      _scrollRevision++;
      _askedForScroll = false;
      _viewportExitAllowed = false;
      _reportMap();
    }
    return false;
  }

  // ScrollPosition.pointerScroll bypasses the boundary physics used by drags.
  // Claim the signal inside the Scrollable so it cannot move before unlock.
  void _onMapPointerSignal(PointerSignalEvent event) {
    if (widget.lockScreen == null || !_atMap || event is! PointerScrollEvent) {
      return;
    }
    final modifiers = ScrollConfiguration.of(context).pointerAxisModifiers;
    final flipAxes =
        event.kind == PointerDeviceKind.mouse &&
        HardwareKeyboard.instance.logicalKeysPressed.any(modifiers.contains);
    final rawDelta = flipAxes ? event.scrollDelta.dy : event.scrollDelta.dx;
    final delta =
        axisDirectionIsReversed(_pageController.position.axisDirection)
        ? -rawDelta
        : rawDelta;
    if (delta <= 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      event.respond(allowPlatformDefault: false);
      unawaited(_leaveMap(() => _pageController.position.pointerScroll(delta)));
    });
  }

  @override
  void dispose() {
    widget.lockScreen?.reportMap(null, fillsViewport: false);
    _pageController.dispose();
    _selectedTab.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: NotificationListener<ScrollEndNotification>(
        onNotification: _onScrollEnd,
        child: PageView(
          controller: _pageController,
          physics: widget.lockScreen == null
              ? null
              : _MapExitPhysics(_allowScrollFromMap),
          onPageChanged: (index) {
            _selectedTab.value = index;
            _reportMap();
            setState(() => _currentIndex = index);
          },
          children: [
            Listener(
              onPointerSignal: _onMapPointerSignal,
              behavior: HitTestBehavior.opaque,
              child: _pages.first,
            ),
            ..._pages.skip(1),
          ],
        ),
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _currentIndex,
        onTap: _selectTab,
        items: [
          BottomNavigationBarItem(
            icon: const Icon(Icons.map_outlined),
            activeIcon: const Icon(Icons.map_rounded),
            label: AppLocalizations.of(context).navMap,
          ),
          BottomNavigationBarItem(
            icon: const Icon(Icons.list_alt_outlined),
            activeIcon: const Icon(Icons.list_alt_rounded),
            label: AppLocalizations.of(context).navActivities,
          ),
          BottomNavigationBarItem(
            icon: const Icon(Icons.settings_outlined),
            activeIcon: const Icon(Icons.settings_rounded),
            label: AppLocalizations.of(context).navSettings,
          ),
        ],
      ),
    );
  }
}

class _MapExitPhysics extends ScrollPhysics {
  const _MapExitPhysics(this.allowExit, {super.parent});

  final bool Function() allowExit;

  @override
  _MapExitPhysics applyTo(ScrollPhysics? ancestor) =>
      _MapExitPhysics(allowExit, parent: buildParent(ancestor));

  @override
  double applyBoundaryConditions(ScrollMetrics position, double value) {
    if (position.pixels == position.minScrollExtent &&
        value > position.pixels &&
        !allowExit()) {
      return value - position.pixels;
    }
    return super.applyBoundaryConditions(position, value);
  }
}
