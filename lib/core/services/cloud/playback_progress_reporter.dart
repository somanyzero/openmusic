import 'dart:async';

import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

/// Keeps the resume position of a Library item on the server
/// (`PUT /v1/me/progress`, last write wins). Writes are throttled and sent on
/// pause; a failed write is not retried (the next one carries a newer
/// position). It only reports items that have a server identity - a Library
/// Track or an external item - never a song played without saving.
class PlaybackProgressReporter {
  PlaybackProgressReporter({
    required OwlSonic2Api api,
    required AccountScope scope,
    required bool Function() isEnabled,
    DateTime Function()? now,
    this.minGap = const Duration(seconds: 20),
  }) : _api = api,
       _scope = scope,
       _isEnabled = isEnabled,
       _now = now ?? DateTime.now {
    scope.addListener((_, _) => _lastSent.clear());
  }

  final OwlSonic2Api _api;
  final AccountScope _scope;
  final bool Function() _isEnabled;
  final DateTime Function() _now;
  final Duration minGap;
  final _lastSent = <String, DateTime>{};

  /// A position tick while playing; sent at most once per [minGap] per item.
  Future<void> onPosition(
    ItemRef ref, {
    required Duration position,
    Duration? duration,
  }) => _maybeSend(ref, position, duration, force: false);

  /// Playback paused or stopped: send now.
  Future<void> onPause(
    ItemRef ref, {
    required Duration position,
    Duration? duration,
  }) => _maybeSend(ref, position, duration, force: true);

  Future<void> _maybeSend(
    ItemRef ref,
    Duration position,
    Duration? duration, {
    required bool force,
  }) async {
    final work = _scope.begin();
    if (work == null || !_isEnabled()) return;
    final key = switch (ref) {
      TrackItemRef(:final trackId) => 'track:$trackId',
      ExternalLibraryRef(:final externalItemId) => 'external:$externalItemId',
    };
    final now = _now();
    final last = _lastSent[key];
    if (!force && last != null && now.difference(last) < minGap) return;
    _lastSent[key] = now;
    try {
      await work.guard(
        () => _api.putProgress(
          ref: ref,
          positionMs: position.inMilliseconds.clamp(0, 86400000),
          durationMs: duration == null || duration <= Duration.zero
              ? null
              : duration.inMilliseconds.clamp(1, 86400000),
          clientUpdatedAt: now.toUtc(),
        ),
      );
    } on Object {
      // The next write supersedes this one.
    }
  }
}
