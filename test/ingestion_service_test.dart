import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_service.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_worker.dart';
import 'package:owlsonic/core/services/ingestion/contribution_eligibility.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:owlsonic/core/services/ingestion/sharing_service.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_owlsonic_backend.dart';

Track track({
  required SourceType type,
  String id = 't1',
  String? identity,
  String? file = 'a.m4a',
}) => Track(
  id: id,
  contentIdentity: identity,
  title: 't',
  artists: const [],
  duration: const Duration(minutes: 3),
  source: Source(type: type, originalUrl: 'https://x.test/a'),
  addedAt: DateTime.utc(2026),
  filePath: file,
);

Map<String, Object?> sharing({required bool on, int accepted = 1}) => {
  'contribute_shared_audio': on,
  'accepted_consent_version': on ? accepted : null,
  'current_consent_version': 2,
  'reconsent_required': !on,
};

void main() {
  group('eligibility', () {
    test('a provider download with its own identity is eligible', () {
      final check = checkContribution(
        track(type: SourceType.youtube, identity: 'youtube:abc'),
      );
      expect(check.isEligible, isTrue);
      expect(check.claim!.key, 'youtube:abc');
      expect(
        checkContribution(
          track(type: SourceType.soundcloud, identity: 'soundcloud:7'),
        ).isEligible,
        isTrue,
      );
    });

    test(
      'private cloud tracks, own imports and Spotify matches are never offered',
      () {
        expect(
          checkContribution(
            track(type: SourceType.owlsonic, identity: 'owlsonic:x'),
          ).reason,
          ContributionIneligible.privateCloudTrack,
        );
        expect(
          checkContribution(
            track(type: SourceType.localFile, identity: 'local:sha256:a'),
          ).reason,
          ContributionIneligible.notFromProvider,
        );
        expect(
          checkContribution(
            track(type: SourceType.spotify, identity: 'youtube:matched'),
          ).reason,
          ContributionIneligible.notFromProvider,
        );
      },
    );

    test('no file or no identity: not eligible', () {
      expect(
        checkContribution(
          track(type: SourceType.youtube, identity: 'youtube:a', file: null),
        ).reason,
        ContributionIneligible.noFile,
      );
      expect(
        checkContribution(track(type: SourceType.youtube)).reason,
        ContributionIneligible.noProviderIdentity,
      );
    });
  });

  group('sharing service', () {
    late FakeCloud cloud;
    late AccountScope scope;
    late SharingService service;
    var withdrawn = 0;

    setUp(() async {
      withdrawn = 0;
      cloud = FakeCloud(initialTokens: tokens());
      await cloud.session.restore();
      scope = AccountScope()..change('acc-a');
      service = SharingService(
        api: OwlSonic2Api(cloud.client),
        scope: scope,
        onWithdrawn: () async => withdrawn++,
      );
    });

    test('off by default; unknown state counts as off', () async {
      expect(service.isOn, isFalse);
      cloud.backend.on(
        'GET /v1/me/sharing',
        (_) => FakeReply(200, sharing(on: false)),
      );
      await service.refresh();
      expect(service.isOn, isFalse);
      expect(service.state.value!.reconsentRequired, isTrue);
    });

    test('opting in sends the version the user was shown', () async {
      cloud.backend.on(
        'PUT /v1/me/sharing',
        (_) => FakeReply(200, sharing(on: true, accepted: 2)),
      );
      expect(await service.optIn(shownConsentVersion: 2), SharingChange.done);
      expect(service.isOn, isTrue);
      expect(cloud.backend.to('PUT /v1/me/sharing').single.json, {
        'contribute_shared_audio': true,
        'consent_version': 2,
      });
    });

    test('a changed consent text asks again instead of guessing', () async {
      cloud.backend
        ..on(
          'PUT /v1/me/sharing',
          (_) => FakeReply.error(409, 'CONSENT_VERSION_MISMATCH'),
        )
        ..on('GET /v1/me/sharing', (_) => FakeReply(200, sharing(on: false)));
      expect(
        await service.optIn(shownConsentVersion: 1),
        SharingChange.needsReconsent,
      );
      expect(service.isOn, isFalse);
      expect(service.state.value!.currentConsentVersion, 2);
    });

    test('withdrawal turns it off and stops pending contributions', () async {
      cloud.backend.on(
        'PUT /v1/me/sharing',
        (_) => FakeReply(200, sharing(on: false)),
      );
      expect(await service.withdraw(), SharingChange.done);
      await Future<void>.delayed(Duration.zero);
      expect(withdrawn, 1);
    });

    test('the state is dropped when the account changes', () async {
      cloud.backend.on(
        'GET /v1/me/sharing',
        (_) => FakeReply(200, sharing(on: true)),
      );
      await service.refresh();
      expect(service.isOn, isTrue);
      scope.change('acc-b');
      expect(service.isOn, isFalse);
      expect(service.state.value, isNull);
    });

    test('a failed load keeps nothing on', () async {
      cloud.backend.offline = true;
      await service.refresh();
      expect(service.isOn, isFalse);
    });
  });

  group('ingestion service', () {
    late AppDatabase db;
    late AudioIngestionJobStore store;
    late AccountScope scope;
    late AudioIngestionService service;
    late FakeCloud cloud;
    var sharingOn = true;
    var serverOn = true;
    var cancelled = <String>[];

    setUp(() async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      addTearDown(() => SharedPreferencesAsyncPlatform.instance = null);
      sharingOn = true;
      serverOn = true;
      cancelled = [];
      cloud = FakeCloud(initialTokens: tokens());
      await cloud.session.restore();
      db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      store = AudioIngestionJobStore(db);
      scope = AccountScope()..change('acc-a');
      cloud.backend.on(
        'GET /v1/me/sharing',
        (_) => FakeReply(200, sharing(on: false)),
      );
      cloud.backend.on(
        'DELETE /v1/audio-ingestions/x',
        (_) => const FakeReply(204),
      );
      final worker = _RecordingWorker(
        store: store,
        api: OwlSonic2Api(cloud.client),
        scope: scope,
        cancelled: cancelled,
      );
      service = AudioIngestionService(
        store: store,
        worker: worker,
        scope: scope,
        sharingOn: () => sharingOn,
        serverEnabled: () => serverOn,
      );
      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 't1',
              title: 't',
              sourceType: 'youtube',
              sourceUri: 'x',
              pathToFile: const Value('a.m4a'),
            ),
          );
    });

    Track eligible() =>
        track(type: SourceType.youtube, identity: 'youtube:abc');

    test('a fresh eligible download is queued with its claim', () async {
      final job = await service.onTrackReady(eligible());
      expect(job!.claimProvider, 'youtube');
      expect(job.claimProviderTrackId, 'abc');
      expect(job.ownerKey, 'acc-a');
      expect(job.state, AudioIngestionState.queued);
    });

    test(
      'sharing off or server off: nothing is queued (never retroactive)',
      () async {
        sharingOn = false;
        expect(await service.onTrackReady(eligible()), isNull);
        sharingOn = true;
        serverOn = false;
        expect(await service.onTrackReady(eligible()), isNull);
        expect(await store.listFor('acc-a'), isEmpty);
      },
    );

    test('ineligible tracks and signed-out state queue nothing', () async {
      expect(
        await service.onTrackReady(
          track(type: SourceType.owlsonic, identity: 'owlsonic:x'),
        ),
        isNull,
      );
      scope.change(null);
      expect(await service.onTrackReady(eligible()), isNull);
    });

    test('the same download twice is one job', () async {
      final a = await service.onTrackReady(eligible());
      final b = await service.onTrackReady(eligible());
      expect(b!.id, a!.id);
    });

    test('withdrawal cancels every pending job of the account only', () async {
      await service.onTrackReady(eligible());
      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 't2',
              title: 't',
              sourceType: 'youtube',
              sourceUri: 'x',
              pathToFile: const Value('b.m4a'),
            ),
          );
      await store.enqueue(
        ownerKey: 'acc-b',
        trackId: 't2',
        filePath: 'b.m4a',
        consentGiven: true,
        claimProvider: 'youtube',
        claimProviderTrackId: 'z',
      );

      await service.onSharingWithdrawn();

      expect(cancelled, hasLength(1));
      final mine = await store.listFor('acc-a');
      expect(mine.single.state, AudioIngestionState.cancelled);
      expect(
        (await store.listFor('acc-b')).single.state,
        AudioIngestionState.queued,
      );
    });

    Future<AudioIngestionJob> failedJob(String code) async {
      final job = (await service.onTrackReady(eligible()))!;
      await (db.update(
        db.audioIngestionJobTable,
      )..where((r) => r.id.equals(job.id))).write(
        AudioIngestionJobTableCompanion(
          state: Value(AudioIngestionState.failed.name),
          lastErrorCode: Value(code),
        ),
      );
      return (await store.get(job.id))!;
    }

    test(
      'a failed upload can be retried as a NEW whole-file job; the record stays',
      () async {
        final failed = await failedJob('SERVICE_GONE');
        expect(service.canRetry(failed), isTrue);
        final again = await service.retry(failed.id);
        expect(again, isNotNull);
        expect(again!.id, isNot(failed.id));
        expect(again.state, AudioIngestionState.queued);
        expect(again.claimProviderTrackId, 'abc');
        expect(again.filePath, failed.filePath);
        expect((await store.get(failed.id))!.state, AudioIngestionState.failed);
      },
    );

    test('failures a second attempt cannot fix offer no retry', () async {
      for (final code in AudioIngestionService.permanentFailures) {
        final failed = await failedJob(code);
        expect(service.canRetry(failed), isFalse, reason: code);
        expect(await service.retry(failed.id), isNull, reason: code);
        await (db.delete(
          db.audioIngestionJobTable,
        )..where((r) => r.id.equals(failed.id))).go();
      }
    });

    test(
      'no retry while sharing is off, the server is off, or for another account',
      () async {
        final failed = await failedJob('SERVICE_GONE');
        sharingOn = false;
        expect(service.canRetry(failed), isFalse);
        sharingOn = true;
        serverOn = false;
        expect(await service.retry(failed.id), isNull);
        serverOn = true;
        scope.change('acc-b');
        expect(service.canRetry(failed), isFalse);
        expect(await service.retry(failed.id), isNull);
      },
    );

    test(
      'a job that is not failed (cancelled, running) is never retried',
      () async {
        final job = (await service.onTrackReady(eligible()))!;
        expect(service.canRetry(job), isFalse, reason: 'queued');
        await store.cancelJob(job.id);
        expect(
          service.canRetry((await store.get(job.id))!),
          isFalse,
          reason: 'cancelled stays cancelled',
        );
      },
    );
  });
}

/// A worker whose `cancel` records the call (the real one needs a server).
class _RecordingWorker extends AudioIngestionWorker {
  _RecordingWorker({
    required super.store,
    required super.api,
    required super.scope,
    required this.cancelled,
  }) : _store = store,
       super(
         digests: const FileDigestService(appDir: '/nonexistent'),
         settings: IngestionPolicySettings.new,
         conditions: _unmetered,
         cellular: _ledger,
         ingestionEnabled: _no,
       );

  final AudioIngestionJobStore _store;
  final List<String> cancelled;

  static Future<DeviceConditions> _unmetered() async =>
      const DeviceConditions(network: NetworkKind.unmetered);
  static final _ledger = CellularUsageLedger(
    preferences: SharedPreferencesAsync(),
  );
  static bool _no() => false;

  @override
  Future<void> cancel(String jobId) async {
    cancelled.add(jobId);
    await _store.cancelJob(jobId);
  }
}
