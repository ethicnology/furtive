import 'dart:async';
import 'dart:js_interop';

import 'package:furtive_share/furtive_share.dart';
import 'package:furtive_leaflet_viewer/viewer_logic.dart';
import 'package:nostr/nostr.dart';
import 'package:web/web.dart' as web;
import 'package:web_socket_channel/web_socket_channel.dart';

const _shareKinds = [shareLiveKind, shareLastKnownKind];
const _maxSeenEvents = 4096;
const _maxRelayFrameCharacters = 64 * 1024;
const _relayRefreshAfterHidden = Duration(seconds: 15);
// The publisher can spend up to five seconds flushing its final update and
// snapshot. Keep the transport open slightly longer after the first end.
const _terminalRelayGrace = Duration(seconds: 6);
typedef _RelayFrame = (WebSocketChannel, String);

/// Where the basemap comes from, fixed at compile time.
///
/// The default is same-origin: a self-hosted viewer terminates tiles under its
/// own origin, so the browser contacts no third party and the CSP stays as
/// narrow as it can be. Pointing this at a public basemap is a deliberate
/// privacy trade — tile requests disclose the area being watched to whoever
/// serves them — and `tool/package_viewer.py` then has to widen `connect-src` to
/// match. See docs/SHARE-TRACKING.md.
///
/// Whatever it points at must be **keyless**. A key compiled into a viewer that
/// anyone can open is not a key, it is a string in a public JS bundle — and one
/// that expires takes every link already handed out down with it. That is what
/// ruled out CARTO, whose basemaps now require an API key with a fair-use quota
/// even though the CDN still answers unauthenticated requests today.
const _tileUrlTemplate = String.fromEnvironment(
  'TILE_URL',
  defaultValue: '/tiles/{z}/{x}/{y}.mvt',
);

@JS('L.map')
external LeafletMap _createMap(String elementId, JSAny options);

@JS('createViewerBasemap')
external LeafletTileLayer _createTileLayer(
  LeafletMap map,
  String url,
  JSFunction onUnavailable,
);

@JS('L.polyline')
external LeafletLayer _createPolyline(JSArray<JSAny> points, JSAny options);

@JS('L.marker')
external LeafletMarker _createMarker(JSArray<JSNumber> point, JSAny options);

@JS('L.divIcon')
external JSObject _createDivIcon(JSAny options);

extension type LeafletMap(JSObject _) implements JSObject {
  external LeafletMap setView(JSArray<JSNumber> center, double zoom);
  external LeafletMap fitBounds(JSArray<JSAny> bounds, JSAny options);
  external LeafletMap panTo(JSArray<JSNumber> center, JSAny options);
  external LeafletMap invalidateSize(JSAny options);
  external LeafletMap removeLayer(JSObject layer);
  external LeafletBounds getBounds();
  external LeafletMap on(String event, JSFunction callback);
  external LeafletAttribution get attributionControl;
}

extension type LeafletAttribution(JSObject _) implements JSObject {
  external void setPosition(String position);
}

extension type LeafletBounds(JSObject _) implements JSObject {
  external LeafletBounds pad(double amount);
  external bool contains(JSArray<JSNumber> point);
}

extension type LeafletLayer(JSObject _) implements JSObject {
  external LeafletLayer addTo(LeafletMap map);
}

extension type LeafletTileLayer(JSObject _) implements JSObject {
  external LeafletTileLayer addTo(LeafletMap map);
}

extension type LeafletMarker(JSObject _) implements JSObject {
  external LeafletMarker addTo(LeafletMap map);
  external LeafletMarker setLatLng(JSArray<JSNumber> point);
}

void main() {
  unawaited(LiveViewer().start());
}

class LiveViewer {
  final _startup = Stopwatch()..start();
  final _trackState = ViewerTrackState();
  final _seenEventIds = <String>{};
  final _channels = <String, WebSocketChannel>{};
  final _subscriptions = <String, StreamSubscription<dynamic>>{};
  final _reconnectTimers = <String, Timer>{};
  final _reconnectBackoffs = <String, RelayReconnectBackoff>{};
  final _relayUp = <String, bool>{};
  final _rejectedRelays = <String>{};
  final _relayMessages = <String, String>{};
  final _relayIngress = <String, RelayIngressQueue<_RelayFrame>>{};
  bool _relayTransportClosed = false;
  Timer? _terminalRelayTimer;
  final _lineLayers = <LeafletLayer>[];

