import 'package:drift/drift.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:uuid/uuid.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/wave_session_store.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/queue_entry_provenance.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/playback_session_repository.dart';

class PlaybackSessionRepositoryImpl implements PlaybackSessionRepository {
  PlaybackSessionRepositoryImpl(
    this.database, {
    DateTime Function()? clock,
    WaveScope? waveScope,
  }) : _waves = WaveSessionStore(database),
       _clock = clock ?? DateTime.now,
       _scope = waveScope ?? WaveScope();

  static const _sessionId = 'current';
  final AppDatabase database;
  final WaveSessionStore _waves;
  late final SharedPlayableSnapshotStore _snapshots =
      SharedPlayableSnapshotStore(database, now: _clock);
  final DateTime Function() _clock;
  final WaveScope _scope;

  /// Whether [session] may write Waves now: it names the owner and the
  /// generation in force. A writer without them, or from a context that has
  /// ended, is not a Wave writer at all.
  ///
  /// Called inside the transaction and once more right before it commits (see
  /// [_commit]): a check made before an await says nothing about what a
  /// sign-out did meanwhile.
  bool _mayWriteWave(PlaybackSession session) {
    final owner = session.waveOwner;
    return owner != null &&
        owner == _scope.owner &&
        session.waveScopeGeneration == _scope.generation;
  }

  /// Runs [body] as one transaction. With [wave] it may write Waves; if the
  /// context ended before it was done, what it wrote is rolled back to a
  /// savepoint and [body] runs again without [wave], in the same transaction:
  /// the queue is kept, the Wave is not. One logical write is one transaction,
  /// so nothing can run between the attempt and its retry (a newer write can
  /// never be overwritten by the retry of an older one). A purge queues behind
  /// this transaction, so a Wave that passed the check is removed by it.
  Future<void> _commit(
    PlaybackSession session,
    Future<void> Function(bool wave) body,
  ) => database.transaction(() async {
    if (_mayWriteWave(session)) {
      try {
        await database.transaction(() async {
          await body(true);
          if (!_mayWriteWave(session)) throw const _WaveFenced();
        });
        return;
      } on _WaveFenced {
        // fall through: the same write, as a plain queue
      }
    }
    await body(false);
  });

  @override
  Future<PlaybackSession?> load() async {
    // Which Waves are readable depends on who is signed in.
    await _scope.settled;
    final owner = _scope.owner;
    final generation = _scope.generation;
    final session = await (database.select(
      database.playbackSessionTable,
    )..where((row) => row.id.equals(_sessionId))).getSingleOrNull();
    if (session == null) return null;
    final items =
        await (database.select(database.playbackQueueItemTable)
              ..where((row) => row.sessionId.equals(_sessionId))
              ..orderBy([(row) => OrderingTerm.asc(row.position)]))
            .get();
    if (items.isEmpty) {
      await clear();
      return null;
    }
    var wave = owner == null ? null : await _waves.loadActive(owner);
    var owned = owner == null ? const <String>{} : await _waves.idsOf(owner);
    // The context may have ended during the reads: nothing of it is handed out.
    if (generation != _scope.generation) {
      wave = null;
      owned = const {};
    }
    return PlaybackSession(
      queueTrackIds: items.map(_queueId).toList(),
      queueItemIds: items.map((item) => item.queueItemId).toList(),
      queueProvenance: [
        for (final item in items)
          item.waveSessionId != null && owned.contains(item.waveSessionId)
              ? QueueEntryProvenance.wave(item.waveSessionId)
              : const QueueEntryProvenance.manual(),
      ],
      waveSession: wave,
      waveOwner: owner,
      waveScopeGeneration: generation,
      currentTrackId:
          session.currentTrackId ??
          _currentVirtualId(items, session.currentQueueItemId),
      currentQueueItemId: session.currentQueueItemId,
      currentQueuePosition: session.currentQueuePosition,
      position: Duration(
        milliseconds: session.positionMilliseconds.clamp(0, 1 << 62),
      ),
      shuffleEnabled: session.shuffleEnabled,
      loopMode: PlaybackLoopMode.values.firstWhere(
        (mode) => mode.name == session.loopMode,
        orElse: () => PlaybackLoopMode.off,
      ),
      updatedAt: session.updatedAt,
    );
  }

