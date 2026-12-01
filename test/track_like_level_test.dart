import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/models/track_dto.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/track_like_button.dart';

Track _sampleTrack({
  String id = 't-1',
  TrackLikeLevel likeLevel = TrackLikeLevel.none,
}) => Track(
  id: id,
  title: 'Nights',
  artists: const [Artist(id: 'a-1', name: 'Frank Ocean')],
  duration: const Duration(minutes: 5, seconds: 7),
  source: const Source(type: SourceType.localFile, originalUrl: '/nights.mp3'),
  addedAt: DateTime.utc(2026),
  filePath: '/nights.mp3',
  likeLevel: likeLevel,
);

void main() {
  group('TrackLikeLevel persistence', () {
    late AppDatabase db;
    late TrackDriftLocalSource source;
    late TrackRepositoryImpl repo;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      source = TrackDriftLocalSource(db);
      repo = TrackRepositoryImpl(localDataSource: source);
    });

    tearDown(() => db.close());

    test('persists and reads back all TrackLikeLevel values', () async {
      await source.saveTrack(
        TrackDto(
          id: 't-1',
          title: 'Nights',
          filePath: '/nights.mp3',
          artists: const [ArtistDto(id: 'a-1', name: 'Frank Ocean')],
          durationMs: 307000,
          sourceType: 'localFile',
          originalUrl: '/nights.mp3',
          addedAt: DateTime.utc(2026),
        ),
      );

      expect((await repo.getTrackById('t-1'))!.likeLevel, TrackLikeLevel.none);

      for (final level in [
        TrackLikeLevel.liked,
        TrackLikeLevel.onRepeat,
        TrackLikeLevel.masterpiece,
        TrackLikeLevel.none,
      ]) {
        await repo.setLikeLevel('t-1', level);
        final loaded = await repo.getTrackById('t-1');
        expect(loaded!.likeLevel, level);
      }
    });
  });

  group('TrackLikeButton widget', () {
    testWidgets('tap toggles none -> liked and liked -> none', (tester) async {
      final changes = <TrackLikeLevel>[];
      var track = _sampleTrack();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => TrackLikeButton(
                track: track,
                onLevelChanged: (next) {
                  changes.add(next);
                  setState(() => track = track.copyWith(likeLevel: next));
                },
              ),
            ),
          ),
        ),
      );

      final button = find.byKey(const ValueKey('track-like-button-t-1'));
      await tester.tap(button);
      await tester.pump();
      expect(changes, [TrackLikeLevel.liked]);

      await tester.tap(button);
      await tester.pump();
      expect(changes, [TrackLikeLevel.liked, TrackLikeLevel.none]);
    });

    testWidgets(
      'long-press opens menu allowing masterpiece selection, quick playlist add, and Wave block',
      (tester) async {
        final changes = <TrackLikeLevel>[];
        final addedPlaylists = <String>[];
        var blocked = false;
        final playlist = PlaylistSummary(
          id: 'pl-1',
          name: 'Night Drive',
          trackCount: 4,
          revision: 0,
          createdAt: DateTime.utc(2026),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TrackLikeButton(
                track: _sampleTrack(likeLevel: TrackLikeLevel.liked),
                quickPlaylists: [playlist],
                onLevelChanged: changes.add,
                onQuickAddToPlaylist: (p) => addedPlaylists.add(p.id),
                onBlockInWave: () => blocked = true,
              ),
            ),
          ),
        );

        await tester.longPress(
          find.byKey(const ValueKey('track-like-button-t-1')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('like-tier-masterpiece')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('like-tier-masterpiece')));
        await tester.pumpAndSettle();
        expect(changes, [TrackLikeLevel.masterpiece]);

        // Re-open menu and tap "Not my vibe"
        await tester.longPress(
          find.byKey(const ValueKey('track-like-button-t-1')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('like-not-my-vibe')));
        await tester.pumpAndSettle();
        expect(blocked, isTrue);
        expect(changes.last, TrackLikeLevel.none);
        expect(addedPlaylists, isEmpty);
      },
    );
  });
}
