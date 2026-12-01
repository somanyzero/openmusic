import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';

/// "Is this provider song on OwlSonic Streaming?" for a visible list (search
/// results), answered in batches by `POST /v1/playback/availability`.
///
/// Only a positive answer is shown: "not available" is never claimed (the
/// server's `false` also covers "unknown"). Requests are batched (up to 50),
/// remembered for the account, and a failure is silent - the list simply shows
/// no badge. Everything is dropped on any account change.
class AvailabilityLookup {
  AvailabilityLookup({
    required OwlSonic2Api api,
    required AccountScope scope,
    required bool Function() isEnabled,
    Listenable? capabilityChanges,
    DateTime Function()? now,
    this.batchDelay = const Duration(milliseconds: 150),
    this.failureRetryDelay = const Duration(seconds: 15),
  }) : _api = api,
       _scope = scope,
       _isEnabled = isEnabled,
       _capabilityChanges = capabilityChanges,
       _now = now ?? DateTime.now {
    scope.addListener((_, _) {
      _timer?.cancel();
      _timer = null;
      _asked.clear();
      _retryAfter.clear();
      _pending.clear();
      _deferred.clear();
      available.value = const {};
    });
    if (_capabilityChanges != null) {
      _capabilityListener = onCapabilitiesChanged;
      _capabilityChanges.addListener(_capabilityListener!);
    }
  }

  final OwlSonic2Api _api;
  final AccountScope _scope;
  final bool Function() _isEnabled;
  final Listenable? _capabilityChanges;
  final DateTime Function() _now;
  final Duration batchDelay;
  final Duration failureRetryDelay;
  VoidCallback? _capabilityListener;

  /// `provider:id` keys the server confirmed as available.
  final available = ValueNotifier<Set<String>>(const {});

  final _asked = <String>{};
  final _retryAfter = <String, DateTime>{};
  final _pending = <String, ({String provider, String providerTrackId})>{};
  final _deferred = <String, ({String provider, String providerTrackId})>{};
  Timer? _timer;

  static const _maxDeferred = 200;

  static String keyOf(String provider, String id) => '$provider:$id';

  bool get isAvailable => _isEnabled() && _scope.ownerKey != null;

  /// Resolves items that were requested while capabilities were still loading.
  void onCapabilitiesChanged() {
    if (!isAvailable || _deferred.isEmpty) return;
    final items = _deferred.values.toList();
    _deferred.clear();
    for (final item in items) {
      request(item.provider, item.providerTrackId);
    }
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
    if (_capabilityListener != null) {
      _capabilityChanges?.removeListener(_capabilityListener!);
      _capabilityListener = null;
    }
  }

  /// Asks about [provider]/[id] unless it was asked already.
  void request(String provider, String id) {
    if (_scope.ownerKey == null) return;
    final key = keyOf(provider, id);
    if (!_isEnabled()) {
      if (!_asked.contains(key) && _deferred.length < _maxDeferred) {
        _deferred[key] = (provider: provider, providerTrackId: id);
      }
      return;
    }
    _deferred.remove(key);
    final retryAt = _retryAfter[key];
    if (retryAt != null && !_now().isBefore(retryAt)) {
      _retryAfter.remove(key);
      _asked.remove(key);
    }
    if (!_asked.add(key)) return;
    _pending[key] = (provider: provider, providerTrackId: id);
    _timer ??= Timer(batchDelay, _flush);
  }

  Future<void> _flush() async {
    _timer = null;
    if (_pending.isEmpty) return;
    final work = _scope.begin();
    if (work == null || !_isEnabled()) {
      _asked.removeAll(_pending.keys);
      _pending.clear();
      return;
    }
    final refs = _pending.values.toList();
    _pending.clear();
    for (var i = 0; i < refs.length; i += 50) {
      final chunk = refs.sublist(
        i,
        i + 50 > refs.length ? refs.length : i + 50,
      );
      final chunkKeys = [
        for (final r in chunk) keyOf(r.provider, r.providerTrackId),
      ];
      try {
        final entries = await work.guard(() => _api.availability(chunk));
        if (entries == null) {
          if (work.isCurrent) _asked.removeAll(chunkKeys);
          return;
        }
        final yes = {
          for (final e in entries)
            if (e.available) keyOf(e.provider, e.providerTrackId),
        };
        if (yes.isNotEmpty) available.value = {...available.value, ...yes};
      } on OwlSonicApiException catch (error) {
        if (error.isNetwork || error.isCancelled) {
          // Offline / cancelled: allow later searches to retry immediately.
          if (work.isCurrent) _asked.removeAll(chunkKeys);
        } else if (error.retryable && work.isCurrent) {
          // Server 5xx/429: do not hammer while the same list is on screen,
          // but allow a later search to retry after the cooldown.
          final until = _now().add(error.retryAfter ?? failureRetryDelay);
          for (final key in chunkKeys) {
            _retryAfter[key] = until;
          }
        }
      } on Object {
        if (work.isCurrent) _asked.removeAll(chunkKeys);
      }
    }
  }
}
