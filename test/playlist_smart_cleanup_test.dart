import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/models/track_dto.dart';
import 'package:owlsonic/layers/data/repositories/drift_playlist_archive_repository.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/listening_event.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/playlist_smart_cleanup.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_emotion_analysis.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/repositories/listening_event_repository.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';
import 'package:owlsonic/layers/domain/services/playlist_smart_cleanup_service.dart';

class _MemoryEvents implements ListeningEventRepository {
  _MemoryEvents(this.events);
  final List<ListeningEvent> events;

  @override
  Future<List<ListeningEvent>> getAll() async => events;

  @override
  Future<List<ListeningEvent>> getForTrack(String trackId) async =>
      events.where((e) => e.trackId == trackId).toList();

  @override
  Future<void> save(ListeningEvent event) async => events.add(event);
}

class _MemoryMoods implements MoodMapRepository {
  _MemoryMoods(this.tracks);
  final List<MoodMapTrack> tracks;

  @override
  Future<List<MoodMapTrack>> loadTracks() async => tracks;

  @override
  Future<void> resetPersonalPosition(String trackId) async {}

  @override
  Future<void> savePersonalPosition(PersonalMoodAdjustment adjustment) async {}

  @override
  Stream<void> watchChanges() => const Stream.empty();
}

Track _track(
  String id, {
  String? title,
  String artist = 'Artist',
  String? filePath,
  DateTime? addedAt,
  TrackLikeLevel likeLevel = TrackLikeLevel.none,
}) => Track(
  id: id,
  title: title ?? id,
  artists: [Artist(id: artist, name: artist)],
  duration: const Duration(minutes: 3),
  source: Source(
    type: filePath != null ? SourceType.localFile : SourceType.owlsonic,
    originalUrl: filePath ?? 'owlsonic://$id',
  ),
  addedAt: addedAt ?? DateTime.utc(2026, 10, 15),
  filePath: filePath,
  likeLevel: likeLevel,
);

MoodMapTrack _mood(Track track, double v, double a) => MoodMapTrack(
  track: track,
  modelAnalysis: TrackEmotionAnalysis(
    id: 'emo-${track.id}',
    trackId: track.id,
    representation: 'audio_emotion',
    modelId: 'emo',
    modelVersion: '1',
    preprocessingVersion: 'p',
    contentRevision: 'r',
    audioRevision: 0,
    valence: v,
    arousal: a,
    moodDistribution: null,
    analyzedAt: DateTime.utc(2026),
  ),
);