  late final web.HTMLElement _loading = _element('map-loading');
  late final web.HTMLElement _loadingLabel = _element('map-loading-label');
  late final web.HTMLElement _fatal = _element('fatal');
  late final web.HTMLElement _fatalTitle = _element('fatal-title');
  late final web.HTMLElement _fatalDetail = _element('fatal-detail');
  late final web.HTMLElement _freshness = _element('freshness');
  late final web.HTMLElement _freshnessAnnouncement = _element(
    'freshness-announcement',
  );
  late final web.HTMLElement _liveBadge = _element('live-badge');
  late final web.HTMLElement _relays = _element('relays');
  late final web.HTMLElement _distanceElement = _element('distance');
  late final web.HTMLElement _elapsedHours = _element('elapsed-hours');
  late final web.HTMLElement _elapsedMinutes = _element('elapsed-minutes');
  late final web.HTMLElement _elapsedSeconds = _element('elapsed-seconds');
  late final web.HTMLElement _durationElement = _element('duration');
  late final web.HTMLElement _paceElement = _element('pace');
  late final web.HTMLElement _speedElement = _element('speed');
  late final web.HTMLElement _startedElement = _element('started');
  late final web.HTMLElement _activityNote = _element('activity-note');
  late final web.HTMLElement _mapUnavailable = _element('map-unavailable');
  late final web.HTMLElement _mapActions = _element('map-actions');
  late final web.HTMLElement _directions = _element('directions');
  late final web.HTMLElement _shareEnded = _element('share-ended');
  late final web.HTMLButtonElement _mapButton = _button('map-toggle');
  late final web.HTMLButtonElement _followButton = _button('follow-toggle');
  late final web.HTMLFormElement _passwordPrompt =
      _element('password-prompt') as web.HTMLFormElement;
  late final web.HTMLInputElement _passwordInput =
      _element('share-password') as web.HTMLInputElement;
  late final web.HTMLElement _passwordError = _element('password-error');
  late final _userAgent = web.window.navigator.userAgent;
  late final _mobileViewer = isViewerMobileUserAgent(_userAgent);

  ShareLink? _link;
  ShareKeys? _keys;
  LeafletMap? _map;
  LeafletTileLayer? _tileLayer;
  LeafletMarker? _positionMarker;
  web.ResizeObserver? _mapResizeObserver;
  Timer? _clock;
  SharePointStatus? _latestStatus;
  Duration _lastDisplayedElapsed = Duration.zero;
  int _tileGeneration = 0;
  Completer<String>? _passwordCompleter;
  String? _subscriptionRequest;
  Duration? _hiddenAt;

  bool _tiles = true;
  bool _following = true;
  bool _stopping = false;
  bool get _reducedMotion =>
      web.window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  // Match the side-by-side shell in styles.css. With less map width, the
  // latest position must stay centred to clear the controls on the right.
  bool get _compactLandscape =>
      _mobileViewer &&
      web.window
          .matchMedia(
            '(orientation: landscape) and (max-height: 22rem) and (min-width: 35rem)',
          )
          .matches;
  List<SharePosition> get _track => _trackState.points;

  Future<void> start() async {
    try {
      await _start();
    } on Object catch (error) {
      _log('Viewer startup failed: ${error.runtimeType}');
      _showFatal(
        'The viewer could not start',
        detail: error.runtimeType.toString(),
      );
    }
  }

