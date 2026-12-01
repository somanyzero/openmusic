import 'dart:async';

import 'package:drift/drift.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:uuid/uuid.dart';

/// Sends plays of external Library items (`POST /v1/history/external-events`).
///
/// A play is stored first with a fresh event id and marked pending; it is
/// sent again until the server confirms it, and the server drops repeats of
/// an id, so a lost answer never counts a play twice. The server takes a batch
/// atomically: when a batch is refused for good, its events are tried one by
/// one and only the refused ones are dropped.
class ExternalPlayReporter {
  ExternalPlayReporter({
    required AppDatabase db,
    required OwlSonic2Api api,
    required AccountScope scope,
    required bool Function() isEnabled,
    DateTime Function()? now,
    String Function()? newId,
    this.batchSize = 50,
  }) : _db = db,
       _api = api,
       _scope = scope,
       _isEnabled = isEnabled,
       _now = now ?? DateTime.now,
       _newId = newId ?? (() => const Uuid().v7());

  final AppDatabase _db;
  final OwlSonic2Api _api;
  final AccountScope _scope;
  final bool Function() _isEnabled;
  final DateTime Function() _now;
  final String Function() _newId;
  final int batchSize;
  Future<int>? _flushing;

  /// Records a play of at least a moment. Never throws into playback.
  Future<void> record(String externalItemId, {required int listenedMs}) async {
    if (listenedMs <= 0 || _scope.ownerKey == null) return;
    await _db
        .into(_db.externalPlayEventTable)
        .insert(
          ExternalPlayEventTableCompanion.insert(
            eventId: _newId(),
            externalItemId: externalItemId,
            playedAt: _now().toUtc(),
            listenedMs: listenedMs.clamp(0, 86400000),
            pending: const Value(true),
          ),
        );
    unawaited(flush().catchError((Object _) => 0));
  }

  /// Sends every pending play; returns how many the server confirmed.
  Future<int> flush() => _flushing ??= _flush().whenComplete(() {
    _flushing = null;
  });

  Future<int> _flush() async {
    final work = _scope.begin();
    if (work == null || !_isEnabled()) return 0;
    var confirmed = 0;
    while (work.isCurrent) {
      final rows =
          await (_db.select(_db.externalPlayEventTable)
                ..where((t) => t.pending.equals(true))
                ..orderBy([(t) => OrderingTerm.asc(t.playedAt)])
                ..limit(batchSize))
              .get();
      if (rows.isEmpty) break;
      final sent = await _send(work, rows);
      if (sent == null) break; // retry later (offline, server trouble)
      confirmed += sent;
    }
    return confirmed;
  }

  /// Confirmed count, or null when it should be retried later.
  Future<int?> _send(
    AccountWork work,
    List<ExternalPlayEventTableData> rows,
  ) async {
    try {
      await work.guard(() => _api.reportExternalPlays(_events(rows)));
      if (!work.isCurrent) return null;
      await _markDone(rows);
      return rows.length;
    } on OwlSonicApiException catch (error) {
      if (error.isNetwork ||
          error.isUnauthorized ||
          error.retryable ||
          error.statusCode == 429) {
        return null;
      }
      if (rows.length == 1) {
        // This play can never be accepted (the item is gone, the id clashes).
        await _markDone(rows);
        return 0;
      }
      var confirmed = 0;
      for (final row in rows) {
        final one = await _send(work, [row]);
        if (one == null) return null;
        confirmed += one;
      }
      return confirmed;
    }
  }

  List<ExternalPlayEvent> _events(List<ExternalPlayEventTableData> rows) => [
    for (final r in rows)
      ExternalPlayEvent(
        id: r.eventId,
        externalItemId: r.externalItemId,
        playedAt: r.playedAt,
        listenedMs: r.listenedMs,
      ),
  ];

  static const confirmedRetention = Duration(days: 7);

  Future<void> _markDone(List<ExternalPlayEventTableData> rows) async {
    await (_db.update(_db.externalPlayEventTable)
          ..where((t) => t.eventId.isIn(rows.map((r) => r.eventId))))
        .write(const ExternalPlayEventTableCompanion(pending: Value(false)));
    final cutoff = _now().toUtc().subtract(confirmedRetention);
    await (_db.delete(_db.externalPlayEventTable)..where(
          (t) =>
              t.pending.equals(false) & t.playedAt.isSmallerThanValue(cutoff),
        ))
        .go();
  }
}
