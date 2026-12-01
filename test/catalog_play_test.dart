import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/presentation/features/catalog/ui/catalog_playback.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/ux_harness.dart';

Object _fixture(String name) =>
    jsonDecode(
          File('test/contract/fixtures/$name.json')
              .readAsStringSync()
              .replaceAllMapped(
                RegExp(r'<uuid-(\d+)>'),
                (m) => '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
              )
              .replaceAll('<timestamp>', '2099-01-01T00:00:00Z')
              .replaceAll(
                RegExp(r'<signed-url[^>]*>'),
                'https://storage.example.com/a?sig=x',
              ),
        )
        as Object;

const _caps = CatalogCapabilities(
  search: true,
  metadata: true,
  charts: false,
  playback: false,
  offline: false,
  requiresUserAuth: false,
  regionRestricted: false,
);

CatalogSource _src(String provider, String id) => CatalogSource(
  provider: provider,
  providerTrackId: id,
  availability: 'unknown',
  capabilities: _caps,
);

CatalogTrack _track(List<CatalogSource> sources) => CatalogTrack(
  id: 'cat-1',
  title: 'Teardrop',
  version: const CatalogVersion(kind: 'original'),
  artists: const [CatalogArtistRef(id: 'a', name: 'Massive Attack')],
  sources: sources,
  durationMs: 3000,
);

class _Launcher implements SharedPlaybackLauncher {
  final prepared = <SharedPlayable>[];
  @override
  Future<SharedLaunch> prepare(SharedPlayable p, {Duration? within}) async {
    prepared.add(p);
    return SharedReady(p.toTrack());
  }

  @override
  void prefetch(Iterable<SharedPlayable> playables) {}
  @override
  Duration get startBudget => Duration.zero;
}

void main() {
  useTestLocalization();
  late FakeCloud cloud;
  late OwlSonic2Api api;
  late RecordingPlayerBloc player;
  late _Launcher launcher;

  setUp(() async {
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    api = OwlSonic2Api(cloud.client);
    player = RecordingPlayerBloc();
    launcher = _Launcher();
  });

  Future<CatalogPlayOutcome> play(
    WidgetTester tester,
    CatalogTrack track,
  ) async {
    CatalogPlayOutcome? outcome;
    await pumpApp(
      tester,
      theme: ThemeData(),
      providers: [BlocProvider<PlayerBloc>.value(value: player)],
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async => outcome = await playCatalogTrack(
              context,
              track,
              api: api,
              launcher: launcher,
            ),
            child: const Text('go'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    for (var i = 0; i < 20 && outcome == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 25));
    }
    return outcome!;
  }

  testWidgets(
    'a verified stream plays by asset id and the catalog id was sent',
    (tester) async {
      cloud.backend.on(
        'POST /v1/playback/resolve',
        (_) => FakeReply(200, _fixture('playback_resolve_available')),
      );
      final outcome = await play(tester, _track([_src('musicbrainz', 'mb-9')]));
      expect(outcome, CatalogPlayOutcome.started);

      final sent = cloud.backend.to('POST /v1/playback/resolve').single.json;
      expect(sent['provider'], 'musicbrainz');
      expect(sent['catalog_track_id'], 'cat-1');
      final queued = (player.events.single as PlayerQueueSet).tracks.single;
      expect(
        queued.id,
        startsWith('shared:'),
        reason: 'a shared asset, not a Library row',
      );
      expect(queued.filePath, isNull);
      expect(launcher.prepared.single.title, 'Teardrop');
    },
  );

  testWidgets('no verified audio: nothing queued, honest outcome', (
    tester,
  ) async {
    cloud.backend.on(
      'POST /v1/playback/resolve',
      (_) => FakeReply(200, _fixture('playback_resolve_no_asset')),
    );
    final outcome = await play(tester, _track([_src('musicbrainz', 'mb-9')]));
    expect(outcome, CatalogPlayOutcome.noStream);
    expect(player.events, isEmpty);
  });

  testWidgets('the next source is tried when the first has none', (
    tester,
  ) async {
    var calls = 0;
    cloud.backend.on('POST /v1/playback/resolve', (r) {
      calls++;
      return calls == 1
          ? FakeReply(200, _fixture('playback_resolve_no_asset'))
          : FakeReply(200, _fixture('playback_resolve_available'));
    });
    final outcome = await play(
      tester,
      _track([_src('musicbrainz', 'mb-9'), _src('youtube', 'yt-1')]),
    );
    expect(outcome, CatalogPlayOutcome.started);
    expect(calls, 2);
  });

  testWidgets('temporarily unavailable is "busy", not "no stream"', (
    tester,
  ) async {
    cloud.backend.on(
      'POST /v1/playback/resolve',
      (_) =>
          FakeReply(200, _fixture('playback_resolve_temporarily_unavailable')),
    );
    expect(
      await play(tester, _track([_src('youtube', 'yt-1')])),
      CatalogPlayOutcome.busy,
    );
    expect(player.events, isEmpty);
  });

  testWidgets('a route that answers 404 means the feature is off', (
    tester,
  ) async {
    cloud.backend.on(
      'POST /v1/playback/resolve',
      (_) => FakeReply.error(404, 'NOT_FOUND'),
    );
    expect(
      await play(tester, _track([_src('youtube', 'yt-1')])),
      CatalogPlayOutcome.featureOff,
    );
  });

  test('only a streaming provider identity can be saved', () {
    expect(saveableSource(_track([_src('musicbrainz', 'mb')])), isNull);
    expect(
      saveableSource(
        _track([_src('musicbrainz', 'mb'), _src('soundcloud', 'sc')]),
      )?.providerTrackId,
      'sc',
    );
    expect(
      const SharedAssetRef('x').storageKey,
      'shared:x',
      reason: 'sanity: queue ids for assets are typed',
    );
  });
}
