import 'dart:async';

import 'package:flutter/foundation.dart' show Factory;
import 'package:flutter/gestures.dart'
    show EagerGestureRecognizer, OneSequenceGestureRecognizer;
import 'package:flutter/widgets.dart';
import 'map_view.dart';
import 'geo_circle.dart';
import 'km_milestone_chip.dart';
import 'user_location_puck.dart';
import 'package:geo/geo.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:ui_kit/ui_kit.dart';

const blankMapLibreStyleJson = '{"version":8,"sources":{},"layers":[]}';

/// [MapView] backed by MapLibre Native.
///
/// WHY THIS REPLACES flutter_map + vector_map_tiles
///
/// Measured on device (Pixel 5, profile build, one run, see
/// integration_test/map_benchmark_app.dart):
///
///   zoom_sweep        build avg   raster p90   frames over 16.7 ms
///   vector_map_tiles     1.63ms       8.17ms                     5
///   maplibre             0.44ms       3.35ms                     0
///
/// Zoom is the one scenario where the old stack janks consistently: it
/// rasterises per zoom level, so every step stalls. MapLibre renders vectors
/// continuously and stayed inside budget throughout.
///
/// What it does NOT buy, and this was measured too: an idle map costs zero
/// dropped frames either way, and the recording loop costs ~2 ms a frame with no
/// jank in both. Furtive's central use case had no rendering problem to fix, and
/// an earlier claim in this migration that redrawing the polyline per GPS fix
/// was expensive turned out to be false.
///
/// The rest of the case is structural rather than performance:
///  * Protomaps' official styles are consumed unmodified. The old stack needed
///    `_patchTextFields` because vector_tile_renderer 6.x cannot parse MapLibre
///    `format` expressions, and a real Protomaps style contains 91 of them
///    nested in its label logic. Patching them away replaced Protomaps'
///    multi-script fallback with a flat coalesce.
///  * Dropping vector_tile_renderer removes the `protobuf ^3` ceiling it imposes
///    through vector_tile, which is what made `pmtiles` 2.x unresolvable.
///  * MapLibre ships an OfflineManager.
///
/// Costs accepted knowingly: a large opaque native binary in a project whose
/// selling point is auditability; the native SDK version must stay pinned (see
/// android/app/build.gradle.kts) because upstream publishes pre-releases into
/// the `13.0.+` range; glyphs and sprites are fetched from protomaps.github.io
/// until they are bundled; and release-mode obfuscation must stay off, since
/// upstream has had two release-only rendering bugs tied to R8.
class MapLibreMapView implements MapView {
  ml.MapController? _controller;

  @override
  String get name => 'maplibre';

  @override
  double? get currentZoom => _controller?.getCamera().zoom;

