import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:wall_clock/wall_clock.dart';
import 'package:diagnostics/diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:activities/activities.dart';
import 'package:recording_session/recording_session.dart';
import 'package:furtive_share/furtive_share.dart';
import 'package:nostr/nostr.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const shareViewerUrl = String.fromEnvironment(
  'SHARE_VIEWER_URL',
  defaultValue: defaultShareViewerUrl,
);
const _shareRelayConfig = String.fromEnvironment(
  'SHARE_RELAYS',
  defaultValue: defaultShareRelayConfig,
);

enum LiveShareStatus { idle, starting, active }

class LiveShareState {
  const LiveShareState({
    this.status = LiveShareStatus.idle,
    this.link,
    this.connectedRelays = 0,
    this.totalRelays = 0,
    this.rejectedRelays = 0,
    this.everConnected = false,
    this.error,
  });

  final LiveShareStatus status;
  final String? link;
  final int connectedRelays;
  final int totalRelays;
  final int rejectedRelays;

  /// Whether any relay connection has opened since the share started.
  ///
  /// Separate from [connectedRelays] because zero connections means two
  /// different things to whoever is watching: a link that has never reached
  /// anyone, and one that was live a moment ago. Only the second is
  /// reconnecting.
  final bool everConnected;
  final String? error;

  bool get isActive => status == LiveShareStatus.active;
  bool get isStarting => status == LiveShareStatus.starting;
}

abstract interface class LiveShareRelay {
  Stream<String> get messages;
  void send(String message);
  Future<void> close();
}

typedef LiveShareRelayConnector = Future<LiveShareRelay> Function(String url);
typedef LiveShareUpdateEncryptor =
    Future<String> Function({
      required ShareUpdate update,
      required String publisherSecretKey,
      required String recipientPublicKey,
    });
typedef LiveShareSnapshotEncryptor =
    Future<String> Function({
      required ShareSnapshot snapshot,
      required String publisherSecretKey,
      required String recipientPublicKey,
    });

class WebSocketLiveShareRelay implements LiveShareRelay {
  WebSocketLiveShareRelay._(this._channel);

  final WebSocketChannel _channel;

  static Future<LiveShareRelay> connect(
    String url, {
    Duration connectTimeout = const Duration(seconds: 10),
  }) async {
    final uri = Uri.parse(url);
    final client = HttpClient();
    final channel = IOWebSocketChannel.connect(uri, customClient: client);
    try {
      await channel.ready.timeout(connectTimeout);
      return WebSocketLiveShareRelay._(channel);
    } on TimeoutException {
      // Closing the sink alone cannot interrupt a stalled HTTP upgrade.
      unawaited(channel.sink.close().catchError((Object _) {}));
      rethrow;
    } finally {
      // Successfully upgraded sockets are already detached from the client.
      client.close(force: true);
    }
  }

  @override
  Stream<String> get messages =>
      _channel.stream.where((value) => value is String).cast<String>();

  @override
  void send(String message) => _channel.sink.add(message);

  @override
  Future<void> close() => _channel.sink.close();
}

class LiveShareCubit extends Cubit<LiveShareState> {
  LiveShareCubit({
    required RecordingSession recording,
    LiveShareRelayConnector? relayConnector,
    Clock? clock,
    Random? random,
    Duration publishFlushTimeout = const Duration(seconds: 5),
    LiveShareUpdateEncryptor encryptUpdate = encryptShareUpdate,
    LiveShareSnapshotEncryptor encryptSnapshot = encryptShareSnapshot,
    String viewerBase = shareViewerUrl,
    List<String>? relayUrls,
  }) : _recording = recording,
       _connectRelay = relayConnector ?? WebSocketLiveShareRelay.connect,
       _connectRelayOnStop =
           relayConnector ??
           ((url) => WebSocketLiveShareRelay.connect(
             url,
             connectTimeout: publishFlushTimeout,
           )),
       _clock = clock ?? const SystemClock(),
       _random = random ?? Random.secure(),
       _publishFlushTimeout = publishFlushTimeout,
       _encryptUpdate = encryptUpdate,
       _encryptSnapshot = encryptSnapshot,
       viewerBase = viewerBase.trim(),
       relayUrls = List.unmodifiable(
         (relayUrls ??
                 _shareRelayConfig
                     .split(',')
                     .map((relay) => relay.trim())
                     .where((relay) => relay.isNotEmpty))
             .toSet(),
       ),
       super(const LiveShareState()) {
    _recordingSubscription = _recording.watch().listen(_onRecordingState);
  }