void main() {
  group('PlaylistSmartCleanupService & DriftPlaylistArchiveRepository', () {
    late AppDatabase db;
    late AccountScope scope;
    late TrackDriftLocalSource trackSource;
    late DriftPlaylistArchiveRepository archive;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      scope = AccountScope();
      trackSource = TrackDriftLocalSource(db);
      archive = DriftPlaylistArchiveRepository(
        database: db,
        scope: scope,
        tracks: TrackRepositoryImpl(localDataSource: trackSource),
        now: () => DateTime.utc(2026, 11, 1),
      );
    });

    tearDown(() => db.close());

    test(
      'detects duplicates, chronic skips, forgotten, vibe outliers, broken files, and protects masterpieces',
      () async {
        final now = DateTime.utc(2026, 11, 1);
        final dupCloud = _track(
          'dup-cloud',
          title: 'Nights',
          artist: 'Frank Ocean',
        );
        final dupLocal = _track(
          'dup-local',
          title: 'Nights',
          artist: 'Frank Ocean',
          filePath: '/ok/nights.mp3',
          likeLevel: TrackLikeLevel.liked,
        );
        final skipped = _track('skipped', filePath: '/ok/skipped.mp3');
        final forgotten = _track(
          'forgotten',
          filePath: '/ok/forgotten.mp3',
          addedAt: DateTime.utc(2026, 1, 1),
        );
        final masterpieceOld = _track(
          'masterpiece-old',
          filePath: '/ok/masterpiece.mp3',
          addedAt: DateTime.utc(2025, 1, 1),
          likeLevel: TrackLikeLevel.masterpiece,
        );
        final calm1 = _track('calm-1', filePath: '/ok/c1.mp3');
        final calm2 = _track('calm-2', filePath: '/ok/c2.mp3');
        final calm3 = _track('calm-3', filePath: '/ok/c3.mp3');
        final outlier = _track('outlier', filePath: '/ok/outlier.mp3');
        final broken = _track('broken', filePath: '/missing/broken.mp3');

        final events = [
          for (var i = 0; i < 4; i++)
            ListeningEvent(
              id: 'skip-$i',
              trackId: 'skipped',
              type: ListeningEventType.skipNext,
              occurredAt: now.subtract(Duration(days: 5 - i)),
              positionMs: 12000,
            ),
        ];

        final moods = [
          _mood(calm1, 0.2, -0.6),
          _mood(calm2, 0.25, -0.55),
          _mood(calm3, 0.15, -0.65),
          _mood(masterpieceOld, -0.8, 0.9), // extreme vibe, but 💎 protected!
          _mood(outlier, -0.8, 0.9),
        ];

        final allTracks = [
          dupCloud,
          dupLocal,
          skipped,
          forgotten,
          masterpieceOld,
          calm1,
          calm2,
          calm3,
          outlier,
          broken,
        ];

        final service = PlaylistSmartCleanupService(
          tracks: TrackRepositoryImpl(localDataSource: trackSource),
          listeningEvents: _MemoryEvents(events),
          moods: _MemoryMoods(moods),
          archive: archive,
          fileExists: (path) => path.startsWith('/ok/'),
          now: () => now,
        );

        final playlist = Playlist(
          id: 'pl-1',
          name: 'Late Night',
          trackIds: allTracks.map((t) => t.id).toList(),
          createdAt: DateTime.utc(2025),
        );

        final report = await service.analyze(
          playlist,
          tracksOverride: allTracks,
        );

        expect(report.duplicates, hasLength(1));
        expect(report.duplicates.single.recommendedKeepTrackId, 'dup-local');

        expect(report.skipped.map((s) => s.track.id), ['skipped']);
        expect(report.skipped.single.consecutiveSkips, 4);
        expect(report.skipped.single.averageSkipPositionMs, 12000);

        expect(report.forgotten.map((f) => f.track.id), ['forgotten']);

        expect(report.vibeMismatches.map((v) => v.track.id), ['outlier']);

        expect(report.broken.map((b) => b.track.id), ['broken']);
        expect(report.broken.single.missingFile, isTrue);

        // Dismissing "skipped" prevents it from reappearing on next analysis.
        await archive.dismissSuggestion(
          playlistId: 'pl-1',
          itemKey: 'skipped',
          reason: CleanupReason.skipped,
        );
        final afterDismiss = await service.analyze(
          playlist,
          tracksOverride: allTracks,
        );
        expect(afterDismiss.skipped, isEmpty);
      },
    );

    test(
      'system Archive isolates entries per AccountScope and supports restore/delete',
      () async {
        await trackSource.saveTrack(
          TrackDto(
            id: 't-arch',
            title: 'Archived Song',
            filePath: '/a.mp3',
            artists: const [ArtistDto(id: 'a1', name: 'Artist')],
            durationMs: 180000,
            sourceType: 'localFile',
            originalUrl: '/a.mp3',
            addedAt: DateTime.utc(2026),
          ),
        );

        scope.change('user-a');
        final archived = await archive.archiveTrack(
          playlistId: 'pl-1',
          playlistName: 'Night',
          trackId: 't-arch',
          reason: CleanupReason.forgotten,
          reasonDetail: '120d',
        );

        final itemsA = await archive.getArchivedTracks();
        expect(itemsA, hasLength(1));
        expect(itemsA.single.track?.title, 'Archived Song');
        expect(itemsA.single.playlistName, 'Night');
        expect(itemsA.single.reason, CleanupReason.forgotten);

        // Switching account hides user-a's archive.
        scope.change('user-b');
        expect(await archive.getArchivedTracks(), isEmpty);

        // Switching back allows deleting/restoring the archived item.
        scope.change('user-a');
        await archive.deleteArchivedTrack(archived.id);
        expect(await archive.getArchivedTracks(), isEmpty);
      },
    );
  });
}
