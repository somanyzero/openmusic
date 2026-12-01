import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/utils/app_logger.dart';

/// A provider's own identity of a track (`youtube` + a video id). It is a
/// claim about where a song lives, not proof that any audio belongs to it.
class ProviderRef {
  const ProviderRef(this.provider, this.providerTrackId);

  /// A shared audio asset addressed by its own id (Home and Wave items). The
  /// marker can never be a real provider name, which match `^[a-z0-9_]{2,32}$`.
  const ProviderRef.asset(String assetId) : this(assetProvider, assetId);

  static const assetProvider = '#asset';

  final String provider;
  final String providerTrackId;

  bool get isAsset => provider == assetProvider;
  String get assetId => providerTrackId;

  String get key => '$provider:$providerTrackId';

  @override
  bool operator ==(Object other) =>
      other is ProviderRef &&
      other.provider == provider &&
      other.providerTrackId == providerTrackId;

  @override
  int get hashCode => Object.hash(provider, providerTrackId);

  @override
  String toString() => 'ProviderRef($key)';
}

/// A short-lived, verified shared stream for one provider identity.
class SharedStream {
  const SharedStream({
    required this.uri,
    required this.expiresAt,
    this.assetId,
    this.mimeType,
    this.contentLength,
    this.duration,
  });

  /// A bearer URL: held in memory only, never logged or persisted.
  final Uri uri;
  final DateTime expiresAt;

  /// The shared asset (for reports); not a Track id.
  final String? assetId;
  final String? mimeType;
  final int? contentLength;
  final Duration? duration;

  @override
  String toString() => 'SharedStream(<url>, expiresAt: $expiresAt)';
}

enum SharedResolveFailureKind {
  network,
  timeout,
  server,
  rateLimited,
  featureOff,
  unauthorized,

  /// 422 `INVALID_REQUEST`: the identity itself is malformed. Asking again
  /// cannot help, so it is remembered like a plain NOT_FOUND.
  invalidRequest,
}

class SharedResolveException implements Exception {
  const SharedResolveException(this.kind, {this.retryAfter});
  final SharedResolveFailureKind kind;
  final Duration? retryAfter;

  @override
  String toString() => 'SharedResolveException($kind)';
}

/// The backend lookup as the player needs it. `null` means the backend has no
/// verified, ready asset for the identity. The HTTP implementation belongs to
/// the pinned backend contract; this port is the client's own need.
abstract interface class SharedAvailabilityGateway {
  Future<SharedStream?> resolve(ProviderRef ref);
}

enum FallbackReason {
  notFound,
  timeout,
  failure,
  rateLimited,
  featureOff,
  disabled,
}

sealed class SourceChoice {
  const SourceChoice();
}

/// Play the OwlSonic shared stream.
final class UseShared extends SourceChoice {
  const UseShared(this.stream);
  final SharedStream stream;
}

/// Use the provider's own playback. Never an error: the user still hears music.
final class UseProvider extends SourceChoice {
  const UseProvider(this.reason);
  final FallbackReason reason;
}

/// Cloud-first decision for one track, built for a player that must start
/// quickly: answers come from a per-account memory cache when possible, a slow
/// backend costs at most [budget], and a late answer only warms the cache - it
/// never changes a decision already taken.
class SharedSourceResolver {
  SharedSourceResolver({
    required SharedAvailabilityGateway gateway,
    DateTime Function()? now,
    bool Function()? isCapabilityKnown,
    Listenable? capabilityChanges,
    this.budget = const Duration(milliseconds: 700),
    this.negativeTtl = const Duration(minutes: 2),
    this.failureTtl = const Duration(seconds: 20),
    this.featureOffTtl = const Duration(minutes: 10),
    this.expirySafety = const Duration(seconds: 60),
    this.maxEntries = 512,
    this.maxPrefetchConcurrency = 4,
  }) : _gateway = gateway,
       _now = now ?? DateTime.now,
       _isCapabilityKnown = isCapabilityKnown,
       _capabilityChanges = capabilityChanges {
    if (_capabilityChanges != null) {
      _capabilityListener = _onCapabilitiesChanged;
      _capabilityChanges.addListener(_capabilityListener!);
    }
  }

  final SharedAvailabilityGateway _gateway;
  final DateTime Function() _now;
  final bool Function()? _isCapabilityKnown;
  final Listenable? _capabilityChanges;
  VoidCallback? _capabilityListener;
  final Duration budget;
  final Duration negativeTtl;
  final Duration failureTtl;
  final Duration featureOffTtl;
  final Duration expirySafety;
  final int maxEntries;
  final int maxPrefetchConcurrency;