  static const liveCadence = Duration(seconds: 10);
  static const snapshotCadence = Duration(seconds: 30);
  static const shareLifetime = Duration(hours: 12);
  // The viewer discards locations stamped more than two minutes in the future.
  static const _viewerFutureSkew = Duration(minutes: 2);
  static const _relayCleanupTimeout = Duration(seconds: 1);
  static final _unsafeRelayReasonCharacters = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]',
  );

  final RecordingSession _recording;
  final LiveShareRelayConnector _connectRelay;
  final LiveShareRelayConnector _connectRelayOnStop;
  final Clock _clock;
  final Random _random;
  final Duration _publishFlushTimeout;
  final LiveShareUpdateEncryptor _encryptUpdate;
  final LiveShareSnapshotEncryptor _encryptSnapshot;
  final String viewerBase;
  final List<String> relayUrls;

  late final StreamSubscription<RecordingState> _recordingSubscription;
  final Map<String, LiveShareRelay> _relays = {};
  final Map<String, StreamSubscription<String>> _relaySubscriptions = {};
  final Map<String, Timer> _reconnectTimers = {};
  final Map<String, int> _reconnectAttempts = {};
  final Set<String> _rejectedRelays = {};
  _LiveShareSession? _session;
  Timer? _expiryTimer;
  Future<void> _publishQueue = Future.value();
  Future<void>? _closing;
  int _generation = 0;
  String? _trackedStartingActivityId;
  bool _startingActivityEnded = false;

  late final bool isConfigured = _validateConfiguration();

  bool _validateConfiguration() {
    try {
      ShareLink(
        publisherPublicKey: '0' * 64,
        shareSecret: Uint8List(32),
        relays: relayUrls,
      ).toUri(viewerBase);
      return true;
    } on Object {
      return false;
    }
  }

  /// Creates a share link, or returns null if the start was cancelled.
  Future<String?> start({String? password}) async {
    if (_closing != null || isClosed) return null;
    if (state.isActive) {
      if (_session?.finishing != true) return state.link;
      // A new share takes priority over a still-unconfirmed stop.
      unawaited(_teardown());
    }
    if (!isConfigured) {
      throw StateError(
        'Live sharing is not configured in this build '
        '(SHARE_VIEWER_URL and SHARE_RELAYS).',
      );
    }

    final generation = ++_generation;
    _trackedStartingActivityId = _recording.state.activity?.id;
    _startingActivityEnded = false;

    bool cancelled() {
      if (_closing != null ||
          isClosed ||
          _generation != generation ||
          _startingActivityEnded) {
        return true;
      }
      final tracked = _trackedStartingActivityId;
      if (tracked != null && _recording.state.activity?.id != tracked) {
        emit(const LiveShareState());
        return true;
      }
      return false;
    }

    emit(
      LiveShareState(
        status: LiveShareStatus.starting,
        totalRelays: relayUrls.length,
      ),
    );
    try {
      final secret = Uint8List.fromList(
        List<int>.generate(32, (_) => _random.nextInt(256)),
      );
      final derived = password == null
          ? deriveShareKeys(shareSecret: secret)
          : await compute(_derivePasswordProtectedKeys, (
              secret: secret,
              password: password,
            ));
      if (cancelled()) return null;
      final publisher = Keys.generate();
      final link = ShareLink(
        publisherPublicKey: publisher.public,
        shareSecret: secret,
        relays: relayUrls,
        passwordProtected: password != null,
      ).toUri(viewerBase);
      final session = _session = _LiveShareSession(
        publisher: publisher,
        recipientPublicKey: derived.recipientPublicKey,
        topic: derived.topic,
        expiresAt: _clock.nowUtc().add(shareLifetime),
      );
      _expiryTimer = Timer(shareLifetime, () {
        if (_session == session) unawaited(_teardown());
      });
      _bindActivity(session, _recording.state);
      emit(
        LiveShareState(
          status: LiveShareStatus.active,
          link: link,
          totalRelays: relayUrls.length,
        ),
      );
      for (final relay in relayUrls) {
        unawaited(_openRelay(session, relay));
      }
      _onRecordingState(_recording.state);
      return link;
    } on Object catch (error, trace) {
      if (cancelled()) return null;
      logs.severe('Start live share', error: error, trace: trace);
      if (_session != null) unawaited(_teardown());
      emit(
        LiveShareState(totalRelays: relayUrls.length, error: error.toString()),
      );
      rethrow;
    }
  }

  /// Ends the share, telling observers before the sockets close.
  Future<void> stop() {
    if (_closing case final closing?) return closing;
    final session = _session;
    if (session == null) return _teardown();
    return session.stopping ??= _stopSession(session);
  }

  Future<void> _stopSession(_LiveShareSession session) async {
    try {
      await _notifyEnd(session);
    } finally {
      // An expired share may already have torn itself down while flushing.
      if (_session == session) await _teardown();
    }
  }

  /// Publishes the final live update and snapshot and gives each relay time
  /// to confirm both, within the same budget as the publish queue.
  ///
  /// Without this the end of a share is indistinguishable from a phone that ran
  /// out of battery: the publisher stops and the observer keeps watching a
  /// counter climb. The snapshot is refreshed too, so somebody opening the link
  /// afterwards reads "ended" instead of waiting for a position that will never
  /// come.
  Future<void> _notifyEnd(_LiveShareSession session) async {
    session.finishing = true;
    session.pauseHeartbeat?.cancel();
    if (session.history.isEmpty || _expireIfNeeded(session, _clock.nowUtc())) {
      return;
    }
    final delivery = session.terminalDelivery = _TerminalDelivery(
      relayUrls.where((url) => !_rejectedRelays.contains(url)),
    );
    final last = session.history.last;
    final endTime = session.lastRecordingPaused == true
        ? _transitionTime(session)
        : last.position.time;
    _queueUpdate(session, _retimeUpdate(last, endTime, finished: true));
    final published = _publishQueue;
    Future<void> reconnect(String url) async {
      LiveShareRelay? relay;
      StreamSubscription<String>? subscription;
      try {
        relay = await _connectRelayOnStop(url);
        await Future.any([published, delivery.interrupted.future]);
        if (delivery.closed ||
            delivery.frames.length != 2 ||
            _session != session ||
            _expireIfNeeded(session, _clock.nowUtc())) {
          return;
        }
        // Keep these sockets out of _relays: only the terminal frames, never
        // an older queued update or a catch-up snapshot, can reach them.
        subscription = relay.messages.listen(
          (message) => _onRelayMessage(session, url, message),
          onError: (Object _) => delivery.settle(url, 'no answer'),
          onDone: () => delivery.settle(url, 'no answer'),
          cancelOnError: true,
        );
        for (final frame in delivery.frames) {
          relay.send(frame);
        }
        await delivery.results[url]!.done.future;
      } on Object {
        delivery.settle(url, 'no answer');
      } finally {
        await Future.wait([
          if (subscription != null)
            _cleanupRelay(subscription.cancel, 'cancel terminal subscription'),
          if (relay != null) _cleanupRelay(relay.close, 'close terminal relay'),
        ]);
      }
    }

    try {
      for (final url in delivery.results.keys) {
        if (!_relays.containsKey(url)) unawaited(reconnect(url));
      }
      final flush = Future.wait([
        published,
        for (final result in delivery.results.values) result.done.future,
      ], eagerError: true).then<void>((_) {});
      await Future.any([flush, delivery.interrupted.future]).timeout(
        _publishFlushTimeout,
        onTimeout: () {
          logs.warning('Timed out flushing the final live share update');
        },
      );
    } finally {
      delivery.close();
      session.terminalDelivery = null;
    }
  }

  /// Detaches all state before waiting on cleanup, so the futures below
  /// cannot touch a subsequent session.
  Future<void> _teardown() async {
    _generation++;
    _session?.pauseHeartbeat?.cancel();
    _session?.terminalDelivery?.close();
    _session = null;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    _publishQueue = Future.value();
    for (final timer in _reconnectTimers.values) {
      timer.cancel();
    }
    _reconnectTimers.clear();
    final subscriptions = _relaySubscriptions.values.toList();
    _relaySubscriptions.clear();
    final relays = _relays.values.toList();
    _relays.clear();
    _rejectedRelays.clear();
    _reconnectAttempts.clear();
    if (!isClosed) emit(const LiveShareState());
    await Future.wait([
      for (final subscription in subscriptions)
        _cleanupRelay(subscription.cancel, 'cancel relay subscription'),
      for (final relay in relays) _cleanupRelay(relay.close, 'close relay'),
    ]);
  }

  Future<void> _cleanupRelay(
    Future<void> Function() action,
    String description,
  ) async {
    try {
      await action().timeout(_relayCleanupTimeout);
    } on Object catch (error, trace) {
      logs.warning('Live share: $description', error: error, trace: trace);
    }
  }

  bool _expireIfNeeded(_LiveShareSession session, DateTime now) {
    if (session.expiresAt.isAfter(now)) return false;
    // A final update would already have expired.
    if (_session == session) unawaited(_teardown());
    return true;
  }

  void clearError() {
    if (state.error == null) return;
    emit(
      LiveShareState(
        status: state.status,
        link: state.link,
        connectedRelays: state.connectedRelays,
        totalRelays: state.totalRelays,
        rejectedRelays: state.rejectedRelays,
        everConnected: state.everConnected,
      ),
    );
  }

  Future<void> _openRelay(_LiveShareSession session, String url) async {
    if (_session != session ||
        _expireIfNeeded(session, _clock.nowUtc()) ||
        session.finishing ||
        _relays.containsKey(url)) {
      return;
    }
    LiveShareRelay? openedRelay;
    try {
      final relay = await _connectRelay(url);
      openedRelay = relay;
      if (_session != session ||
          _expireIfNeeded(session, _clock.nowUtc()) ||
          session.finishing ||
          _relays.containsKey(url)) {
        await _cleanupRelay(relay.close, 'close unused relay');
        return;
      }
      _relays[url] = relay;
      _reconnectAttempts[url] = 0;
      _relaySubscriptions[url] = relay.messages.listen(
        (message) {
          if (_session == session && identical(_relays[url], relay)) {
            _onRelayMessage(session, url, message);
          }
        },
        onError: (Object error, StackTrace trace) {
          if (!session.finishing) {
            logs.warning(
              'Live share relay disconnected: $url',
              error: error,
              trace: trace,
            );
          }
          _relayClosed(session, url, relay);
        },
        onDone: () => _relayClosed(session, url, relay),
        cancelOnError: true,
      );
      _emitRelayHealth();
      if (session.history.isNotEmpty) {
        await _publishSnapshot(session, onlyRelay: relay);
      }
    } on Object catch (error, trace) {
      logs.warning(
        'Live share relay connection failed: $url',
        error: error,
        trace: trace,
      );
      if (openedRelay != null) {
        unawaited(_removeRelay(session, url, openedRelay));
      }
      _scheduleReconnect(session, url);
    }
  }

  void _onRelayMessage(_LiveShareSession session, String url, String raw) {
    if (_session != session || raw.length > 64 * 1024) return;
    try {
      final message = Message.deserialize(raw);
      // A NIP-42 challenge does not by itself refuse anonymous publishing.
      if (message.messageType != MessageType.ok) return;
      final result = message.message as CommandResult;
      if (session.finishing) {
        session.terminalDelivery?.acknowledge(url, result);
        return;
      }
      if (result.status || result.message.startsWith('duplicate:')) return;
      final reason = result.message.toLowerCase();
      if (reason.contains('restricted') ||
          reason.contains('auth-required') ||
          reason.contains('blocked')) {
        _rejectRelay(session, url, 'Relay rejected anonymous publishing: $url');
      } else {
        final sanitized = result.message.replaceAll(
          _unsafeRelayReasonCharacters,
          '',
        );
        final displayReason = String.fromCharCodes(sanitized.runes.take(120));
        _emitRelayHealth(error: 'Relay rejected an update: $displayReason');
      }
    } on Object {
      // A relay is untrusted and may send unrelated or malformed frames.
    }
  }

  void _rejectRelay(_LiveShareSession session, String url, String error) {
    final relay = _relays[url];
    if (relay == null) return;
    _rejectedRelays.add(url);
    unawaited(_removeRelay(session, url, relay));
    _emitRelayHealth(error: error);
  }

  void _relayClosed(
    _LiveShareSession session,
    String url,
    LiveShareRelay relay,
  ) {
    if (_session != session || !identical(_relays[url], relay)) return;
    session.terminalDelivery?.settle(url, 'no answer');
    unawaited(_removeRelay(session, url, relay));
    _scheduleReconnect(session, url);
  }

  Future<void> _removeRelay(
    _LiveShareSession session,
    String url,
    LiveShareRelay relay,
  ) async {
    if (_session != session || !identical(_relays[url], relay)) return;
    _relays.remove(url);
    final subscription = _relaySubscriptions.remove(url);
    await Future.wait([
      if (subscription != null)
        _cleanupRelay(subscription.cancel, 'cancel relay subscription'),
      _cleanupRelay(relay.close, 'close relay'),
    ]);
  }

  void _scheduleReconnect(_LiveShareSession session, String url) {
    if (_session != session ||
        _expireIfNeeded(session, _clock.nowUtc()) ||
        _relays.containsKey(url) ||
        _rejectedRelays.contains(url) ||
        _reconnectTimers.containsKey(url)) {
      return;
    }
    _emitRelayHealth();
    if (session.finishing) return;
    final attempt = (_reconnectAttempts[url] ?? 0) + 1;
    _reconnectAttempts[url] = attempt;
    const delays = [1, 2, 4, 8, 16, 30];
    final delay = delays[(attempt - 1).clamp(0, delays.length - 1)];
    _reconnectTimers[url] = Timer(Duration(seconds: delay), () {
      if (_session != session) return;
      _reconnectTimers.remove(url);
      unawaited(_openRelay(session, url));
    });
  }

  /// Binds an armed share to the recording it will follow.
  ///
  /// Skips whatever is already recorded: an observer joining a run in progress
  /// wants the current position, not the whole track replayed at cadence.
  void _bindActivity(_LiveShareSession session, RecordingState recording) {
    final activity = recording.activity;
    if (activity == null || session.activityId != null) return;
    session
      ..activityId = activity.id
      ..processedPointCount = activity.points.isEmpty
          ? 0
          : activity.points.length - 1;
    for (final point in activity.points.reversed) {
      if (point.status == ActivityPointStatusEntity.active) {
        session.lastActivePoint = point;
        break;
      }
    }
  }

  void _onRecordingState(RecordingState recording) {
    final session = _session;
    if (session == null) {
      if (state.isStarting) {
        final activityId = recording.activity?.id;
        final tracked = _trackedStartingActivityId;
        if (tracked == null) {
          _trackedStartingActivityId = activityId;
        } else if (activityId != tracked) {
          _startingActivityEnded = true;
          _generation++;
          emit(const LiveShareState());
        }
      }
      return;
    }
    if (session.finishing) return;
    final activity = recording.activity;

    // Armed and waiting: the absence of a recording is the normal state here,
    // not a reason to end the share.
    if (session.activityId == null) {
      if (activity == null) return;
      _bindActivity(session, recording);
    }
    if (activity == null || activity.id != session.activityId) {
      unawaited(stop());
      return;
    }
    final resumed = session.lastRecordingPaused == true && !recording.isPaused;
    session.lastRecordingPaused = recording.isPaused;
    if (resumed) {
      session.pauseHeartbeat?.cancel();
      session.pauseHeartbeat = null;
      session.publishNextActive = true;
    }
    if (activity.points.length > session.processedPointCount) {
      final start = session.processedPointCount;
      session.processedPointCount = activity.points.length;
      for (var index = start; index < activity.points.length; index++) {
        final point = activity.points[index];
        if (point.status == ActivityPointStatusEntity.paused) {
          // Batching can put paused fixes in an already-resumed state.
          session.publishNextActive = true;
          continue;
        }
        final isActive = point.status == ActivityPointStatusEntity.active;
        if (isActive &&
            (!recording.isPaused || session.pauseHeartbeat == null)) {
          session.lastActivePoint = point;
        }
        if (recording.isPaused) continue;

        final resumedAt = recording.lastResumedAt;
        final lastLiveAt = session.lastLiveAt;
        final tooFarInFuture = point.time.isAfter(
          _clock.nowUtc().add(_viewerFutureSkew),
        );
        // The recorder, not the publisher, classifies late fixes. A fix the
        // recorder accepts with a skewed GPS clock must not sort behind the
        // resume marker or remain throttled until the GPS clock catches up.
        final sampleTime =
            tooFarInFuture ||
                (isActive &&
                    resumedAt != null &&
                    (point.time.isBefore(resumedAt) ||
                        (lastLiveAt != null &&
                            point.time.isBefore(lastLiveAt))))
            ? _transitionTime(session)
            : point.time;
        final status = _shareStatus(point.status);
        final statusChanged = status != session.lastPublishedStatus;
        final sinceLast = lastLiveAt == null
            ? null
            : sampleTime.difference(lastLiveAt);
        if (!(isActive && session.publishNextActive) &&
            !statusChanged &&
            sinceLast != null &&
            sinceLast < liveCadence) {
          continue;
        }
        if (isActive) session.publishNextActive = false;
        final partial = activity.copyWith(
          points: activity.points.take(index + 1).toList(growable: false),
        );
        _publishPoint(session, partial, point, status, sampleTime);
      }
    }

    final anchor = session.lastActivePoint;
    if (anchor == null) return;
    if (recording.isPaused) {
      if (session.pauseHeartbeat != null) return;
      _publishPoint(
        session,
        activity,
        anchor,
        SharePointStatus.paused,
        _transitionTime(session),
      );
      // No OS alarm, wake lock or location request. Only the existing share
      // cadence needs a Dart timer while the frozen fix is on screen.
      session.pauseHeartbeat = Timer.periodic(liveCadence, (_) {
        final current = _recording.state;
        if (_session != session ||
            session.finishing ||
            !current.isPaused ||
            current.activity?.id != session.activityId) {
          return;
        }
        final now = _clock.nowUtc();
        if (_expireIfNeeded(session, now)) return;
        final frozen = session.history.last;
        if (now.difference(frozen.position.time) >= liveCadence) {
          _queueUpdate(session, _retimeUpdate(frozen, now));
        }
      });
    } else if (resumed &&
        session.lastPublishedStatus == SharePointStatus.paused) {
      _publishPoint(
        session,
        activity,
        anchor,
        SharePointStatus.active,
        recording.lastResumedAt ?? _transitionTime(session),
      );
    }
  }

  DateTime _transitionTime(_LiveShareSession session) {
    final now = _clock.nowUtc();
    final last = session.lastLiveAt;
    return last != null && now.isBefore(last) ? last : now;
  }

  void _publishPoint(
    _LiveShareSession session,
    ActivityEntity activity,
    ActivityPointEntity point,
    SharePointStatus status,
    DateTime time,
  ) {
    _queueUpdate(
      session,
      ShareUpdate(
        position: SharePosition(
          time: time,
          latitude: point.position.latitude,
          longitude: point.position.longitude,
          status: status,
          elevation: point.position.elevation,
          accuracy: point.position.accuracy,
        ),
        startedAt: activity.startedAt,
        distanceMeters: activity.activeDistanceMeters,
        elapsed: activity.activeDuration,
      ),
    );
  }

  ShareUpdate _retimeUpdate(
    ShareUpdate update,
    DateTime time, {
    bool finished = false,
  }) {
    final position = update.position;
    return ShareUpdate(
      position: SharePosition(
        time: time,
        latitude: position.latitude,
        longitude: position.longitude,
        status: position.status,
        elevation: position.elevation,
        accuracy: position.accuracy,
      ),
      startedAt: update.startedAt,
      distanceMeters: update.distanceMeters,
      elapsed: update.elapsed,
      finished: finished,
    );
  }

  void _queueUpdate(_LiveShareSession session, ShareUpdate update) {
    session
      ..lastLiveAt = update.position.time
      ..lastPublishedStatus = update.position.status
      ..history.add(update);
    if (session.history.length > ShareSnapshot.maxUpdates) {
      session.history.removeAt(0);
    }
    _publishQueue = _publishQueue
        .catchError((Object error, StackTrace trace) {
          logs.warning('Live share publish', error: error, trace: trace);
        })
        .then((_) => _publishUpdate(session, update));
  }

  Future<void> _publishUpdate(
    _LiveShareSession session,
    ShareUpdate update,
  ) async {
    if (_session != session || _expireIfNeeded(session, _clock.nowUtc())) {
      return;
    }
    final content = await _encryptUpdate(
      update: update,
      publisherSecretKey: session.publisher.secret,
      recipientPublicKey: session.recipientPublicKey,
    );
    _sendEvent(
      session,
      kind: shareLiveKind,
      content: content,
      terminal: update.finished,
    );

    final sinceSnapshot = session.lastSnapshotAt == null
        ? null
        : update.position.time.difference(session.lastSnapshotAt!);
    if (update.finished ||
        sinceSnapshot == null ||
        sinceSnapshot >= snapshotCadence) {
      session.lastSnapshotAt = update.position.time;
      await _publishSnapshot(session, terminal: update.finished);
    }
  }

  Future<void> _publishSnapshot(
    _LiveShareSession session, {
    LiveShareRelay? onlyRelay,
    bool terminal = false,
  }) async {
    if (_session != session ||
        session.history.isEmpty ||
        (onlyRelay != null && session.finishing)) {
      return;
    }
    final content = await _encryptSnapshot(
      snapshot: ShareSnapshot(session.history),
      publisherSecretKey: session.publisher.secret,
      recipientPublicKey: session.recipientPublicKey,
    );
    // Catch-up is independent of the publish queue. Never let an in-flight
    // catch-up overwrite the final snapshot on this relay.
    if (onlyRelay != null && session.finishing) return;
    _sendEvent(
      session,
      kind: shareLastKnownKind,
      content: content,
      onlyRelay: onlyRelay,
      terminal: terminal,
    );
  }

  void _sendEvent(
    _LiveShareSession session, {
    required int kind,
    required String content,
    LiveShareRelay? onlyRelay,
    bool terminal = false,
  }) {
    if (_session != session) return;
    final delivery = session.terminalDelivery;
    if (terminal && (delivery == null || delivery.closed)) return;
    final now = _clock.nowUtc();
    if (_expireIfNeeded(session, now)) return;
    int? createdAt;
    if (kind == shareLastKnownKind) {
      final second = now.millisecondsSinceEpoch ~/ 1000;
      final previous = session.latestSnapshotSecond;
      // NIP-01 keeps the lowest ID on a same-second tie. The terminal
      // snapshot must replace any earlier snapshot, including relay catch-up.
      createdAt = terminal && previous != null
          ? max(second, previous + 1)
          : second;
      session.latestSnapshotSecond = max(createdAt, previous ?? createdAt);
    }
    final event = Event.from(
      kind: kind,
      content: content,
      secretKey: session.publisher.secret,
      createdAt: createdAt,
      tags: shareEventTags(
        topic: session.topic,
        expiresAt: session.expiresAt,
        now: now,
      ),
    );
    final message = event.serialize();
    if (terminal) {
      delivery!.ids.add(event.id);
      delivery.frames.add(message);
    }
    final targets = onlyRelay == null
        ? _relays.entries.toList(growable: false)
        : _relays.entries
              .where((entry) => identical(entry.value, onlyRelay))
              .toList(growable: false);
    for (final entry in targets) {
      try {
        entry.value.send(message);
      } on Object catch (error, trace) {
        if (!terminal) {
          logs.warning(
            'Live share relay send failed: ${entry.key}',
            error: error,
            trace: trace,
          );
        }
        _relayClosed(session, entry.key, entry.value);
      }
    }
  }

  void _emitRelayHealth({String? error}) {
    if (isClosed || !state.isActive) return;
    emit(
      LiveShareState(
        status: state.status,
        link: state.link,
        connectedRelays: _relays.length,
        totalRelays: relayUrls.length,
        rejectedRelays: _rejectedRelays.length,
        everConnected: state.everConnected || _relays.isNotEmpty,
        error: error,
      ),
    );
  }

  static SharePointStatus _shareStatus(ActivityPointStatusEntity status) =>
      switch (status) {
        ActivityPointStatusEntity.active => SharePointStatus.active,
        ActivityPointStatusEntity.paused => SharePointStatus.paused,
        ActivityPointStatusEntity.signalLost => SharePointStatus.signalLost,
      };

  @override
  Future<void> close() => _closing ??= Future.microtask(() async {
    // Do not initiate a network flush on disposal, but let an explicit stop
    // already in flight hand its final update to the sockets.
    final cleanup = _session?.stopping ?? _teardown();
    await Future.wait([_recordingSubscription.cancel(), cleanup]);
    await super.close();
  });
}