  Future<void> _start() async {
    if (_mobileViewer) {
      web.document.documentElement?.classList.add('mobile-viewer');
    }
    _bindControls();
    _log('Dart viewer ready');
    final href = web.window.location.href;
    final hashIndex = href.indexOf('#');
    final locationHash = web.window.location.hash;
    final capturedFragment = locationHash.isNotEmpty
        ? locationHash
        : hashIndex < 0
        ? ''
        : href.substring(hashIndex);
    var fragment = capturedFragment;
    try {
      fragment = normalizeShareFragment(fragment);
      _log('Fragment captured (${fragment.length} characters)');
      if (fragment.isEmpty) {
        _showFatal('This link is incomplete');
        return;
      }
      _link = ShareLink.parse(fragment);
      _log('Share link decoded');
    } on Object catch (error) {
      final shape = shareFragmentShape(fragment);
      final detail = error is ShareFormatException
          ? error.message
          : error.runtimeType.toString();
      _log('Share link rejected: $detail ($shape)');
      _showFatal('This link is not valid');
      return;
    }
    String? password;
    if (_link!.passwordProtected) {
      password = await _requestPassword();
      _setFreshness('CONNECTING', 'Connecting');
      _loadingLabel.textContent = 'Deriving encryption keys';
      _loading.removeAttribute('hidden');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    try {
      _keys = deriveShareKeys(
        shareSecret: _link!.shareSecret,
        password: password,
      );
      _log('Share keys derived');
    } on Object catch (error) {
      _log('Key derivation failed: ${error.runtimeType}');
      _showFatal(
        'This browser could not open the encrypted link',
        detail: error.runtimeType.toString(),
      );
      return;
    }

    _subscriptionRequest = Request(
      subscriptionId: 'furtive-live',
      filters: [
        Filter(
          authors: [_link!.publisherPublicKey],
          kinds: _shareKinds,
          tagFilters: {
            'd': [_keys!.topic],
          },
          limit: 80,
        ),
      ],
    ).serialize();

    for (final url in _link!.relays) {
      _relayUp[url] = false;
      _reconnectBackoffs[url] = RelayReconnectBackoff();
      _connectRelay(url);
    }
    _renderStatus();
  }

  void _bindControls() {
    _mapButton.addEventListener(
      'click',
      ((web.Event _) => _toggleTiles()).toJS,
    );
    _followButton.addEventListener(
      'click',
      ((web.Event _) => _resumeFollowing()).toJS,
    );
    _passwordPrompt.addEventListener(
      'submit',
      ((web.Event event) {
        event.preventDefault();
        final password = _passwordInput.value;
        if (password.isEmpty) {
          _passwordError.removeAttribute('hidden');
          return;
        }
        _passwordError.setAttribute('hidden', '');
        _passwordPrompt.setAttribute('hidden', '');
        final completer = _passwordCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.complete(password);
        }
        _passwordInput.value = '';
      }).toJS,
    );
    web.window.addEventListener(
      'pagehide',
      ((web.PageTransitionEvent event) {
        // An external maps app can trigger beforeunload without leaving this
        // page. A page kept in the back/forward cache still needs its session.
        if (!event.persisted) _stop();
      }).toJS,
    );
    web.window.addEventListener(
      'hashchange',
      ((web.Event _) => web.window.location.reload()).toJS,
    );
    web.document.addEventListener(
      'visibilitychange',
      ((web.Event _) => _updateVisibility()).toJS,
    );
    _updateVisibility();
  }

  void _updateVisibility() {
    if (web.document.hidden) {
      _hiddenAt ??= _startup.elapsed;
      return;
    }
    final hiddenAt = _hiddenAt;
    _hiddenAt = null;
    if (hiddenAt == null ||
        _startup.elapsed - hiddenAt < _relayRefreshAfterHidden ||
        _stopping ||
        _trackState.finished) {
      return;
    }
    // Some browsers resume the page while its WebSocket remains open but
    // stops delivering frames. Replace the transport, not the unlocked share.
    for (final url in _channels.keys.toList()) {
      _reconnectBackoffs[url]!.connectionEnded(_startup.elapsed);
      _closeRelay(url);
      _setRelay(url, false);
      _connectRelay(url);
    }
  }

  Future<String> _requestPassword() {
    _loading.setAttribute('hidden', '');
    _passwordPrompt.removeAttribute('hidden');
    _renderStatus();
    _passwordInput.focus();
    return (_passwordCompleter = Completer<String>()).future;
  }

  void _connectRelay(String url) {
    if (_stopping ||
        _relayTransportClosed ||
        _rejectedRelays.contains(url) ||
        _channels.containsKey(url)) {
      return;
    }
    final request = _subscriptionRequest;
    if (request == null) return;
    try {
      final channel = WebSocketChannel.connect(Uri.parse(url));
      _channels[url] = channel;
      _subscriptions[url] = channel.stream.listen(
        (dynamic raw) {
          if (raw is String) _enqueueFrame(url, channel, raw);
        },
        onError: (Object _) => _relayDisconnected(url, channel),
        onDone: () => _relayDisconnected(url, channel),
        cancelOnError: true,
      );
      channel.sink.add(request);
    } on Object {
      _closeRelay(url);
      _scheduleReconnect(url);
    }
  }

  bool _isCurrentRelay(String url, WebSocketChannel channel) =>
      !_stopping && identical(_channels[url], channel);