  String? _owner;
  final _cache = <String, _Entry>{};
  final _inFlight = <String, Future<_Entry>>{};
  final _prefetchQueue = <ProviderRef>{};
  int _activePrefetches = 0;
  DateTime? _cooldownUntil;
  DateTime? _featureOffUntil;
  int _generation = 0;

  void _onCapabilitiesChanged() {
    if (_isCapabilityKnown?.call() ?? true) {
      clearFeatureOff();
    }
  }

  /// Clears a cached feature-off block and any negative feature-off entries
  /// (for example once server capabilities finish loading or turn on).
  void clearFeatureOff() {
    _featureOffUntil = null;
    _cache.removeWhere((_, entry) => entry.reason == FallbackReason.featureOff);
  }

  void dispose() {
    if (_capabilityListener != null) {
      _capabilityChanges?.removeListener(_capabilityListener!);
      _capabilityListener = null;
    }
    _prefetchQueue.clear();
  }

  /// Binds the cache to the signed-in account. A different owner (including
  /// signed out, `null`) drops everything: availability and URLs of one
  /// account are never reused for another.
  void setOwner(String? ownerKey) {
    if (ownerKey == _owner) return;
    _owner = ownerKey;
    _generation++;
    _cache.clear();
    _inFlight.clear();
    _prefetchQueue.clear();
    _cooldownUntil = null;
    _featureOffUntil = null;
  }

  /// Keeps the cache bound to whoever is signed in: now, and on every later
  /// sign-in, sign-out or account switch. (Setting the owner once at creation
  /// left a resolver built while signed out answering "disabled" for ever.)
  SharedSourceResolver followAccount(AccountScope scope) {
    setOwner(scope.ownerKey);
    scope.addListener((_, next) => setOwner(next));
    return this;
  }

  /// Decides the source for [ref], waiting at most [budget] (or [within]).
  Future<SourceChoice> choose(ProviderRef ref, {Duration? within}) async {
    if (_owner == null) return const UseProvider(FallbackReason.disabled);
    final cached = _fresh(ref);
    if (cached != null) return cached.toChoice();
    final blocked = _blockedChoice();
    if (blocked != null) return blocked;

    final lookup = _lookup(ref);
    try {
      final entry = await lookup.timeout(within ?? budget);
      return entry.toChoice();
    } on TimeoutException {
      // The lookup keeps running and warms the cache for the next request.
      return const UseProvider(FallbackReason.timeout);
    }
  }

  /// Starts lookups for items likely to be played soon, capped to
  /// [maxPrefetchConcurrency] concurrent requests. Never throws and never
  /// waits; identical refs share one request.
  void prefetch(Iterable<ProviderRef> refs) {
    if (_owner == null || _blockedChoice() != null) return;
    for (final ref in refs) {
      if (_fresh(ref) != null || _inFlight.containsKey(ref.key)) continue;
      _prefetchQueue.add(ref);
    }
    _drainPrefetch();
  }

  void _drainPrefetch() {
    if (_owner == null || _blockedChoice() != null) {
      _prefetchQueue.clear();
      return;
    }
    while (_activePrefetches < maxPrefetchConcurrency &&
        _prefetchQueue.isNotEmpty) {
      final ref = _prefetchQueue.first;
      _prefetchQueue.remove(ref);
      if (_fresh(ref) != null || _inFlight.containsKey(ref.key)) continue;
      final generation = _generation;
      _activePrefetches++;
      unawaited(
        _lookup(ref).catchError((_) => _none).whenComplete(() {
          if (_activePrefetches > 0) _activePrefetches--;
          if (generation == _generation) _drainPrefetch();
        }),
      );
    }
  }

  /// The backend asset for [ref] may just have become ready (an own
  /// contribution finished): forget a cached negative answer.
  void invalidate(ProviderRef ref) {
    _cache.remove(ref.key);
  }

  /// A stream URL was rejected (403/404): forget it so the next choice asks
  /// again, unless a concurrent renewal already replaced it with a newer URL.
  void reportStreamRejected(ProviderRef ref, {Uri? rejectedUrl}) {
    if (rejectedUrl != null) {
      final cached = _cache[ref.key];
      if (cached != null && cached.stream?.uri != rejectedUrl) {
        return;
      }
    }
    invalidate(ref);
  }

  _Entry? _fresh(ProviderRef ref) {
    final entry = _cache[ref.key];
    if (entry == null) return null;
    if (entry.validUntil.isAfter(_now())) return entry;
    _cache.remove(ref.key);
    return null;
  }