ShareKeys _derivePasswordProtectedKeys(
  ({Uint8List secret, String password}) input,
) => deriveShareKeys(shareSecret: input.secret, password: input.password);

class _LiveShareSession {
  _LiveShareSession({
    required this.publisher,
    required this.recipientPublicKey,
    required this.topic,
    required this.expiresAt,
  });

  final Keys publisher;
  final String recipientPublicKey;
  final String topic;
  final DateTime expiresAt;
  final List<ShareUpdate> history = [];

  /// The recording this share follows, or null while it is armed and waiting.
  ///
  /// Bound once and never rebound: the viewer's totals are deliberately
  /// monotonic, so a second recording would leave it displaying the first one's
  /// distance, duration and start time forever.
  String? activityId;

  int processedPointCount = 0;
  DateTime? lastLiveAt;
  DateTime? lastSnapshotAt;
  int? latestSnapshotSecond;
  SharePointStatus? lastPublishedStatus;
  bool? lastRecordingPaused;
  ActivityPointEntity? lastActivePoint;
  Timer? pauseHeartbeat;
  bool publishNextActive = false;

  /// Guards against a second final update: the recording stream keeps
  /// delivering while the last publication is still in flight.
  bool finishing = false;

  _TerminalDelivery? terminalDelivery;
  Future<void>? stopping;
}