  void _relayDisconnected(String url, WebSocketChannel channel) {
    if (!_isCurrentRelay(url, channel)) return;
    _channels.remove(url);
    _subscriptions.remove(url);
    _setRelay(url, false);
    _scheduleReconnect(url);
  }

  void _scheduleReconnect(String url) {
    if (_stopping ||
        _relayTransportClosed ||
        _rejectedRelays.contains(url) ||
        _reconnectTimers.containsKey(url)) {
      return;
    }
    final delay = _reconnectBackoffs[url]!.nextDelay(_startup.elapsed);
    _reconnectTimers[url] = Timer(delay, () {
      _reconnectTimers.remove(url);
      _connectRelay(url);
    });
  }

  void _stop() {
    if (_stopping) return;
    _stopping = true;
    _clock?.cancel();
    _mapResizeObserver?.disconnect();
    _removeTiles();
    _terminalRelayTimer?.cancel();
    _closeRelayTransport();
    for (final ingress in _relayIngress.values) {
      ingress.discard();
    }
    _relayIngress.clear();
  }

  void _closeRelayTransport() {
    _relayTransportClosed = true;
    for (final timer in _reconnectTimers.values) {
      timer.cancel();
    }
    _reconnectTimers.clear();
    for (final subscription in _subscriptions.values) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    for (final channel in _channels.values) {
      unawaited(channel.sink.close());
    }
    _channels.clear();
    _relayUp.updateAll((_, _) => false);
  }

  void _enqueueFrame(String url, WebSocketChannel channel, String raw) {
    if (!_isCurrentRelay(url, channel)) return;
    if (raw.length > _maxRelayFrameCharacters) {
      _rejectRelay(url, 'blocked: relay frame exceeded 64 KiB');
      return;
    }
    final ingress = _relayIngress.putIfAbsent(
      url,
      RelayIngressQueue<_RelayFrame>.new,
    );
    final decision = ingress.admit((channel, raw), DateTime.now().toUtc());
    if (decision != RelayIngressDecision.accepted) {
      _rejectRelay(
        url,
        decision == RelayIngressDecision.rateLimited
            ? 'blocked: relay sent too many frames'
            : 'blocked: relay frame queue overflowed',
      );
      return;
    }
    unawaited(
      ingress.drain((frame) async {
        try {
          await _onFrame(url, ingress, frame);
        } on Object catch (error) {
          _log('Relay frame failed: ${error.runtimeType}');
        }
      }),
    );
  }

  void _closeRelay(String url) {
    final channel = _channels.remove(url);
    final subscription = _subscriptions.remove(url);
    if (subscription != null) unawaited(subscription.cancel());
    if (channel != null) unawaited(channel.sink.close());
  }

  void _rejectRelay(String url, String reason) {
    _relayMessages[url] = reason;
    _rejectedRelays.add(url);
    _reconnectTimers.remove(url)?.cancel();
    _relayIngress.remove(url)?.discard();
    _closeRelay(url);
    _setRelay(url, false);
    _renderStatus();
  }

  Future<void> _onFrame(
    String url,
    RelayIngressQueue<_RelayFrame> ingress,
    _RelayFrame frame,
  ) async {
    final (channel, raw) = frame;
    final Message message;
    try {
      message = Message.deserialize(raw);
    } on Object {
      return;
    }

    if (message.messageType == MessageType.closed) {
      final body = message.message as Map<String, dynamic>;
      final reason = body['message']?.toString() ?? 'subscription closed';
      if (_isCurrentRelay(url, channel) || isPermanentRelayClosure(reason)) {
        _handleRelayClosed(url, reason);
      }
      return;
    }
    final current = _isCurrentRelay(url, channel);
    if (current &&
        (message.messageType == MessageType.eose ||
            message.messageType == MessageType.event)) {
      _reconnectBackoffs[url]!.receivedFrame(_startup.elapsed);
      _setRelay(url, true);
    }
    if (message.messageType == MessageType.notice) {
      if (current) _setRelay(url, true);
      return;
    }
    // A NIP-42 challenge alone is neither service nor a refusal. Ignore it.
    if (message.messageType != MessageType.event) return;

    final event = message.message as Event;

    if (event.pubkey != _link!.publisherPublicKey) return;
    if (!_shareKinds.contains(event.kind)) return;
    final dTag = event.tags.firstWhere(
      (tag) => tag.isNotEmpty && tag.first == 'd',
      orElse: () => const <String>[],
    );
    if (dTag.length < 2 || dTag[1] != _keys!.topic) return;
    if (_seenEventIds.contains(event.id)) return;

    List<ShareUpdate>? updates;
    try {
      if (event.kind == shareLastKnownKind) {
        updates = (await decryptShareSnapshot(
          payload: event.content,
          recipientSecretKey: _keys!.recipientSecretKey,
          publisherPublicKey: _link!.publisherPublicKey,
        )).updates;
      } else {
        updates = [
          await decryptShareUpdate(
            payload: event.content,
            recipientSecretKey: _keys!.recipientSecretKey,
            publisherPublicKey: _link!.publisherPublicKey,
          ),
        ];
      }
    } on Object {
      // Remember malformed events too, unless ingress was discarded.
    }
    // A renewal must not lose an unrepeatable event already admitted. A stop
    // or rejection, unlike a socket change, invalidates even in-flight work.
    if (ingress.discarded || !_seenEventIds.add(event.id)) return;
    if (_seenEventIds.length > _maxSeenEvents) {
      _seenEventIds.remove(_seenEventIds.first);
    }
    if (updates == null) return;

    try {
      _acceptUpdates(updates);
    } on Object catch (error) {
      _log('Viewer update failed: ${error.runtimeType}');
    }
  }