  SourceChoice? _blockedChoice() {
    final now = _now();
    if (_featureOffUntil?.isAfter(now) ?? false) {
      return const UseProvider(FallbackReason.featureOff);
    }
    if (_cooldownUntil?.isAfter(now) ?? false) {
      return const UseProvider(FallbackReason.rateLimited);
    }
    return null;
  }

  static final _none = _Entry.negative(DateTime.fromMillisecondsSinceEpoch(0));

  Future<_Entry> _lookup(ProviderRef ref) {
    final running = _inFlight[ref.key];
    if (running != null) return running;
    final generation = _generation;
    final future = _fetch(ref, generation).whenComplete(() {
      if (generation == _generation) _inFlight.remove(ref.key);
    });
    _inFlight[ref.key] = future;
    return future;
  }

  /// The margin before expiry at which a cached URL stops being reused: the
  /// configured one for normal lifetimes, a quarter of the lifetime for the
  /// very short ones a development server may issue (1..59 s), which would
  /// otherwise count as already expired.
  Duration _safetyFor(DateTime expiresAt, DateTime now) {
    final lifetime = expiresAt.difference(now);
    return lifetime > expirySafety * 2 ? expirySafety : lifetime ~/ 4;
  }

  Future<_Entry> _fetch(ProviderRef ref, int generation) async {
    _Entry entry;
    var shouldRemember = true;
    try {
      final stream = await _gateway.resolve(ref);
      final now = _now();
      entry = stream == null
          ? _Entry.negative(now.add(negativeTtl))
          : _Entry.shared(
              stream,
              stream.expiresAt.subtract(_safetyFor(stream.expiresAt, now)),
            );
      if (stream != null && !entry.validUntil.isAfter(now)) {
        entry = _Entry.negative(now, reason: FallbackReason.failure);
      }
    } on SharedResolveException catch (error) {
      final now = _now();
      switch (error.kind) {
        case SharedResolveFailureKind.rateLimited:
          final until = now.add(error.retryAfter ?? failureTtl);
          if (generation == _generation) {
            _cooldownUntil = until;
          }
          entry = _Entry.negative(until, reason: FallbackReason.rateLimited);
        case SharedResolveFailureKind.featureOff:
          final capabilityKnown = _isCapabilityKnown?.call() ?? true;
          if (!capabilityKnown) {
            // Capabilities for the current account are still loading right
            // after sign-in: do not poison the resolver for 10 minutes.
            shouldRemember = false;
            entry = _Entry.negative(now, reason: FallbackReason.featureOff);
          } else {
            final until = now.add(featureOffTtl);
            if (generation == _generation) {
              _featureOffUntil = until;
            }
            entry = _Entry.negative(until, reason: FallbackReason.featureOff);
          }
        case SharedResolveFailureKind.invalidRequest:
          entry = _Entry.negative(
            now.add(negativeTtl),
            reason: FallbackReason.failure,
          );
        case SharedResolveFailureKind.timeout:
          entry = _Entry.negative(
            now.add(failureTtl),
            reason: FallbackReason.timeout,
          );
        case SharedResolveFailureKind.network ||
            SharedResolveFailureKind.server ||
            SharedResolveFailureKind.unauthorized:
          entry = _Entry.negative(
            now.add(error.retryAfter ?? failureTtl),
            reason: FallbackReason.failure,
          );
      }
    } catch (error) {
      unawaited(
        AppLogger.warning(
          'Shared source lookup failed',
          operation: 'playback.shared.resolve',
          error: error.runtimeType.toString(),
        ),
      );
      entry = _Entry.negative(
        _now().add(failureTtl),
        reason: FallbackReason.failure,
      );
    }
    // An answer for a previous account is never cached for the current one.
    if (shouldRemember && generation == _generation) _remember(ref, entry);
    return entry;
  }

  void _remember(ProviderRef ref, _Entry entry) {
    if (_cache.length >= maxEntries) _cache.remove(_cache.keys.first);
    _cache[ref.key] = entry;
  }
}

class _Entry {
  _Entry.shared(SharedStream this.stream, this.validUntil) : reason = null;
  _Entry.negative(this.validUntil, {FallbackReason? reason})
    : stream = null,
      reason = reason ?? FallbackReason.notFound;

  final SharedStream? stream;
  final DateTime validUntil;
  final FallbackReason? reason;

  SourceChoice toChoice() => stream != null
      ? UseShared(stream!)
      : UseProvider(reason ?? FallbackReason.notFound);
}
