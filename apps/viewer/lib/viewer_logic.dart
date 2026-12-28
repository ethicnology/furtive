import 'dart:collection';

import 'package:furtive_share/furtive_share.dart';

const viewerMaximumUpdateAge = Duration(minutes: 15);
const viewerMaximumFutureSkew = Duration(minutes: 2);
const maxRawShareFragmentLength = ShareLink.maxFragmentLength * 3 + 16;
const viewerStaleAfter = Duration(seconds: 20);

final _androidUserAgent = RegExp(r'\bAndroid\b', caseSensitive: false);
final _appleMobileUserAgent = RegExp(
  r'\b(iPhone|iPad|iPod)\b',
  caseSensitive: false,
);

bool isViewerMobileUserAgent(String userAgent) =>
    _androidUserAgent.hasMatch(userAgent) ||
    _appleMobileUserAgent.hasMatch(userAgent);

/// A destination for the latest accepted position, if the platform is known.
Uri? viewerDirectionsUri(String userAgent, SharePosition? position) {
  if (position == null) return null;
  final android = _androidUserAgent.hasMatch(userAgent);
  if (!android && !_appleMobileUserAgent.hasMatch(userAgent)) return null;

  String coordinate(double value) {
    final fixed = value.toStringAsFixed(6);
    return fixed == '-0.000000' ? '0.000000' : fixed;
  }

  final destination =
      '${coordinate(position.latitude)},${coordinate(position.longitude)}';
  return Uri.parse(
    android
        ? 'geo:$destination?q=$destination(Furtive)'
        : 'https://maps.apple.com/?daddr=$destination',
  );
}

Duration? viewerFixAge(DateTime? lastFixAt, DateTime now) {
  if (lastFixAt == null) return null;
  final age = now.difference(lastFixAt);
  return age.isNegative ? Duration.zero : age;
}

Duration? viewerDisplayedElapsed({
  required DateTime now,
  required DateTime? startedAt,
  required DateTime? lastFixAt,
  required SharePointStatus? status,
  required bool finished,
  required Duration previous,
}) {
  if (startedAt == null || lastFixAt == null) return null;
  final advancing =
      !finished &&
      status != SharePointStatus.signalLost &&
      viewerFixAge(lastFixAt, now)! < viewerStaleAfter;
  final end = advancing && now.isAfter(lastFixAt) ? now : lastFixAt;
  final elapsed = end.difference(startedAt);
  // Ignore clock corrections while advancing, but freeze at the last actual
  // fix when continuity is lost, even if it is behind the estimate.
  return advancing && elapsed < previous ? previous : elapsed;
}

enum ViewerUpdateResult { accepted, duplicate, tooOld, tooFarInFuture }

enum RelayIngressDecision { accepted, rateLimited, queueFull }

/// Bounds work accepted from one untrusted relay.
class RelayIngressLimiter {
  RelayIngressLimiter({
    this.window = const Duration(seconds: 10),
    this.maxFramesPerWindow = 128,
    this.maxQueuedFrames = 64,
  });

  final Duration window;
  final int maxFramesPerWindow;
  final int maxQueuedFrames;

  DateTime? _windowStartedAt;
  int _framesInWindow = 0;
  int _queuedFrames = 0;

  RelayIngressDecision admit(DateTime now) {
    final startedAt = _windowStartedAt;
    if (startedAt == null ||
        now.isBefore(startedAt) ||
        now.difference(startedAt) >= window) {
      _windowStartedAt = now;
      _framesInWindow = 0;
    }
    if (_framesInWindow >= maxFramesPerWindow) {
      return RelayIngressDecision.rateLimited;
    }
    if (_queuedFrames >= maxQueuedFrames) {
      return RelayIngressDecision.queueFull;
    }
    _framesInWindow++;
    _queuedFrames++;
    return RelayIngressDecision.accepted;
  }

  void didDequeue() {
    if (_queuedFrames > 0) _queuedFrames--;
  }
}

/// A bounded FIFO for one relay, independent of its current socket.
class RelayIngressQueue<T> {
  final _limiter = RelayIngressLimiter();
  final _frames = ListQueue<T>();
  bool _draining = false;
  bool _discarded = false;

  bool get discarded => _discarded;

  RelayIngressDecision admit(T frame, DateTime now) {
    if (_discarded) throw StateError('Cannot reuse discarded relay ingress');
    final decision = _limiter.admit(now);
    if (decision == RelayIngressDecision.accepted) _frames.add(frame);
    return decision;
  }

  Future<void> drain(Future<void> Function(T) process) async {
    if (_draining || _discarded) return;
    _draining = true;
    try {
      while (_frames.isNotEmpty) {
        final frame = _frames.removeFirst();
        _limiter.didDequeue();
        await process(frame);
      }
    } finally {
      _draining = false;
    }
  }

  /// Also invalidates a frame still being processed asynchronously.
  void discard() {
    _discarded = true;
    _frames.clear();
  }
}

/// Tracks retry delays for one relay using monotonic elapsed time.
class RelayReconnectBackoff {
  static const _healthyConnectionDuration = Duration(seconds: 10);

  int _attempts = 0;
  Duration? _firstFrameAt;

  void receivedFrame(Duration now) {
    _firstFrameAt ??= now;
  }

  /// Ends an attempt without consuming a retry, e.g. on a socket renewal.
  void connectionEnded(Duration now) {
    final firstFrameAt = _firstFrameAt;
    _firstFrameAt = null;
    if (firstFrameAt != null &&
        now - firstFrameAt >= _healthyConnectionDuration) {
      _attempts = 0;
    }
  }

