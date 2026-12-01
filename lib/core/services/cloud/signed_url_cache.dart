import 'dart:async';

import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';

/// In-memory cache of short-lived signed URLs (playback / artwork).
///
/// URLs are never written to disk. Concurrent requests for the same key share
/// one backend call; an expired or [invalidate]d entry is re-requested.
class SignedUrlCache {
  SignedUrlCache({
    required Future<SignedUrl> Function(String key) fetch,
    DateTime Function()? now,
    this.margin = const Duration(seconds: 30),
  }) : _fetch = fetch,
       _now = now ?? (() => DateTime.now().toUtc());

  final Future<SignedUrl> Function(String key) _fetch;
  final DateTime Function() _now;
  final Duration margin;
  final _entries = <String, SignedUrl>{};
  final _inflight = <String, Future<SignedUrl>>{};
  int _generation = 0;

  SignedUrl? peek(String key) {
    final cached = _entries[key];
    if (cached != null && cached.isUsableAt(_now(), margin: margin)) {
      return cached;
    }
    return null;
  }

  Future<SignedUrl> get(String key) {
    final cached = peek(key);
    if (cached != null) {
      return Future.value(cached);
    }
    _entries.remove(key);
    final existing = _inflight[key];
    if (existing != null) return existing;
    final generation = _generation;
    late final Future<SignedUrl> future;
    future = _fetch(key)
        .then((url) {
          if (_generation == generation) {
            _entries[key] = url;
          }
          return url;
        })
        .whenComplete(() {
          // Block body: returning the removed future would await itself.
          if (identical(_inflight[key], future)) {
            _inflight.remove(key);
          }
        });
    _inflight[key] = future;
    return future;
  }

  /// Call when a player/image request using the URL was rejected (e.g. 403).
  /// When [rejectedUrl] is supplied, a newer URL already fetched for [key] is
  /// kept instead of being evicted by a late failure handler.
  void invalidate(String key, {String? rejectedUrl}) {
    if (rejectedUrl == null) {
      _entries.remove(key);
      return;
    }
    final current = _entries[key];
    if (current != null && current.url.toString() == rejectedUrl) {
      _entries.remove(key);
    }
  }

  void clear() {
    _generation++;
    _entries.clear();
    _inflight.clear();
  }
}