  @override
  Future<void> replace(PlaybackSession session) async {
    if (session.queueTrackIds.isEmpty) return clear();
    final itemIds =
        session.queueItemIds ??
        [for (final _ in session.queueTrackIds) const Uuid().v7()];
    if (itemIds.length != session.queueTrackIds.length ||
        itemIds.toSet().length != itemIds.length) {
      throw ArgumentError.value(itemIds, 'queueItemIds');
    }
    if (session.queueProvenance != null &&
        session.queueProvenance!.length != itemIds.length) {
      throw ArgumentError.value(session.queueProvenance, 'queueProvenance');
    }
    await _commit(session, (wave) async {
      // A write that may not carry a Wave keeps the queue; its slots become
      // manual and the Wave tables are left alone.
      final provenance = wave ? session.queueProvenance : null;
      // The Wave goes first: slots refer to it. The queue and the Wave are
      // written together or not at all.
      if (wave) {
        final owner = session.waveOwner!;
        final waveSession = session.waveSession;
        if (waveSession == null) {
          await _waves.endActive(owner);
        } else if (!await _waves.save(
          waveSession,
          owner: owner,
          createIfMissing: true,
          now: _clock(),
        )) {
          throw const _WaveFenced();
        }
        // Slots may only point at Waves of this owner: the foreign key alone
        // would let them name another owner's Wave.
        final owned = await _waves.idsOf(owner);
        for (final entry in provenance ?? const <QueueEntryProvenance>[]) {
          final id = entry.waveSessionId;
          if (id != null && !owned.contains(id)) {
            throw ArgumentError.value(id, 'queueProvenance', 'no such Wave');
          }
        }
      }
      await database
          .into(database.playbackSessionTable)
          .insertOnConflictUpdate(
            _sessionCompanion(
              session,
              currentQueueItemId: session.queueItemIds == null
                  ? _slotOf(session, itemIds)
                  : session.currentQueueItemId,
            ),
          );
      await (database.delete(
        database.playbackQueueItemTable,
      )..where((row) => row.sessionId.equals(_sessionId))).go();
      await database.batch((batch) {
        batch.insertAll(database.playbackQueueItemTable, [
          for (var index = 0; index < session.queueTrackIds.length; index++)
            PlaybackQueueItemTableCompanion.insert(
              sessionId: _sessionId,
              queueItemId: itemIds[index],
              trackId: Value(_trackIdOf(session.queueTrackIds[index])),
              refKind: Value(_refKindOf(session.queueTrackIds[index])),
              refId: Value(_refIdOf(session.queueTrackIds[index])),
              position: index,
              waveSessionId: Value(provenance?[index].waveSessionId),
            ),
        ]);
      });
      await _waves.collectGarbage();
      await _snapshots.collectGarbage();
    });
  }

  @override
  Future<void> updatePlayback(PlaybackSession session) async {
    var affected = 0;
    await _commit(session, (wave) async {
      affected =
          await (database.update(database.playbackSessionTable)
                ..where((row) => row.id.equals(_sessionId)))
              .write(_sessionCompanion(session, includeId: false));
      // Playing a track changes the Wave's cooldown lists, not its queue.
      final waveSession = session.waveSession;
      if (wave && affected > 0 && waveSession != null) {
        await _waves.save(
          waveSession,
          owner: session.waveOwner!,
          createIfMissing: false,
          now: _clock(),
        );
      }
    });
    if (affected == 0 && session.queueTrackIds.isNotEmpty) {
      await replace(session);
    }
  }

  @override
  Future<void> clear() => database.transaction(() async {
    await (database.delete(
      database.playbackSessionTable,
    )..where((row) => row.id.equals(_sessionId))).go();
    // An empty queue has no Wave to resume: that of whoever is in force ends.
    final owner = _scope.owner;
    if (owner != null) await _waves.endActive(owner);
    await _waves.collectGarbage();
  });

  /// The id the player knows a slot by: its Track id, or the provider item id.
  static String _queueId(PlaybackQueueItemTableData item) =>
      item.refKind != 'track' && item.refId != null
      ? '${item.refKind}:${item.refId}'
      : item.trackId!;

  static String? _currentVirtualId(
    List<PlaybackQueueItemTableData> items,
    String? currentQueueItemId,
  ) {
    if (currentQueueItemId == null) return null;
    for (final item in items) {
      if (item.queueItemId == currentQueueItemId && item.refKind != 'track') {
        return _queueId(item);
      }
    }
    return null;
  }

  static String? _trackIdOf(String? id) =>
      id == null || isVirtualPlayableId(id) ? null : id;
  static String _refKindOf(String id) => isProviderItemId(id)
      ? ProviderItemRef.tag
      : isDirectProviderItemId(id)
      ? DirectProviderItemRef.tag
      : isSharedAssetId(id)
      ? SharedAssetRef.tag
      : 'track';
  static String? _refIdOf(String id) =>
      isVirtualPlayableId(id) ? id.substring(id.indexOf(':') + 1) : null;

  /// Slot that holds the playing position when ids are assigned here.
  String? _slotOf(PlaybackSession session, List<String> itemIds) {
    final position = session.currentQueuePosition;
    if (position < 0 || position >= itemIds.length) return null;
    return itemIds[position];
  }

  PlaybackSessionTableCompanion _sessionCompanion(
    PlaybackSession session, {
    bool includeId = true,
    String? currentQueueItemId,
  }) {
    return PlaybackSessionTableCompanion(
      id: includeId ? const Value(_sessionId) : const Value.absent(),
      // A provider item has no Track row to point at; the slot id says which
      // slot is playing.
      currentTrackId: Value(_trackIdOf(session.currentTrackId)),
      currentQueueItemId: Value(
        currentQueueItemId ?? session.currentQueueItemId,
      ),
      currentQueuePosition: Value(session.currentQueuePosition),
      positionMilliseconds: Value(
        session.position.inMilliseconds.clamp(0, 1 << 62),
      ),
      shuffleEnabled: Value(session.shuffleEnabled),
      loopMode: Value(session.loopMode.name),
      updatedAt: Value(session.updatedAt),
    );
  }
}

/// Thrown inside a transaction to roll back what it wrote for a Wave.
class _WaveFenced implements Exception {
  const _WaveFenced();
}