  /// Ends the current connection attempt and returns the next retry delay.
  Duration nextDelay(Duration now) {
    connectionEnded(now);
    const delays = [1, 2, 4, 8, 16, 30];
    return Duration(seconds: delays[(_attempts++).clamp(0, delays.length - 1)]);
  }
}

bool isPermanentRelayClosure(String message) {
  final normalized = message.toLowerCase();
  return normalized.contains('auth-required') ||
      normalized.contains('restricted') ||
      normalized.contains('blocked');
}

class ViewerTrackState {
  ViewerTrackState({this.maxRetainedPoints = 10000});

  final int maxRetainedPoints;
  final Map<String, SharePosition> _points = {};

  double distanceMeters = 0;
  Duration elapsed = Duration.zero;
  DateTime? startedAt;
  DateTime? lastFixAt;

  /// Whether the publisher said the share is over.
  ///
  /// Latched: it never reverts, because a relay replaying an older event must
  /// not resurrect a finished share.
  bool finished = false;

  List<SharePosition> get points {
    final result = _points.values.toList()
      ..sort((a, b) => a.time.compareTo(b.time));
    return result;
  }

  ViewerUpdateResult add(ShareUpdate update, {required DateTime now}) {
    // Read before every filter below. The end of a share is session state, not a
    // property of the point carrying it, and the final update deliberately
    // repeats the last known position — so the position itself is a duplicate
    // and gets dropped. Reading the flag afterwards would lose it every time.
    if (update.finished) finished = true;

    final timestamp = update.position.time.toUtc();
    final age = now.toUtc().difference(timestamp);
    if (age > viewerMaximumUpdateAge) return ViewerUpdateResult.tooOld;
    if (age < -viewerMaximumFutureSkew) {
      return ViewerUpdateResult.tooFarInFuture;
    }

    final key =
        '${timestamp.millisecondsSinceEpoch}:${update.position.status.wire}:'
        '${update.position.latitude}:${update.position.longitude}';
    if (_points.containsKey(key)) return ViewerUpdateResult.duplicate;
    _points[key] = update.position;
    if (_points.length > maxRetainedPoints) {
      final oldest = _points.entries.reduce(
        (a, b) => a.value.time.isBefore(b.value.time) ? a : b,
      );
      _points.remove(oldest.key);
    }

    if (update.distanceMeters > distanceMeters) {
      distanceMeters = update.distanceMeters;
    }
    if (update.elapsed > elapsed) elapsed = update.elapsed;
    final candidateStart = update.startedAt.toUtc();
    if (startedAt == null || candidateStart.isBefore(startedAt!)) {
      startedAt = candidateStart;
    }
    if (lastFixAt == null || timestamp.isAfter(lastFixAt!)) {
      lastFixAt = timestamp;
    }
    return ViewerUpdateResult.accepted;
  }
}

String normalizeShareFragment(String input) {
  if (input.length > maxRawShareFragmentLength) {
    throw const ShareFormatException('link fragment is too long');
  }
  var value = input.trim();
  if (value.startsWith('#')) value = value.substring(1);
  try {
    value = Uri.decodeComponent(value);
  } on FormatException {
    // ShareLink.parse reports the malformed input without guessing.
  }
  var start = 0;
  var end = value.length;
  while (start < end && value.codeUnitAt(start) == 0x2f) {
    start++;
  }
  while (start < end && value.codeUnitAt(end - 1) == 0x2f) {
    end--;
  }
  return start == end ? '' : '#${value.substring(start, end)}';
}

String shareFragmentShape(String fragment) {
  const maxSegments = 8;
  final limit = fragment.length.clamp(0, maxRawShareFragmentLength);
  final lengths = <int>[];
  var start = fragment.startsWith('#') ? 1 : 0;
  var truncated = limit < fragment.length;
  for (var i = start; i < limit; i++) {
    if (fragment.codeUnitAt(i) != 0x2e) continue;
    lengths.add(i - start);
    start = i + 1;
    if (lengths.length == maxSegments) {
      truncated = true;
      break;
    }
  }
  if (lengths.length < maxSegments) lengths.add(limit - start);
  return 'length ${fragment.length}, ${lengths.length} segments, '
      'segment lengths ${lengths.join('/')}${truncated ? ' (truncated)' : ''}';
}

String formatViewerDuration(Duration duration) {
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
}

String formatViewerPace({
  required double distanceMeters,
  required Duration elapsed,
}) {
  if (distanceMeters < 20 || elapsed.inSeconds == 0) return '--:--';
  final secondsPerKm = elapsed.inSeconds / (distanceMeters / 1000);
  if (!secondsPerKm.isFinite) return '--:--';
  var minutes = secondsPerKm ~/ 60;
  var seconds = (secondsPerKm % 60).round();
  if (seconds == 60) {
    minutes++;
    seconds = 0;
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

List<SharePosition> reduceTrackForDisplay(
  List<SharePosition> points, {
  int maxPoints = 2000,
}) {
  if (maxPoints < 2) {
    throw ArgumentError.value(maxPoints, 'maxPoints', 'must be at least two');
  }
  if (points.length <= maxPoints) return points;
  final stride = (points.length / maxPoints).ceil();
  return [
    points.first,
    for (var i = 1; i < points.length - 1; i++)
      if (i % stride == 0 ||
          points[i].status != points[i - 1].status ||
          points[i].status != points[i + 1].status)
        points[i],
    points.last,
  ];
}
