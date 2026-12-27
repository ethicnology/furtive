import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:map_view/map_view.dart';
import 'package:geo/geo.dart';
import 'package:maplibre/maplibre.dart' as ml;
// Register a fake backend without adding a production test hook.
// ignore: depend_on_referenced_packages
import 'package:maplibre_platform_interface/maplibre_platform_interface.dart'
    show MapLibrePlatform;
import 'package:ui_kit/ui_kit.dart';

const _blankStyle = '{"version":8,"sources":{},"layers":[]}';
const _remoteStyle = 'https://example.com/style.json';

void main() {
  final position = PositionEntity(
    latitude: 45,
    longitude: -72,
    elevation: 100,
    accuracy: 8,
    speed: 3,
    heading: 90,
    headingAccuracy: 5,
  );
  late MapLibreMapView view;
  late _FakeMapLibrePlatform platform;
  setUp(() {
    view = MapLibreMapView();
    final previousPlatform = MapLibrePlatform.instance;
    platform = _FakeMapLibrePlatform();
    MapLibrePlatform.instance = platform;
    addTearDown(() => MapLibrePlatform.instance = previousPlatform);
  });
  tearDown(() => view.dispose());

  Future<ml.MapLibreMap> build(
    WidgetTester tester, {
    MapTrack? track,
    bool showUserLocation = false,
    PositionEntity? user,
    String? style,
    bool left = false,
    VoidCallback? gesture,
  }) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: view.build(
          styleUrl: style,
          track: track,
          initialCentre: position,
          initialZoom: 12,
          maxZoom: 18,
          showUserLocation: showUserLocation,
          userPosition: user,
          deviceHeading: 180,
          controlsOnLeft: left,
          onUserGesture: gesture ?? () {},
        ),
      ),
    );
    return tester.widget<ml.MapLibreMap>(find.byType(ml.MapLibreMap));
  }

  testWidgets('tileless historical maps never display the current position', (
    tester,
  ) async {
    final map = await build(tester, user: position);
    expect(map.options.initStyle, _blankStyle);
    expect(map.options.initZoom, 12);
    expect(map.options.maxZoom, 18);
    expect(map.options.initCenter!.lat, 45);
    expect(map.layers, isEmpty);
    expect(map.children, isEmpty);
    expect(view.name, 'maplibre');
    expect(view.currentZoom, isNull);
    view.moveTo(position, 14);
    view.moveTo(
      PositionEntity(latitude: double.nan, longitude: 0, elevation: 0),
      14,
    );
  });

  testWidgets('updates the style in place on an already created map', (
    tester,
  ) async {
    await build(tester, style: _remoteStyle);
    final map = platform.maps.single;
    map.finishCreation();
    expect(map.initialStyle, _remoteStyle);

    await build(tester);
    expect(map.styleChanges, [_blankStyle]);

    await build(tester, style: _remoteStyle);
    expect(map.styleChanges, [_blankStyle, _remoteStyle]);

    await build(tester, style: _remoteStyle, left: true);
    expect(map.styleChanges, [_blankStyle, _remoteStyle]);
    expect(platform.maps, [map]);
  });

  testWidgets('applies the latest style when map creation is delayed', (
    tester,
  ) async {
    await build(tester, style: _remoteStyle);
    final map = platform.maps.single;

    await build(tester);
    expect(map.styleChanges, isEmpty);
    map.finishCreation();
    expect(map.initialStyle, _remoteStyle);
    expect(map.styleChanges, [_blankStyle]);

    await build(tester, style: _remoteStyle);
    expect(map.styleChanges, [_blankStyle, _remoteStyle]);
    expect(platform.maps, [map]);
  });

  testWidgets(
    'accepted location supplies both the accuracy disc and travel puck',
    (tester) async {
      final map = await build(tester, showUserLocation: true, user: position);
      expect(map.layers.single, isA<ml.PolygonLayer>());
      final marker = (map.children.single as ml.WidgetLayer).markers.single;
      expect(marker.point.lat, 45);
      expect(marker.point.lon, -72);
      expect(marker.rotate, isTrue);
      final puck = marker.child as UserLocationPuck;
      expect(puck.headingDegrees, 90);
      expect(puck.deviceHeading, 180);
      for (final accuracy in <double?>[null, -1, double.nan]) {
        final uncertain = await build(
          tester,
          showUserLocation: true,
          user: PositionEntity(
            latitude: 45,
            longitude: -72,
            elevation: 0,
            accuracy: accuracy,
          ),
        );
        expect(uncertain.layers, isEmpty);
        expect(uncertain.children, hasLength(1));
      }
    },
  );

  testWidgets('attribution stays opposite the recording controls', (
    tester,
  ) async {
    for (final left in [false, true]) {
      final map = await build(tester, style: _remoteStyle, left: left);
      expect(map.options.initStyle, _remoteStyle);
      expect(
        (map.children.single as ml.SourceAttribution).alignment,
        left ? Alignment.bottomRight : Alignment.bottomLeft,
      );
    }
  });

  testWidgets('only user camera movement cancels following', (tester) async {
    var gestures = 0;
    final map = await build(tester, gesture: () => gestures++);
    for (final reason in ml.CameraChangeReason.values) {
      map.onEvent!(ml.MapEventStartMoveCamera(reason: reason));
    }
    expect(gestures, 1);
  });

  testWidgets('each recorded style gets its own line, drawn its own way', (
    tester,
  ) async {
    // Three segments in, three polylines out: solid for what was recorded as
    // movement, the secondary colour for a deliberate pause, dashed for an
    // outage — a solid line across one would assert a path nobody travelled.
    MapTrackSegment segment(MapTrackStyle style, int index) => MapTrackSegment(
      style: style,
      positions: [
        for (var i = 0; i < 2; i++)
          PositionEntity(
            latitude: 45 + (index * 2 + i) * .02,
            longitude: -72,
            elevation: 100,
          ),
      ],
    );
    final track = MapTrack(
      segments: [
        segment(MapTrackStyle.active, 0),
        segment(MapTrackStyle.paused, 1),
        segment(MapTrackStyle.signalLost, 2),
      ],
      milestones: [
        MapMilestone(
          position: PositionEntity(latitude: 45, longitude: -72, elevation: 0),
          label: '1',
        ),
      ],
    );

    final map = await build(tester, track: track);
    final lines = map.layers.cast<ml.PolylineLayer>().toList();

    expect(lines, hasLength(3));
    expect(lines[0].color, AppColors.primary.background);
    expect(lines[1].color, AppColors.secondary.background);
    expect(lines[0].dashArray, isNull);
    expect(lines[1].dashArray, isNull);
    expect(lines[2].dashArray, [2, 3]);
    expect(lines.every((line) => line.width == 4), isTrue);

    final markers = (map.children.single as ml.WidgetLayer).markers;
    expect((markers.single.child as KmMilestoneChip).label, '1');
  });

  testWidgets('a track with no milestones draws no marker layer', (
    tester,
  ) async {
    // Zero is a setting a user picks: the route and nothing else.
    final track = MapTrack(
      segments: [
        MapTrackSegment(
          style: MapTrackStyle.active,
          positions: [
            PositionEntity(latitude: 45, longitude: -72, elevation: 0),
            PositionEntity(latitude: 45.1, longitude: -72, elevation: 0),
          ],
        ),
      ],
    );

    expect((await build(tester, track: track)).children, isEmpty);
  });

  testWidgets('a one-position segment has no line to draw', (tester) async {
    // Common rather than exotic: every segment is one position long for the
    // first fix after a resume.
    final track = MapTrack(
      segments: [
        MapTrackSegment(
          style: MapTrackStyle.active,
          positions: [
            PositionEntity(latitude: 45, longitude: -72, elevation: 0),
          ],
        ),
      ],
    );

    expect((await build(tester, track: track)).layers, isEmpty);
  });
}

class _FakeMapLibrePlatform extends MapLibrePlatform {
  final maps = <_FakeMapLibreState>[];

  @override
  ml.MapLibreMapState createWidgetState() {
    final state = _FakeMapLibreState();
    maps.add(state);
    return state;
  }
}

class _FakeMapLibreState extends ml.MapLibreMapState {
  late final String initialStyle;
  final styleChanges = <String>[];

  @override
  void initState() {
    super.initState();
    initialStyle = options.initStyle;
  }

  void finishCreation() => widget.onMapCreated?.call(this);

  @override
  void setStyle(String style) => styleChanges.add(style);

  @override
  Widget buildPlatformWidget(BuildContext context) => const SizedBox.shrink();

  @override
  Never noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