/// Scoped to one stop. Only replies for the two signed terminal frames count.
class _TerminalDelivery {
  _TerminalDelivery(Iterable<String> urls)
    : results = {
        for (final url in urls)
          url: (done: Completer<void>(), accepted: <String>{}),
      };

  final Map<String, ({Completer<void> done, Set<String> accepted})> results;
  final frames = <String>[];
  final ids = <String>{};
  final interrupted = Completer<void>();

  bool get closed => interrupted.isCompleted;

  void acknowledge(String url, CommandResult reply) {
    final result = results[url];
    if (result == null ||
        result.done.isCompleted ||
        result.accepted.contains(reply.eventId) ||
        !ids.contains(reply.eventId)) {
      return;
    }
    final reason = reply.message
        .replaceAll(LiveShareCubit._unsafeRelayReasonCharacters, '')
        .trimLeft()
        .toLowerCase();
    if (reply.status || reason.startsWith('duplicate:')) {
      result.accepted.add(reply.eventId);
      if (result.accepted.length == 2) settle(url, 'accepted');
    } else {
      // Only log a recognized category. The relay can echo IDs, payloads or
      // arbitrary text in the rest of its reason.
      final prefix = reason.split(':').first;
      final category = switch (prefix) {
        'auth-required' ||
        'blocked' ||
        'error' ||
        'invalid' ||
        'mute' ||
        'pow' ||
        'rate-limited' ||
        'replaced' ||
        'restricted' => prefix,
        _ => 'unspecified',
      };
      settle(url, 'refused ($category)');
    }
  }

  void settle(String url, String outcome) {
    final result = results[url];
    if (result == null || result.done.isCompleted) return;
    result.done.complete();
    logs.info('Live share terminal relay: ${Uri.parse(url).host} $outcome');
  }

  void close() {
    if (closed) return;
    for (final url in results.keys) {
      settle(url, 'no answer');
    }
    interrupted.complete();
  }
}