  void _acceptUpdates(List<ShareUpdate> updates) {
    final firstPosition = _track.isEmpty;
    final wasFinished = _trackState.finished;
    final now = DateTime.now().toUtc();
    var accepted = false;
    for (final update in updates) {
      if (_trackState.add(update, now: now) == ViewerUpdateResult.accepted) {
        accepted = true;
      }
    }
    if (_trackState.finished && !wasFinished) {
      _terminalRelayTimer = Timer(_terminalRelayGrace, () {
        // Already admitted frames can finish validation; only page disposal
        // invalidates them. The final track and map remain available.
        _closeRelayTransport();
        _renderStatus();
      });
    }
    // An ended share can repeat its final position without adding a point.
    if (!accepted) {
      if (_trackState.finished != wasFinished) _renderTelemetry();
      return;
    }
    if (firstPosition) _ensureMap();
    final track = _track;
    final latest = track.last;
    _latestStatus = latest.status;
    _renderTelemetry();
    _renderTrack(track, latest);
    _follow(latest);
    if (firstPosition) {
      _loading.setAttribute('hidden', '');
      _followButton.disabled = false;
      if (!_trackState.finished) {
        _clock = Timer.periodic(const Duration(seconds: 1), (_) {
          _renderClock();
        });
      }
      _log('Track rendered');
      // Leaflet already has the path and puck; basemap I/O is independent.
      _installTiles();
    }
  }

  void _handleRelayClosed(String url, String reason) {
    final summary = reason.length > 160 ? reason.substring(0, 160) : reason;
    if (isPermanentRelayClosure(reason)) {
      _rejectRelay(url, summary);
      return;
    }

    _relayMessages[url] = summary;
    _closeRelay(url);
    _setRelay(url, false);
    _scheduleReconnect(url);
  }

  void _ensureMap() {
    if (_map != null) return;
    final track = _track;
    final latest = track.last;
    final animate = !_reducedMotion;
    final map = _map = _createMap(
      'map',
      <String, Object>{
        'zoomControl': true,
        'trackResize': !_mobileViewer,
        'preferCanvas': true,
        'maxZoom': 19,
        'zoomAnimation': animate,
        'fadeAnimation': animate,
        'markerZoomAnimation': animate,
        'inertia': animate,
      }.jsify()!,
    ).setView(_latLng(latest), 16);
    map.attributionControl.setPosition('bottomleft');
    map.on(
      'dragstart',
      ((JSAny? _) {
        if (_following) {
          _following = false;
          _renderButtons();
        }
      }).toJS,
    );
    _log('Leaflet map created');

    if (!_compactLandscape && track.length > 1) {
      map.fitBounds(
        <JSAny>[for (final point in track) _latLng(point)].toJS,
        <String, Object>{
          'padding': [48, 48],
          'maxZoom': 16,
          if (!animate) 'animate': false,
        }.jsify()!,
      );
    }
    if (_mobileViewer) {
      _observeMapSize(map);
      map.on(
        'zoomend',
        ((JSAny? _) {
          // A zoom in flight can restore its old center after a resize.
          if (_track.lastOrNull case final latest?) {
            _follow(latest, animate: false);
          }
        }).toJS,
      );
    }
  }

