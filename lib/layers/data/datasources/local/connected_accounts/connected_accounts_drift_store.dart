import 'package:drift/drift.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';

class QueuedHydrationJob {
  const QueuedHydrationJob({
    required this.trackId,
    required this.ownerKey,
    required this.provider,
    required this.remoteTrackId,
    required this.title,
    required this.artist,
    this.album,
    required this.durationMs,
    this.artworkUrl,
    this.year,
    this.directStreamUrl,
    required this.priority,
    required this.attempts,
  });

  final String trackId;
  final String ownerKey;
  final String provider;
  final String remoteTrackId;
  final String title;
  final String artist;
  final String? album;
  final int durationMs;
  final String? artworkUrl;
  final int? year;
  final String? directStreamUrl;
  final int priority;
  final int attempts;
}

/// Manages SQLite bookkeeping for Connected Music Services:
/// 1. `connected_service_seen_table`: remembers every `(owner_key, provider,
///    scope_key, remote_track_id)` imported so delta syncs never re-add tracks
///    the user later deleted from OwlSonic;
/// 2. `connected_hydration_queue_table`: persistent queue of unhydrated tracks
///    awaiting background R2 upload (`0 MB` kept locally).
class ConnectedAccountsDriftStore {
  ConnectedAccountsDriftStore(this._db);

  final AppDatabase _db;
  Future<void>? _schemaReady;

  Future<void> ensureSchema() => _schemaReady ??= _initSchema();

  Future<void> _initSchema() async {
    await _db.customStatement('''
      CREATE TABLE IF NOT EXISTS connected_service_seen_table (
        owner_key TEXT NOT NULL,
        provider TEXT NOT NULL,
        scope_key TEXT NOT NULL,
        remote_track_id TEXT NOT NULL,
        local_track_id TEXT NOT NULL,
        seen_at INTEGER NOT NULL,
        PRIMARY KEY (owner_key, provider, scope_key, remote_track_id)
      )
    ''');
    await _db.customStatement('''
      CREATE TABLE IF NOT EXISTS connected_hydration_queue_table (
        track_id TEXT NOT NULL PRIMARY KEY,
        owner_key TEXT NOT NULL,
        provider TEXT NOT NULL,
        remote_track_id TEXT NOT NULL,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        album TEXT NULL,
        duration_ms INTEGER NOT NULL DEFAULT 0,
        artwork_url TEXT NULL,
        year INTEGER NULL,
        direct_stream_url TEXT NULL,
        priority INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'pending',
        attempts INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      )
    ''');
    await _db.customStatement('''
      CREATE INDEX IF NOT EXISTS idx_connected_hydration_owner_status
      ON connected_hydration_queue_table(owner_key, provider, status, priority DESC, updated_at ASC)
    ''');
  }

  /// Returns `remote_track_id -> local_track_id` for all items already seen in
  /// `(ownerKey, provider, scopeKey)`.
  Future<Map<String, String>> loadSeenMap({
    required String ownerKey,
    required String provider,
    required String scopeKey,
  }) async {
    await ensureSchema();
    final rows = await _db.customSelect(
      'SELECT remote_track_id, local_track_id FROM connected_service_seen_table '
      'WHERE owner_key = ? AND provider = ? AND scope_key = ?',
      variables: [
        Variable.withString(ownerKey),
        Variable.withString(provider),
        Variable.withString(scopeKey),
      ],
    ).get();
    return {
      for (final r in rows)
        r.read<String>('remote_track_id'): r.read<String>('local_track_id'),
    };
  }

  /// Finds an already-imported `local_track_id` for the same `(ownerKey,
  /// provider, remoteTrackId)` across any scope (e.g. a song that is in both
  /// Liked Songs and a Playlist) so we reuse the same OwlSonic `Track` row!
  Future<Map<String, String>> loadGlobalRemoteToLocalMap({
    required String ownerKey,
    required String provider,
  }) async {
    await ensureSchema();
    final rows = await _db.customSelect(
      'SELECT remote_track_id, local_track_id FROM connected_service_seen_table '
      'WHERE owner_key = ? AND provider = ?',
      variables: [
        Variable.withString(ownerKey),
        Variable.withString(provider),
      ],
    ).get();
    return {
      for (final r in rows)
        r.read<String>('remote_track_id'): r.read<String>('local_track_id'),
    };
  }

  Future<void> markSeenBatch({
    required String ownerKey,
    required String provider,
    required String scopeKey,
    required Map<String, String> remoteToLocalIds,
  }) async {
    if (remoteToLocalIds.isEmpty) return;
    await ensureSchema();
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.transaction(() async {
      for (final entry in remoteToLocalIds.entries) {
        await _db.customStatement(
          'INSERT OR REPLACE INTO connected_service_seen_table '
          '(owner_key, provider, scope_key, remote_track_id, local_track_id, seen_at) '
          'VALUES (?, ?, ?, ?, ?, ?)',
          [ownerKey, provider, scopeKey, entry.key, entry.value, now],
        );
      }
    });
  }

