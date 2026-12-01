import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/data/repositories/playback_session_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/playback_session.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/usecases/restore_playback_session_use_case.dart';

class _Tracks implements TrackRepository {
  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async => [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'direct provider queue restores by identity without storing an audio URL',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final snapshots = SharedPlayableSnapshotStore(db);
      final sessions = PlaybackSessionRepositoryImpl(db);
      await snapshots.saveDirect(
        const SharedPlayable(
          provider: 'soundcloud',
          providerTrackId: '77',
          title: 'Unsaved song',
          artists: ['Artist'],
        ),
      );
      await sessions.replace(
        PlaybackSession(
          queueTrackIds: const ['direct:soundcloud:77'],
          queueItemIds: const ['slot-1'],
          currentTrackId: 'direct:soundcloud:77',
          currentQueueItemId: 'slot-1',
          currentQueuePosition: 0,
          position: const Duration(seconds: 18),
          shuffleEnabled: false,
          loopMode: PlaybackLoopMode.off,
          updatedAt: DateTime.utc(2026),
        ),
      );
      final stored = await sessions.load();
      expect(stored?.queueTrackIds, ['direct:soundcloud:77']);
      final restored = await RestorePlaybackSessionUseCase(
        sessions: sessions,
        tracks: _Tracks(),
        sharedTracks: (ids) async {
          final saved = await snapshots.loadMany(ids);
          return {
            for (final entry in saved.entries)
              entry.key: entry.value.toTrack().copyWith(id: entry.key),
          };
        },
      )();
      expect(restored?.tracks.single.id, 'direct:soundcloud:77');
      expect(restored?.tracks.single.title, 'Unsaved song');
      expect(restored?.tracks.single.artists.single.name, 'Artist');
      expect(restored?.position, const Duration(seconds: 18));
      expect(restored?.tracks.single.filePath, isNull);
    },
  );
}