  void _observeMapSize(LeafletMap map) {
    final container = _element('map');
    (int, int) size() => (container.clientWidth, container.clientHeight);
    var previous = size();
    _mapResizeObserver = web.ResizeObserver(
      ((JSArray<web.ResizeObserverEntry> _, web.ResizeObserver _) {
        final current = size();
        if (current == previous) return;
        previous = current;
        final latest = _following && !_trackState.finished
            ? _track.lastOrNull
            : null;
        // The map can change size independently of window resize as browser
        // chrome moves; keep a manually panned view in place.
        map.invalidateSize(
          <String, Object>{
            'pan': latest == null,
            'debounceMoveend': true,
          }.jsify()!,
        );
        if (latest != null) {
          map.panTo(
            _latLng(latest),
            <String, Object>{'animate': false}.jsify()!,
          );
        }
      }).toJS,
    )..observe(container);
  }

  void _installTiles() {
    final map = _map;
    if (map == null || !_tiles || _tileLayer != null) return;
    final generation = ++_tileGeneration;
    void reportAvailability(bool unavailable) {
      if (generation != _tileGeneration) return;
      if (unavailable) {
        _mapUnavailable.removeAttribute('hidden');
      } else {
        _mapUnavailable.setAttribute('hidden', '');
      }
    }

    try {
      _tileLayer = _createTileLayer(
        map,
        _tileUrlTemplate,
        reportAvailability.toJS,
      );
      _tileLayer!.addTo(map);
    } on Object {
      // The route and controls must remain usable without the renderer.
      _removeTiles();
      _mapUnavailable.removeAttribute('hidden');
      _log('Basemap initialization failed');
      return;
    }
    _log('Basemap requested');
  }

  void _removeTiles() {
    _tileGeneration++;
    _mapUnavailable.setAttribute('hidden', '');
    final layer = _tileLayer;
    _tileLayer = null;
    if (layer != null) _map?.removeLayer(layer);
  }

  void _renderTrack(List<SharePosition> points, SharePosition latest) {
    final map = _map;
    if (map == null) return;
    final track = reduceTrackForDisplay(points);
    for (final layer in _lineLayers) {
      map.removeLayer(layer);
    }
    _lineLayers.clear();

    for (final segment in _segments(track)) {
      final coordinates = <JSAny>[
        for (final point in segment.points) _latLng(point),
      ].toJS;
      final casing = _createPolyline(
        coordinates,
        <String, Object>{
          'color': '#183c35',
          'weight': 6,
          'opacity': .78,
          'lineCap': 'round',
          'lineJoin': 'round',
          if (segment.status == SharePointStatus.signalLost)
            'dashArray': '8 12',
        }.jsify()!,
      ).addTo(map);
      final line = _createPolyline(
        coordinates,
        <String, Object>{
          'color': switch (segment.status) {
            SharePointStatus.active => '#64FFDA',
            SharePointStatus.paused => '#73BDAD',
            SharePointStatus.signalLost => '#E1AB65',
          },
          'weight': 4,
          'lineCap': 'round',
          'lineJoin': 'round',
          if (segment.status == SharePointStatus.signalLost)
            'dashArray': '8 12',
        }.jsify()!,
      ).addTo(map);
      _lineLayers
        ..add(casing)
        ..add(line);
    }

    final marker = _positionMarker;
    if (marker == null) {
      final icon = _createDivIcon(
        <String, Object>{
          'className': 'location-puck',
          'iconSize': [18, 18],
          'iconAnchor': [9, 9],
        }.jsify()!,
      );
      _positionMarker = _createMarker(
        _latLng(latest),
        <String, Object>{
          'icon': icon,
          'interactive': false,
          'keyboard': false,
        }.jsify()!,
      ).addTo(map);
    } else {
      marker.setLatLng(_latLng(latest));
    }
    final destination = viewerDirectionsUri(_userAgent, latest);
    if (destination != null) {
      _directions.setAttribute('href', destination.toString());
      if (destination.scheme == 'https') {
        _directions.setAttribute('target', '_blank');
      }
      _directions.removeAttribute('hidden');
    }
  }