  @override
  void moveTo(PositionEntity centre, double zoom) {
    // Guarded because a non-finite centre poisons the native camera and every
    // later gesture throws. LocationRepository already drops these at source;
    // this is the belt to that braces.
    if (!centre.latitude.isFinite || !centre.longitude.isFinite) return;
    // Fire-and-forget: the native camera move is async and no caller awaits a
    // recentre.
    unawaited(
      _controller?.moveCamera(
        center: ml.Geographic(lon: centre.longitude, lat: centre.latitude),
        zoom: zoom,
      ),
    );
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
    final centre = initialCentre;
    final me = showUserLocation ? userPosition : null;
    // Raw JSON leaves the track on a blank canvas. An empty string is
    // interpreted as a Flutter asset path, not as an empty style.
    final effectiveStyle = styleUrl ?? blankMapLibreStyleJson;
    return _MapWithLiveStyle(
      options: ml.MapOptions(
        // Hybrid composition, not the plugin's `tlhc_vd` default.
        //
        // The map is an Android platform view, and Flutter composes it with
        // Impeller. Texture Layer Hybrid Composition hands the view's content
        // over as a texture, which is faster and which some drivers do not
        // produce: the map comes out black while the rest of the interface
        // draws, and the style loads without complaint. Reported on a Pixel 9a
        // (Tensor G4) on the build that moved to Flutter 3.47, against a
        // Pixel 6a (Tensor G1) that renders the same build correctly.
        //
        // Hybrid composition puts the real Android view in the hierarchy
        // instead. It costs a little and it is the mode that works everywhere.
        androidMode: ml.AndroidPlatformViewMode.hc,
        initStyle: effectiveStyle,
        initCenter: centre == null
            ? null
            : ml.Geographic(lon: centre.longitude, lat: centre.latitude),
        initZoom: initialZoom,
        maxZoom: maxZoom,
      ),
      // Without this the map cannot be panned horizontally at all, and dragging
      // sideways flips to the Activities tab instead.
      //
      // MapPage lives inside the bottom navigation's PageView. A Flutter widget
      // competes for a drag in the gesture arena and flutter_map used to win it;
      // an Android platform view does not get that for free — the PageView
      // recognises the horizontal drag first and the touches never reach the
      // native map. Claiming the gesture eagerly inside the map's bounds fixes
      // it, at the deliberate cost of no longer being able to swipe between tabs
      // from the map page. That is the right trade for a map, and the bottom bar
      // still switches tabs.
      //
      // Vertical drags were never affected, which is why this survived the first
      // round of on-device checks: only a horizontal swipe is contested.
      gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
        Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
      },
      onMapCreated: (controller) {
        _controller = controller;
        if (fitTrackBounds && track != null) {
          final points = track.positions
              .where(
                (position) =>
                    position.latitude.isFinite && position.longitude.isFinite,
              )
              .map(
                (position) => ml.Geographic(
                  lon: position.longitude,
                  lat: position.latitude,
                ),
              )
              .toList();
          if (points.length > 1) {
            unawaited(
              controller.fitBounds(
                bounds: ml.LngLatBounds.fromPoints(points),
                padding: const EdgeInsets.fromLTRB(32, 32, 32, 112),
                nativeDuration: const Duration(milliseconds: 1),
                webMaxZoom: maxZoom,
              ),
            );
          }
        }
      },
      // No enableLocation() any more, and that is the point. MapLibre's native
      // LocationComponent came with its own location engine: a second
      // PRIORITY_HIGH_ACCURACY request at a hardcoded 750 ms which, per
      // MapLibreFusedLocationEngineImpl, subscribes to the primary provider
      // and then explicitly adds Android's `network` provider on top — wifi
      // and cell positioning, tens to thousands of metres out, never passed
      // through GpsQualityFilter.
      //
      // So the dot was drawn from a position this app had never accepted:
      // Follow centred the camera on the filtered fix while the puck wandered
      // off on a wifi-derived one. The plugin does not expose
      // setLocationEngine()/useDefaultLocationEngine(false), so the engine
      // could not be pointed at our stream — the component had to go. The
      // puck is now drawn below from MapState.userLocation, the same value
      // Follow uses, which makes the two incapable of disagreeing.
      onEvent: (event) {
        // The renderer's own verdict on the style, which nothing else can
        // give. `getStyleUrl` only says which URL was handed over; whether
        // MapLibre could load it is a different question, and when the answer
        // was no the map went black in silence. Two hours were spent guessing
        // at that silence.
        if (event is ml.MapEventStyleLoaded) onStyleLoaded?.call();
        // Telling a user gesture apart from our own moveCamera is what stops
        // follow-mode fighting the user. `MapEventUserInput` would be the
        // obvious choice but does not fire on pan/drag as of 0.3.5 (upstream
        // #544); StartMoveCamera carries the reason and does fire.
        // Verified on device: a pan reports apiGesture, while our own moveCamera
        // reports apiAnimation and so is correctly ignored here.
        if (event is ml.MapEventStartMoveCamera &&
            event.reason == ml.CameraChangeReason.apiGesture) {
          onUserGesture();
        }
      },
      layers: [
        // Beneath the track: a translucent disc under the polyline reads as
        // uncertainty, over it as a smudge hiding where you actually went.
        if (me != null) ..._accuracyLayer(me),
        if (track != null) ..._trackLayers(track),
      ],
      children: [
        if (track != null && track.milestones.isNotEmpty) _milestones(track),
        if (me != null) _puck(me, deviceHeading),
        // Legally required whenever tiles are shown: the basemap is Protomaps
        // rendering OpenStreetMap data, and ODbL 4.3 plus Protomaps' terms both
        // demand visible credit. SourceAttribution reads it out of the loaded
        // style, so it is correct by construction and self-removes on the
        // tile-less map.
        // Opposite corner to the FAB column, never the default bottomRight on
        // its own: the Follow/Start/Pause buttons covered all but a sliver of
        // the badge, which does not satisfy "visible credit". The column can
        // now sit on either side (left-handed preference), so the badge
        // follows it rather than being pinned.
        if (styleUrl != null)
          ml.SourceAttribution(
            alignment: controlsOnLeft
                ? Alignment.bottomRight
                : Alignment.bottomLeft,
          ),
      ],
    );
  }

  /// One layer per segment, so a signalLost stretch can be dashed while the rest
  /// stays solid. Drawing a solid line across a GPS outage would assert a path
  /// that was never recorded; leaving a gap reads as a rendering bug. Dashes say
  /// "unknown".
  Iterable<ml.Layer> _trackLayers(MapTrack track) {
    final layers = <ml.Layer>[];
    for (final segment in track.segments) {
      final chain = <ml.Position>[
        for (final position in segment.positions)
          ml.Geographic(lon: position.longitude, lat: position.latitude),
      ];
      // A single-point segment has no line to draw. Common: every segment is
      // one point long for the first fix after a resume.
      if (chain.length < 2) continue;
      layers.add(
        ml.PolylineLayer(
          polylines: [ml.Feature(geometry: ml.LineString.from(chain))],
          color: segment.style == MapTrackStyle.active
              ? AppColors.primary.background
              : AppColors.secondary.background,
          width: 4,
          dashArray: segment.style == MapTrackStyle.signalLost
              ? const [2, 3]
              : null,
        ),
      );
    }
    return layers;
  }

  /// Km markers as Flutter widgets rather than a symbol layer, so the existing
  /// chip renders unchanged and no sprite has to be generated. Cheap here: one
  /// marker per kilometre, most of them off-screen at a following zoom.
  /// The reported horizontal accuracy, drawn as a real circle on the ground.
  ///
  /// A polygon rather than MapLibre's CircleLayer because that layer's radius
  /// is in pixels: it would be right at one zoom level and wrong at every
  /// other, which is worse than not drawing it. Skipped entirely when the
  /// platform reports no accuracy — an unknown radius must not be rendered as
  /// a confident one.
  Iterable<ml.Layer> _accuracyLayer(PositionEntity me) {
    final accuracy = me.accuracy;
    if (accuracy == null) return const [];
    final ring = geodesicCirclePoints(
      latitude: me.latitude,
      longitude: me.longitude,
      radiusMeters: accuracy,
    );
    if (ring.isEmpty) return const [];
    return [
      ml.PolygonLayer(
        polygons: [
          ml.Feature(
            geometry: ml.Polygon.from([
              [
                for (final point in ring)
                  ml.Geographic(lon: point.longitude, lat: point.latitude),
              ],
            ]),
          ),
        ],
        color: kLocationPuck.withValues(alpha: 0.14),
        outlineColor: kLocationPuck.withValues(alpha: 0.30),
      ),
    ];
  }

  Widget _puck(PositionEntity me, double? deviceHeading) => ml.WidgetLayer(
    markers: [
      ml.Marker(
        point: ml.Geographic(lon: me.longitude, lat: me.latitude),
        size: UserLocationPuck.size,
        // Rotate with the map so a heading expressed against true north keeps
        // pointing at true north when the camera bearing is not zero.
        rotate: true,
        child: UserLocationPuck(
          headingDegrees: me.trustedHeading,
          deviceHeading: deviceHeading,
        ),
      ),
    ],
  );

  Widget _milestones(MapTrack track) => ml.WidgetLayer(
    markers: [
      for (final milestone in track.milestones)
        ml.Marker(
          point: ml.Geographic(
            lon: milestone.position.longitude,
            lat: milestone.position.latitude,
          ),
          size: const Size.square(28),
          child: KmMilestoneChip(label: milestone.label),
        ),
    ],
  );

  @override
  Future<void> dispose() async {
    _controller = null;
  }
}

