import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_worker.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:owlsonic/core/services/recommendation/wave_candidate_source.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'live_env.dart';

/// Home sections and Wave candidates over a real, operator-verified shared
/// asset. VERIFIED_REAL_HTTP (no decoded audio here).
void main() {
  final env = LiveEnv.tryLoad();
  final skip = env == null ? LiveEnv.skipReason : null;

  late LiveClient a;
  late LiveClient b;
  late OwlSonic2Api apiA;
  late OwlSonic2Api apiB;
  late Directory dir;
  late AppDatabase db;
  final tag = DateTime.now().microsecondsSinceEpoch.toString();
  late String assetId;

  setUpAll(() async {
    if (env == null) return;
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    dir = await Directory.systemTemp.createTemp('owl_live_hw_');
    final ff = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=${700 + int.parse(tag.substring(tag.length - 3))}:duration=4',
      '-metadata',
      'title=HOME-WAVE',
      '${dir.path}/song.mp3',
    ]);
    expect(ff.exitCode, 0);
    a = env.newClient(installation: 'live-hw-a-$tag');
    b = env.newClient(installation: 'live-hw-b-$tag');
    await a.createAccountAndLogin('hw-a');
    await b.createAccountAndLogin('hw-b');
    apiA = OwlSonic2Api(a.client);
    apiB = OwlSonic2Api(b.client);
    db = AppDatabase(NativeDatabase.memory());

    // A contributes, the dev operator verifies (fixture basis).
    final s = await apiA.sharing();
    await apiA.setSharing(
      contribute: true,
      consentVersion: s.currentConsentVersion,
    );
    final store = AudioIngestionJobStore(db);
    final worker = AudioIngestionWorker(
      store: store,
      api: apiA,
      digests: FileDigestService(appDir: dir.path),
      scope: AccountScope()..change('account-a'),
      settings: IngestionPolicySettings.new,
      conditions: () async =>
          const DeviceConditions(network: NetworkKind.unmetered),
      cellular: CellularUsageLedger(preferences: SharedPreferencesAsync()),
      ingestionEnabled: () => true,
      pollDelay: const Duration(seconds: 1),
    );
    await db
        .into(db.trackTable)
        .insert(
          TrackTableCompanion.insert(
            id: 'hw-track',
            title: 'HW',
            sourceType: 'youtube',
            sourceUri: 'x',
            pathToFile: const Value('song.mp3'),
          ),
        );
    final job = await store.enqueue(
      ownerKey: 'account-a',
      trackId: 'hw-track',
      filePath: 'song.mp3',
      consentGiven: true,
      claimProvider: 'fixture',
      claimProviderTrackId: 'hw-$tag',
    );
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    AudioIngestionJob? current;
    while (DateTime.now().isBefore(deadline)) {
      await worker.runOnce();
      current = await store.get(job.id);
      if (current!.state.isTerminal) break;
      await Future<void>.delayed(const Duration(milliseconds: 700));
    }
    expect(
      current!.state,
      AudioIngestionState.done,
      reason: current.lastErrorCode ?? '',
    );
    assetId = (await apiA.ingestions()).items
        .firstWhere((x) => x.claim.providerTrackId == 'hw-$tag')
        .assetId!;
    final link = await env.operator('link-id', [assetId]);
    // Home/Wave offer only catalog-backed links.
    await env.operator('seed-catalog', ['hw-$tag', 'Home Wave Song']);
    await env.operator('verify-link', [link['link_id'] as String]);

    // Optional hand-off to integration_test/ (decoded playback on a device):
    // throwaway dev credentials, written outside the repository.
    final out = Platform.environment['OWLSONIC_PLAYBACK_OUT'];
    if (out != null) {
      final tokens = b.tokenStore.tokens!;
      File(out).writeAsStringSync(
        jsonEncode({
          'OWLSONIC_API_BASE_URL': env.baseUrl,
          'LIVE_ASSET_ID': assetId,
          'LIVE_ACCESS_TOKEN': tokens.accessToken,
        }),
      );
    }
  });

  tearDownAll(() async {
    if (env == null) return;
    await db.close();
    await dir.delete(recursive: true);
    SharedPreferencesAsyncPlatform.instance = null;
  });

  test(
    '1. Home shows the verified shared asset to another account and it plays by id',
    () async {
      final home = await apiB.home();
      final shared = home.sections.firstWhere(
        (s) => s.id == HomeSectionId.sharedNew,
      );
      HomeItem? mine;
      for (var i = 0; i < 20 && mine == null; i++) {
        mine = (await apiB.homeSection(
          HomeSectionId.sharedNew.name == 'sharedNew' ? 'shared_new' : '',
        )).items.where((x) => x.id == assetId).firstOrNull;
        if (mine == null)
          await Future<void>.delayed(const Duration(seconds: 1));
      }
      expect(shared.status, isNot(HomeSectionStatus.degraded));
      expect(mine, isNotNull, reason: 'the verified asset is in shared_new');
      expect(mine!.kind, HomeRefKind.sharedAsset);
      expect(mine.availability, HomeAvailability.sharedReady);

      final hit = await apiB.resolveAsset(
        assetId,
        supportedContainers: const ['mp3', 'm4a'],
      );
      expect(
        hit,
        isA<ResolveAvailable>(),
        reason: 'plays without saving: no Track row, no provider id',
      );
      expect(
        (await apiB.externalItems()).items,
        isEmpty,
        reason: 'nothing was saved',
      );
    },
    skip: skip,
  );

  test(
    '2. Home pagination: a small limit returns a cursor that is used unchanged',
    () async {
      final first = await apiB.homeSection('shared_new', limit: 1);
      expect(first.items.length, lessThanOrEqualTo(1));
      if (first.nextCursor != null) {
        final second = await apiB.homeSection(
          'shared_new',
          limit: 1,
          cursor: first.nextCursor,
        );
        expect(
          second.items.map((e) => e.id),
          isNot(contains(first.items.single.id)),
        );
      }
    },
    skip: skip,
  );

  test(
    '3. Wave candidates carry a full embedding and the asset resolves by id',
    () async {
      WavePage? page;
      ServerWaveCandidate? mine;
      for (var i = 0; i < 40 && mine == null; i++) {
        page = await apiB.waveCandidates(limit: 50, kinds: {'shared'});
        mine = page.items.where((c) => c.id == assetId).firstOrNull;
        if (mine == null)
          await Future<void>.delayed(const Duration(seconds: 2));
      }
      expect(
        mine,
        isNotNull,
        reason: 'the analysis runner (fake ML worker) analysed the asset',
      );
      expect(mine!.availability, WaveAvailability.sharedReady);
      expect(mine.analysis.embedding.length, mine.analysis.embeddingDimension);
      expect(await apiB.resolveAsset(assetId), isA<ResolveAvailable>());
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    '4. WaveCandidateSource pulls real pages with the opaque cursor',
    () async {
      final scope = AccountScope()..change('account-b');
      final source = WaveCandidateSource(
        api: apiB,
        scope: scope,
        isEnabled: () => true,
        pageSize: 1,
      );
      final got = await source.take(3);
      expect(got, isNotEmpty);
      expect(
        got.map((c) => c.id).toSet().length,
        got.length,
        reason: 'no repeats across pages',
      );
    },
    skip: skip,
  );

  test(
    '5. every candidate the contributor is offered has a full embedding',
    () async {
      final page = await apiA.waveCandidates(limit: 50);
      for (final c in page.items) {
        expect(c.analysis.embedding.length, c.analysis.embeddingDimension);
      }
    },
    skip: skip,
  );
}