  List<_Segment> _segments(List<SharePosition> points) {
    if (points.length < 2) return const [];
    final segments = <_Segment>[];
    var status = points[1].status;
    var positions = <SharePosition>[points[0], points[1]];
    for (var i = 2; i < points.length; i++) {
      final point = points[i];
      if (point.status == status) {
        positions.add(point);
      } else {
        segments.add(_Segment(status, positions));
        status = point.status;
        positions = [points[i - 1], point];
      }
    }
    segments.add(_Segment(status, positions));
    return segments;
  }

  void _follow(SharePosition point, {bool force = false, bool animate = true}) {
    final map = _map;
    if (map == null || (!force && (!_following || _trackState.finished))) {
      return;
    }
    final coordinate = _latLng(point);
    if (!force &&
        !_compactLandscape &&
        map.getBounds().pad(-.22).contains(coordinate)) {
      return;
    }
    map.panTo(
      coordinate,
      <String, Object>{
        'animate': animate && !_reducedMotion,
        'duration': .35,
      }.jsify()!,
    );
  }

  void _toggleTiles() {
    _tiles = !_tiles;
    if (_tiles) {
      _installTiles();
    } else {
      _removeTiles();
    }
    _renderButtons();
  }

  void _resumeFollowing() {
    if (!_trackState.finished) _following = true;
    _renderButtons();
    final latest = _track.lastOrNull;
    if (latest != null) _follow(latest, force: true);
  }

  void _setRelay(String url, bool connected) {
    if (_relayUp[url] == connected) return;
    _relayUp[url] = connected;
    if (connected) _log('Relay connected: $url');
    _renderStatus();
  }

  void _renderTelemetry() {
    final hasPosition = _trackState.lastFixAt != null;
    final distance = _trackState.distanceMeters;
    final elapsed = _trackState.elapsed;
    final startedAt = _trackState.startedAt;
    // Keep the placeholders until the first accepted position supplies totals.
    if (hasPosition) {
      _distanceElement.textContent = distance < 1000
          ? '${distance.round()} m'
          : '${(distance / 1000).toStringAsFixed(2)} km';
      _durationElement.textContent = _formatActivityDuration(elapsed);
    }
    final pace = formatViewerPace(distanceMeters: distance, elapsed: elapsed);
    _paceElement.textContent = pace == '--:--' ? '—' : pace;
    if (pace != '--:--') _element('pace-unit').removeAttribute('hidden');
    _speedElement.textContent = elapsed.inSeconds > 0
        ? (distance / elapsed.inSeconds * 3.6).toStringAsFixed(2)
        : '—';
    if (elapsed.inSeconds > 0) _element('speed-unit').removeAttribute('hidden');
    final started = startedAt?.toLocal();
    _startedElement.textContent = started == null
        ? '—'
        : '${started.hour.toString().padLeft(2, '0')}:'
              '${started.minute.toString().padLeft(2, '0')}';

    final note =
        !_trackState.finished && _latestStatus == SharePointStatus.signalLost
        ? 'GPS signal unavailable'
        : null;
    _setText(_activityNote, note ?? '');
    if (note == null) {
      _activityNote.setAttribute('hidden', '');
    } else {
      _activityNote.removeAttribute('hidden');
    }
    if (_trackState.finished) {
      _clock?.cancel();
      _clock = null;
      // A late observer can receive the end flag without a usable position.
      _loading.setAttribute('hidden', '');
      if (hasPosition) {
        _shareEnded.setAttribute('hidden', '');
        _mapActions.removeAttribute('hidden');
      } else {
        _shareEnded.removeAttribute('hidden');
        _mapActions.setAttribute('hidden', '');
      }
      _renderButtons();
    }
    _renderClock();
  }

  void _renderClock() {
    final now = DateTime.now().toUtc();
    final elapsed = viewerDisplayedElapsed(
      now: now,
      startedAt: _trackState.startedAt,
      lastFixAt: _trackState.lastFixAt,
      status: _latestStatus,
      finished: _trackState.finished,
      previous: _lastDisplayedElapsed,
    );
    if (elapsed != null) {
      _lastDisplayedElapsed = elapsed;
      final (hours, minutes, seconds) = _activityDurationParts(elapsed);
      _setText(_elapsedHours, hours);
      _setText(_elapsedMinutes, minutes);
      _setText(_elapsedSeconds, seconds);
    }
    _renderStatus(now);
  }

  String _formatActivityDuration(Duration duration) {
    final (hours, minutes, seconds) = _activityDurationParts(duration);
    return '$hours$minutes$seconds';
  }

