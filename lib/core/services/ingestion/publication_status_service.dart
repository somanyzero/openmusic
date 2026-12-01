import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

/// Where the user's contributions stand for OTHER accounts
/// (`publication_status` of `GET /v1/audio-ingestions`), by server session id.
///
/// This is a status read, not a poll: it runs when the status screen opens
/// and when the user asks, and no more often than [minInterval]. The upload
/// lifecycle (the local job / `state`) is a different thing: a finalized
/// upload is only "awaiting verification". State belongs to the signed-in
/// account and is dropped on any account change.
class PublicationStatusService {
  PublicationStatusService({
    required OwlSonic2Api api,
    required AccountScope scope,
    DateTime Function()? now,
    this.minInterval = const Duration(seconds: 15),
    this.maxPages = 3,
  }) : _api = api,
       _scope = scope,
       _now = now ?? DateTime.now {
    scope.addListener((_, _) {
      statuses.value = const {};
      failed.value = false;
      refreshing.value = false;
      _last = null;
      _inFlight = null;
      _inFlightGeneration = null;
    });
  }

  final OwlSonic2Api _api;
  final AccountScope _scope;
  final DateTime Function() _now;
  final Duration minInterval;
  final int maxPages;

  final statuses = ValueNotifier<Map<String, PublicationStatus>>(const {});
  final refreshing = ValueNotifier<bool>(false);

  /// The last read failed (offline / server): the screen offers a retry.
  final failed = ValueNotifier<bool>(false);

  DateTime? _last;
  Future<void>? _inFlight;
  int? _inFlightGeneration;

  /// Reads the statuses. [force] (the user pressed refresh) skips the
  /// throttle; concurrent calls for the SAME account generation share one
  /// request.
  Future<void> refresh({bool force = false}) {
    final generation = _scope.generation;
    final running = _inFlight;
    if (running != null && _inFlightGeneration == generation) {
      return running;
    }
    final last = _last;
    if (!force && last != null && _now().difference(last) < minInterval) {
      return Future.value();
    }
    _inFlightGeneration = generation;
    late final Future<void> current;
    current = _read(generation).whenComplete(() {
      if (identical(_inFlight, current)) {
        _inFlight = null;
        _inFlightGeneration = null;
      }
    });
    _inFlight = current;
    return current;
  }

  Future<void> _read(int generation) async {
    final work = _scope.begin();
    if (work == null || _scope.generation != generation) return;
    refreshing.value = true;
    try {
      final next = <String, PublicationStatus>{};
      String? cursor;
      for (var page = 0; page < maxPages; page++) {
        final result = await work.guard(
          () => _api.ingestions(limit: 50, cursor: cursor),
        );
        if (result == null) return; // the account changed
        for (final view in result.items) {
          next[view.id] = view.publicationStatus;
        }
        cursor = result.nextCursor;
        if (cursor == null) break;
      }
      if (!work.isCurrent) return;
      statuses.value = Map.unmodifiable(next);
      failed.value = false;
      _last = _now();
    } on OwlSonicApiException {
      if (work.isCurrent) failed.value = true;
    } finally {
      if (_scope.generation == generation) {
        refreshing.value = false;
      }
    }
  }
}
