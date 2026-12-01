import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/recommendation/similar_shared_service.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/wave/ui/similar_songs_sheet.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/ux_harness.dart';

const _seed = '018f2c3a-0000-7000-8000-0000000000a5';

Object _fx(String name) =>
    jsonDecode(
          File('test/contract/fixtures/$name.json')
              .readAsStringSync()
              .replaceAllMapped(
                RegExp(r'<uuid-(\d+)>'),
                (m) => '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
              )
              .replaceAll('<timestamp>', '2026-10-23T10:00:00Z')
              .replaceAll('<cursor>', 'c1'),
        )
        as Object;

void main() {
  useTestLocalization();
  late FakeCloud cloud;
  late AppDatabase db;
  late AccountScope scope;
  late SharedPlayableSnapshotStore snapshots;
  late SimilarSharedService service;
  var enabled = true;
  const route = 'GET /v1/wave/candidates';

  setUp(() async {
    enabled = true;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    scope = AccountScope()..change('acc-a');
    snapshots = SharedPlayableSnapshotStore(db);
    service = SimilarSharedService(
      api: OwlSonic2Api(cloud.client),
      scope: scope,
      snapshots: snapshots,
      isEnabled: () => enabled,
    );
  });

  test(
    'a seeded page becomes playable shared songs, shared kind only, and is remembered',
    () async {
      cloud.backend.on(
        route,
        (_) => FakeReply(200, _fx('wave_more_like_this')),
      );
      final outcome = await service.find(_seed);
      final found = outcome as SimilarFound;
      expect(found.songs, isNotEmpty);
      expect(found.songs.every((s) => s.playable.isAsset), isTrue);
      final q = cloud.backend.to(route).single.query;
      expect(q['seed_asset_id'], _seed);
      expect(q['kinds'], 'shared');
      final stored = await snapshots.loadMany([
        found.songs.first.playable.ref.storageKey,
      ]);
      expect(stored, isNotEmpty);
    },
  );

  test(
    'not analysed is its own outcome, never an error and never invented songs',
    () async {
      cloud.backend.on(
        route,
        (_) => FakeReply(200, _fx('wave_more_like_this_seed_not_analyzed')),
      );
      expect(await service.find(_seed), isA<SimilarSeedNotAnalyzed>());
    },
  );

  test(
    'empty analysed page, unavailable seed, route off and offline are told apart',
    () async {
      final page = Map<String, dynamic>.from(_fx('wave_more_like_this') as Map)
        ..['items'] = [];
      cloud.backend.on(route, (_) => FakeReply(200, page));
      expect(await service.find(_seed), isA<SimilarNone>());

      cloud.backend.on(
        route,
        (_) => FakeReply(404, _fx('error_wave_seed_not_found')),
      );
      expect(await service.find(_seed), isA<SimilarSeedUnavailable>());

      cloud.backend.on(route, (_) => FakeReply.error(404, 'NOT_FOUND'));
      expect(
        await service.find(_seed),
        isA<SimilarFailed>(),
        reason: 'gated route is off',
      );

      cloud.backend.offline = true;
      expect(await service.find(_seed), isA<SimilarFailed>());
      cloud.backend.offline = false;

      enabled = false;
      expect(await service.find(_seed), isA<SimilarFailed>());
      expect(
        cloud.backend.to(route),
        hasLength(3),
        reason: 'nothing asked while the feature is off',
      );
    },
  );

  test('an answer for a previous account is dropped', () async {
    cloud.backend.on(route, (_) {
      scope.change('acc-b');
      return FakeReply(200, _fx('wave_more_like_this'));
    });
    expect(await service.find(_seed), isA<SimilarFailed>());
  });

  test('queueSongsNext dispatches atomic PlayerTracksQueuedNext in order', () {
    final bloc = RecordingPlayerBloc(
      PlayerState(
        queue: [
          localTrack('a', 'A'),
          localTrack('b', 'B'),
          localTrack('c', 'C'),
        ],
        queueItemIds: const ['1', '2', '3'],
        currentIndex: 0,
      ),
    );
    final songs = [
      for (final n in ['x', 'y'])
        SimilarSong(SharedPlayable.asset(assetId: n, title: n), .9),
    ];
    queueSongsNext(bloc, songs);
    final queued = bloc.events.single as PlayerTracksQueuedNext;
    expect(queued.tracks.map((t) => t.id).toList(), ['shared:x', 'shared:y']);
  });

  testWidgets('the sheet lists songs with their match and queues them next', (
    tester,
  ) async {
    final songs = [
      const SimilarSong(
        SharedPlayable.asset(assetId: 'x', title: 'Song X', artists: ['Art']),
        .876,
      ),
    ];
    List<SimilarSong>? queued;
    await pumpApp(
      tester,
      theme: ThemeData(),
      home: Scaffold(
        body: SimilarSongsView(
          load: () async => SimilarFound(songs),
          onQueueNext: (s) => queued = s,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Song X'), findsOneWidget);
    expect(find.text('Art · 88% match'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('similar-queue-next')));
    expect(queued, songs);
  });

  testWidgets(
    'not analysed, none, unavailable and failed each have clear text; failed can retry',
    (tester) async {
      var n = 0;
      final outcomes = <SimilarOutcome>[
        const SimilarSeedNotAnalyzed(),
        const SimilarNone(),
        const SimilarSeedUnavailable(),
        const SimilarFailed(),
      ];
      for (final (i, key) in [
        'similar-not-analyzed',
        'similar-none',
        'similar-unavailable',
        'similar-failed',
      ].indexed) {
        n = i;
        await pumpApp(
          tester,
          theme: ThemeData(),
          home: Scaffold(
            body: SimilarSongsView(
              key: UniqueKey(),
              load: () async => outcomes[n],
              onQueueNext: (_) {},
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: key);
      }
      expect(find.byKey(const ValueKey('similar-retry')), findsOneWidget);
    },
  );

  testWidgets('Russian', (tester) async {
    await pumpApp(
      tester,
      theme: ThemeData(),
      locale: const Locale('ru'),
      home: Scaffold(
        body: SimilarSongsView(
          load: () async => const SimilarSeedNotAnalyzed(),
          onQueueNext: (_) {},
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('ещё не проанализирована'), findsOneWidget);
  });
}