  (String, String, String) _activityDurationParts(Duration duration) {
    final safe = duration.isNegative ? Duration.zero : duration;
    String two(int value) => value.toString().padLeft(2, '0');
    return (
      safe.inHours == 0 ? '' : '${two(safe.inHours)}h',
      '${two(safe.inMinutes.remainder(60))}m',
      '${two(safe.inSeconds.remainder(60))}s',
    );
  }

  void _setText(web.HTMLElement element, String text) {
    if (element.textContent != text) element.textContent = text;
  }

  void _setFreshness(String label, String announcement) {
    _setText(_freshness, label);
    _setText(_freshnessAnnouncement, announcement);
  }

  void _renderStatus([DateTime? now]) {
    final age = viewerFixAge(
      _trackState.lastFixAt,
      now ?? DateTime.now().toUtc(),
    );
    var label = 'WAITING';
    var announcement = 'Waiting for position';
    var live = false;
    var warning = false;
    if (!_fatal.hasAttribute('hidden')) {
      label = 'UNAVAILABLE';
      announcement = 'Share unavailable';
    } else if (!_passwordPrompt.hasAttribute('hidden')) {
      label = 'LOCKED';
      announcement = 'Share is password protected';
    } else if (_trackState.finished) {
      // No age counter once it is over: it would only invite the observer to
      // wait for a position that is never coming.
      label = 'ENDED';
      announcement = 'Share ended';
    } else if (_latestStatus == SharePointStatus.paused) {
      label = 'PAUSED';
      announcement = age != null && age >= viewerStaleAfter
          ? 'Tracking paused; last position is stale'
          : 'Tracking paused';
      warning = true;
    } else if (_latestStatus == SharePointStatus.signalLost) {
      label = 'SIGNAL LOST';
      announcement = 'GPS signal lost';
      warning = true;
    } else if (age != null) {
      if (age < viewerStaleAfter) {
        label = 'LIVE';
        announcement = 'Tracking live';
        live = true;
      } else if (age.inMinutes < 1) {
        label = '${age.inSeconds}S AGO';
      } else if (age.inHours < 1) {
        label = '${age.inMinutes} MIN AGO';
      } else {
        label = '${age.inHours} H AGO';
      }
      if (!live) announcement = 'Last position is stale';
    }
    _setFreshness(label, announcement);
    _liveBadge.classList.toggle('live', live);
    _liveBadge.classList.toggle('warning', warning);
    final connected = _relayUp.values.where((value) => value).length;
    final rejected = _rejectedRelays.length;
    _setText(
      _relays,
      rejected == 0
          ? '$connected/${_relayUp.length} relays'
          : '$connected/${_relayUp.length} relays · $rejected rejected',
    );
    _relays.title = _relayMessages.entries
        .map((entry) => '${entry.key}: ${entry.value}')
        .join('\n');
  }

  void _renderButtons() {
    _mapButton
      ..classList.toggle('active', _tiles)
      ..setAttribute('aria-pressed', '$_tiles');
    _mapButton.querySelector('.action-label')?.textContent = _tiles
        ? 'Map on'
        : 'Map off';
    final ended = _trackState.finished;
    _followButton.classList.toggle('active', !ended && _following);
    if (ended) {
      _followButton.removeAttribute('aria-pressed');
    } else {
      _followButton.setAttribute('aria-pressed', '$_following');
    }
    _followButton.querySelector('.action-label')?.textContent = ended
        ? 'Recenter'
        : _following
        ? 'Following'
        : 'Follow';
  }

  void _showFatal(
    String title, {
    String detail =
        'Open the complete share link, including everything after the #.',
  }) {
    _loading.setAttribute('hidden', '');
    _fatalTitle.textContent = title;
    _fatalDetail.textContent = detail;
    _fatal.removeAttribute('hidden');
    _renderStatus();
  }

  void _log(String message) {
    web.console.info(
      '[Furtive Leaflet +${_startup.elapsedMilliseconds}ms] $message'.toJS,
    );
  }

  web.HTMLElement _element(String id) =>
      web.document.getElementById(id)! as web.HTMLElement;

  web.HTMLButtonElement _button(String id) =>
      web.document.getElementById(id)! as web.HTMLButtonElement;

  JSArray<JSNumber> _latLng(SharePosition point) =>
      <JSNumber>[point.latitude.toJS, point.longitude.toJS].toJS;
}

class _Segment {
  const _Segment(this.status, this.points);
  final SharePointStatus status;
  final List<SharePosition> points;
}