class _MapWithLiveStyle extends StatefulWidget {
  const _MapWithLiveStyle({
    required this.options,
    required this.gestureRecognizers,
    required this.onMapCreated,
    required this.onEvent,
    required this.layers,
    required this.children,
  });

  final ml.MapOptions options;
  final Set<Factory<OneSequenceGestureRecognizer>> gestureRecognizers;
  final ml.MapCreatedCallback onMapCreated;
  final ml.MapEventCallback onEvent;
  final List<ml.Layer> layers;
  final List<Widget> children;

  String get effectiveStyle => options.initStyle;

  @override
  State<_MapWithLiveStyle> createState() => _MapWithLiveStyleState();
}

class _MapWithLiveStyleState extends State<_MapWithLiveStyle> {
  late final String _initialStyle;
  ml.MapController? _controller;

  @override
  void initState() {
    super.initState();
    _initialStyle = widget.effectiveStyle;
  }

  @override
  void didUpdateWidget(covariant _MapWithLiveStyle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.effectiveStyle != oldWidget.effectiveStyle) {
      _controller?.setStyle(widget.effectiveStyle);
    }
  }

  @override
  Widget build(BuildContext context) => ml.MapLibreMap(
    options: widget.options,
    gestureRecognizers: widget.gestureRecognizers,
    onMapCreated: (controller) {
      if (!mounted) return;
      _controller = controller;
      // The platform view may have captured its creation options before the
      // preference changed. Catch it up without replacing the view or camera.
      if (widget.effectiveStyle != _initialStyle) {
        controller.setStyle(widget.effectiveStyle);
      }
      widget.onMapCreated(controller);
    },
    onEvent: widget.onEvent,
    layers: widget.layers,
    children: widget.children,
  );
}