  Future<void> clearSeenForProvider({
    required String ownerKey,
    required String provider,
  }) async {
    await ensureSchema();
    await _db.customStatement(
      'DELETE FROM connected_service_seen_table WHERE owner_key = ? AND provider = ?',
      [ownerKey, provider],
    );
  }

  Future<void> enqueueHydrationBatch(List<QueuedHydrationJob> jobs) async {
    if (jobs.isEmpty) return;
    await ensureSchema();
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.transaction(() async {
      for (final j in jobs) {
        await _db.customStatement(
          'INSERT OR IGNORE INTO connected_hydration_queue_table '
          '(track_id, owner_key, provider, remote_track_id, title, artist, album, '
          'duration_ms, artwork_url, year, direct_stream_url, priority, status, attempts, updated_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)',
          [
            j.trackId,
            j.ownerKey,
            j.provider,
            j.remoteTrackId,
            j.title,
            j.artist,
            j.album,
            j.durationMs,
            j.artworkUrl,
            j.year,
            j.directStreamUrl,
            j.priority,
            'pending',
            now,
          ],
        );
      }
    });
  }

  Future<void> prioritizeTrack(String trackId) async {
    await ensureSchema();
    await _db.customStatement(
      'UPDATE connected_hydration_queue_table '
      'SET priority = 1000, status = CASE WHEN status = \'failed\' THEN \'pending\' ELSE status END '
      'WHERE track_id = ? AND status != \'done\'',
      [trackId],
    );
  }

  Future<QueuedHydrationJob?> peekNextJob({required String ownerKey}) async {
    await ensureSchema();
    final rows = await _db.customSelect(
      'SELECT * FROM connected_hydration_queue_table '
      'WHERE owner_key = ? AND status = \'pending\' '
      'ORDER BY priority DESC, updated_at ASC LIMIT 1',
      variables: [Variable.withString(ownerKey)],
    ).get();
    if (rows.isEmpty) return null;
    final r = rows.first;
    return QueuedHydrationJob(
      trackId: r.read<String>('track_id'),
      ownerKey: r.read<String>('owner_key'),
      provider: r.read<String>('provider'),
      remoteTrackId: r.read<String>('remote_track_id'),
      title: r.read<String>('title'),
      artist: r.read<String>('artist'),
      album: r.readNullable<String>('album'),
      durationMs: r.read<int>('duration_ms'),
      artworkUrl: r.readNullable<String>('artwork_url'),
      year: r.readNullable<int>('year'),
      directStreamUrl: r.readNullable<String>('direct_stream_url'),
      priority: r.read<int>('priority'),
      attempts: r.read<int>('attempts'),
    );
  }

  Future<void> markJobDone(String trackId) async {
    await ensureSchema();
    await _db.customStatement(
      'UPDATE connected_hydration_queue_table SET status = \'done\', updated_at = ? '
      'WHERE track_id = ?',
      [DateTime.now().millisecondsSinceEpoch, trackId],
    );
  }

  Future<void> markJobAttemptFailed(
    String trackId, {
    int maxAttempts = 3,
  }) async {
    await ensureSchema();
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.customStatement(
      'UPDATE connected_hydration_queue_table '
      'SET attempts = attempts + 1, '
      '    priority = -10, '
      '    status = CASE WHEN attempts + 1 >= ? THEN \'failed\' ELSE \'pending\' END, '
      '    updated_at = ? '
      'WHERE track_id = ?',
      [maxAttempts, now, trackId],
    );
  }

  Future<void> retryFailedJobs({
    required String ownerKey,
    required String provider,
  }) async {
    await ensureSchema();
    await _db.customStatement(
      'UPDATE connected_hydration_queue_table '
      'SET status = \'pending\', attempts = 0, priority = 0, updated_at = ? '
      'WHERE owner_key = ? AND provider = ? AND status = \'failed\'',
      [DateTime.now().millisecondsSinceEpoch, ownerKey, provider],
    );
  }

  Future<Map<String, ({int queued, int completed, int failed})>>
  countsByProvider({required String ownerKey}) async {
    await ensureSchema();
    final rows = await _db.customSelect(
      'SELECT provider, status, COUNT(*) AS cnt '
      'FROM connected_hydration_queue_table '
      'WHERE owner_key = ? '
      'GROUP BY provider, status',
      variables: [Variable.withString(ownerKey)],
    ).get();
    final accum = <String, ({int queued, int completed, int failed})>{};
    for (final r in rows) {
      final prov = r.read<String>('provider');
      final status = r.read<String>('status');
      final cnt = r.read<int>('cnt');
      final prev = accum[prov] ?? (queued: 0, completed: 0, failed: 0);
      accum[prov] = switch (status) {
        'pending' => (
          queued: prev.queued + cnt,
          completed: prev.completed,
          failed: prev.failed,
        ),
        'done' => (
          queued: prev.queued,
          completed: prev.completed + cnt,
          failed: prev.failed,
        ),
        'failed' => (
          queued: prev.queued,
          completed: prev.completed,
          failed: prev.failed + cnt,
        ),
        _ => prev,
      };
    }
    return accum;
  }
}
