import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_worker.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/openapi_validator.dart';

const _time = '2026-10-23T10:00:00Z';

/// A tiny model of the backend's ingestion API (contract 8d53911b): states
/// created -> uploaded -> processing -> processed -> finalized, an
/// Idempotency-Key that replays, and switches to inject failures.
class _Server {
  _Server(this.contract);
  final OpenApiContract contract;
  var sharingOn = true;
  final sessions = <String, Map<String, Object?>>{};
  final byKey = <String, String>{};
  final calls = <String>[];
  final received = <String, Uint8List>{};
  var nextId = 1;
  FakeReply Function(String existingId)? alreadyActiveReply;

  /// Hooks to inject trouble.
  void Function(String id)? afterUploadStored;
  FakeReply? Function(String route)? failure;
  int processingPolls = 1;
  final _polls = <String, int>{};
  void Function()? onCreate;

  String _id() =>
      '018f2c3a-0000-7000-8000-${(nextId++).toString().padLeft(12, '0')}';

  Map<String, Object?> view(String id) {
    final s = sessions[id]!;
    final out = {
      'id': id,
      'state': s['state'],
      'purpose': 'shared_candidate',
      'source_sha256': s['source_sha256'],
      'size_bytes': s['size_bytes'],
      'claim': s['claim'],
      'hints': {'artist': null, 'duration_ms': null, 'title': null},
      'asset_id': s['state'] == 'finalized'
          ? '018f2c3a-0000-7000-8000-0000000000aa'
          : null,
      'reject_code': s['reject_code'],
      'retry_after_seconds': null,
      'created_at': _time,
      'updated_at': _time,
      'expires_at': '2026-10-24T10:00:00Z',
    };
    final errors = contract.validate('IngestionView', out);
    if (errors.isNotEmpty) throw StateError('server view invalid: $errors');
    return out;
  }

  void install(FakeOwlSonicBackend b) {
    FakeReply guard(String route, FakeReply Function() make) {
      calls.add(route);
      return failure?.call(route) ?? make();
    }

    b.on(
      'GET /v1/me/sharing',
      (_) => guard(
        'sharing',
        () => FakeReply(200, {
          'contribute_shared_audio': sharingOn,
          'accepted_consent_version': sharingOn ? 1 : null,
          'current_consent_version': 1,
          'reconsent_required': !sharingOn,
        }),
      ),
    );
    b.on(
      'POST /v1/audio-ingestions',
      (r) => guard('create', () {
        onCreate?.call();
        final key = r.headers['Idempotency-Key'] as String;
        if (!sharingOn) return FakeReply.error(403, 'SHARING_CONSENT_REQUIRED');
        final replay = byKey[key];
        if (replay != null) return FakeReply(200, view(replay));
        final body = r.json;
        final active = sessions.entries.where(
          (e) =>
              e.value['source_sha256'] == body['source_sha256'] &&
              ![
                'finalized',
                'rejected',
                'expired',
                'cancelled',
              ].contains(e.value['state']),
        );
        if (active.isNotEmpty) {
          return alreadyActiveReply?.call(active.first.key) ??
              FakeReply.error(409, 'INGESTION_ALREADY_ACTIVE');
        }
        final id = _id();
        sessions[id] = {
          'state': 'created',
          'source_sha256': body['source_sha256'],
          'size_bytes': body['size_bytes'],
          'claim': {
            'provider': (body['claim'] as Map)['provider'],
            'provider_track_id': (body['claim'] as Map)['provider_track_id'],
            'catalog_track_id': null,
          },
          'key': key,
        };
        byKey[key] = id;
        return FakeReply(201, view(id));
      }),
    );
    b.on(
      'GET /v1/audio-ingestions',
      (_) => guard(
        'list',
        () => FakeReply(200, {
          'items': [for (final id in sessions.keys) view(id)],
          'next_cursor': null,
        }),
      ),
    );
    for (final n in List.generate(40, (i) => i + 1)) {
      final id = '018f2c3a-0000-7000-8000-${n.toString().padLeft(12, '0')}';
      b.on(
        'GET /v1/audio-ingestions/$id',
        (_) => guard('get', () {
          final s = sessions[id];
          if (s == null)
            return FakeReply.error(404, 'AUDIO_INGESTION_NOT_FOUND');
          if (s['state'] == 'uploaded') {
            _polls[id] = (_polls[id] ?? 0) + 1;
            s['state'] = _polls[id]! > processingPolls
                ? 'processed'
                : 'processing';
          } else if (s['state'] == 'processing') {
            _polls[id] = (_polls[id] ?? 0) + 1;
            if (_polls[id]! > processingPolls) s['state'] = 'processed';
          }
          return FakeReply(200, view(id));
        }),
      );
      b.on(
        'PUT /v1/audio-ingestions/$id/content',
        (r) => guard('put', () {
          final s = sessions[id];
          if (s == null)
            return FakeReply.error(404, 'AUDIO_INGESTION_NOT_FOUND');
          if (s['state'] == 'expired') {
            return FakeReply.error(410, 'AUDIO_INGESTION_EXPIRED');
          }
          final bytes = r.body as Uint8List;
          if (r.headers['Content-Length'] != '${bytes.length}' ||
              bytes.length != s['size_bytes']) {
            return FakeReply.error(422, 'UPLOAD_SIZE_MISMATCH');
          }
          if (sha256.convert(bytes).toString() != s['source_sha256']) {
            return FakeReply.error(422, 'UPLOAD_INTEGRITY_FAILED');
          }
          received[id] = bytes;
          if (s['state'] == 'created') s['state'] = 'uploaded';
          afterUploadStored?.call(id);
          return FakeReply(200, view(id));
        }),
      );
      b.on(
        'POST /v1/audio-ingestions/$id/finalize',
        (_) => guard('finalize', () {
          final s = sessions[id];
          if (s == null)
            return FakeReply.error(404, 'AUDIO_INGESTION_NOT_FOUND');
          if (!sharingOn)
            return FakeReply.error(403, 'SHARING_CONSENT_REQUIRED');
          if (s['state'] != 'processed' && s['state'] != 'finalized') {
            return FakeReply.error(409, 'INGESTION_NOT_READY', retryable: true);
          }
          s['state'] = 'finalized';
          return FakeReply(200, view(id));
        }),
      );
      b.on(
        'DELETE /v1/audio-ingestions/$id',
        (_) => guard('cancel', () {
          final s = sessions[id];
          if (s == null)
            return FakeReply.error(404, 'AUDIO_INGESTION_NOT_FOUND');
          if (s['state'] != 'finalized') s['state'] = 'cancelled';
          return const FakeReply(204);
        }),
      );
    }
  }
}

void main() {
  late OpenApiContract contract;
  late FakeCloud cloud;
  late _Server server;
  late AppDatabase db;
  late AudioIngestionJobStore store;
  late Directory dir;
  late AccountScope scope;
  late AudioIngestionWorker worker;
  var clock = DateTime.utc(2026, 10, 23, 12);
  var settings = const IngestionPolicySettings();
  var network = NetworkKind.unmetered;
  var enabled = true;
  var playing = false;

  Future<void> advance(Duration d) async => clock = clock.add(d);

  Future<AudioIngestionJob> job({
    String owner = 'acc-a',
    String track = 't1',
    String file = 'song.m4a',
    List<int>? bytes,
    bool claim = true,
  }) async {
    if (bytes != null) File('${dir.path}/$file').writeAsBytesSync(bytes);
    await db
        .into(db.trackTable)
        .insertOnConflictUpdate(
          TrackTableCompanion.insert(
            id: track,
            title: track,
            sourceType: 'youtube',
            sourceUri: 'x',
            pathToFile: Value(file),
          ),
        );
    return store.enqueue(
      ownerKey: owner,
      trackId: track,
      filePath: file,
      consentGiven: true,
      claimProvider: claim ? 'youtube' : null,
      claimProviderTrackId: claim ? 'abc123' : null,
    );
  }

  setUp(() async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    addTearDown(() => SharedPreferencesAsyncPlatform.instance = null);
    contract = OpenApiContract.load('docs/contract/openapi.2.0.json');
    clock = DateTime.utc(2026, 10, 23, 12);
    settings = const IngestionPolicySettings();
    network = NetworkKind.unmetered;
    enabled = true;
    playing = false;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    server = _Server(contract)..install(cloud.backend);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    dir = await Directory.systemTemp.createTemp('owl_worker_');
    addTearDown(() => dir.delete(recursive: true));
    var ids = 0;
    store = AudioIngestionJobStore(
      db,
      now: () => clock,
      newId: () => 'id-${++ids}',
    );
    scope = AccountScope()..change('acc-a');
    worker = AudioIngestionWorker(
      store: store,
      api: OwlSonic2Api(cloud.client),
      digests: FileDigestService(appDir: dir.path),
      scope: scope,
      settings: () => settings,
      conditions: () async =>
          DeviceConditions(network: network, playbackActive: playing),
      cellular: CellularUsageLedger(
        preferences: SharedPreferencesAsync(),
        now: () => clock,
      ),
      ingestionEnabled: () => enabled,
      maxUploadBytes: () => 1000,
      random: Random(1),
      pollDelay: Duration.zero,
    );
  });

  Future<AudioIngestionJob> reload(AudioIngestionJob j) async =>
      (await store.get(j.id))!;

  test(
    'happy path: create, upload the exact bytes, poll, finalize -> done',
    () async {
      final bytes = List.generate(300, (i) => i % 251);
      final j = await job(bytes: bytes);

      await worker.runOnce();

      final done = await reload(j);
      expect(done.state, AudioIngestionState.done);
      expect(
        server.calls,
        containsAllInOrder(['sharing', 'create', 'put', 'get', 'finalize']),
      );
      final sessionId = server.byKey[j.idempotencyKey]!;
      expect(server.received[sessionId], Uint8List.fromList(bytes));
      final create = cloud.backend.to('POST /v1/audio-ingestions').single;
      expect(create.headers['Idempotency-Key'], j.idempotencyKey);
      expect(contract.validate('IngestionCreate', create.body), isEmpty);
      expect(create.json['source_sha256'], sha256.convert(bytes).toString());
      expect(done.sourceSha256, sha256.convert(bytes).toString());
    },
  );

  test('without sharing consent nothing is hashed, created or sent', () async {
    server.sharingOn = false;
    final j = await job(bytes: [1, 2, 3]);
    await worker.runOnce();
    expect((await reload(j)).state, AudioIngestionState.waitingForConsent);
    expect(server.calls, ['sharing']);
  });

  test('consent given later releases the parked job', () async {
    server.sharingOn = false;
    final j = await job(bytes: [1, 2, 3]);
    await worker.runOnce();
    server.sharingOn = true;
    await store.releaseConsentWaiters('acc-a');
    await worker.runOnce();
    expect((await reload(j)).state, AudioIngestionState.done);
  });

  test('the server flag off defers, never fails', () async {
    enabled = false;
    final j = await job(bytes: [1, 2, 3]);
    await worker.runOnce();
    final after = await reload(j);
    expect(after.state, AudioIngestionState.queued);
    expect(after.lastErrorCode, 'feature_off');
    expect(server.calls, isEmpty);
  });

  test(
    'mobile data (off by default) and active playback defer the upload',
    () async {
      network = NetworkKind.cellular;
      final j = await job(bytes: [1, 2, 3]);
      await worker.runOnce();
      expect((await reload(j)).lastErrorCode, 'policy_cellularNotAllowed');
      expect(server.calls, ['sharing']);

      settings = settings.copyWith(allowCellular: true);
      playing = true;
      await advance(const Duration(hours: 1));
      await worker.runOnce();
      expect((await reload(j)).lastErrorCode, 'policy_playingOnCellular');
      expect(server.calls.where((c) => c == 'create'), isEmpty);
    },
  );

  test(
    'a file over the server limit fails permanently; a missing file too',
    () async {
      final big = await job(
        bytes: List.filled(2000, 1),
        track: 'big',
        file: 'big.m4a',
      );
      final gone = await job(track: 'gone', file: 'gone.m4a');
      await worker.runOnce();
      expect((await reload(big)).state, AudioIngestionState.failed);
      expect((await reload(big)).lastErrorCode, 'AUDIO_TOO_LARGE');
      expect((await reload(gone)).state, AudioIngestionState.failed);
      expect((await reload(gone)).lastErrorCode, 'file_missing');
      expect(server.calls.where((c) => c == 'create'), isEmpty);
    },
  );

  test('a job with no provider identity cannot be contributed', () async {
    final j = await job(bytes: [1, 2, 3], claim: false);
    await worker.runOnce();
    expect((await reload(j)).state, AudioIngestionState.failed);
    expect((await reload(j)).lastErrorCode, 'no_provider_identity');
  });

  test(
    'ambiguous timeout: the next pass reads the session, no second upload',
    () async {
      final j = await job(bytes: [1, 2, 3, 4]);
      var failed = false;
      server.failure = (route) {
        if (route == 'put' && !failed) {
          failed = true;
          // The bytes reached the server, the answer did not reach us.
          final id = server.sessions.keys.first;
          server.sessions[id]!['state'] = 'uploaded';
          return FakeReply.error(504, 'SERVICE_UNAVAILABLE', retryable: true);
        }
        return null;
      };

      await worker.runOnce();
      expect((await reload(j)).state, AudioIngestionState.queued);

      await advance(const Duration(minutes: 20));
      await worker.runOnce();

      expect((await reload(j)).state, AudioIngestionState.done);
      expect(server.calls.where((c) => c == 'put'), hasLength(1));
      expect(server.calls.where((c) => c == 'create'), hasLength(1));
    },
  );

  test(
    'a busy server backs off and the retry re-sends the whole file',
    () async {
      final j = await job(bytes: [9, 9, 9]);
      var busy = true;
      server.failure = (route) => route == 'put' && busy
          ? FakeReply.error(503, 'INGESTION_BUSY', retryable: true)
          : null;
      await worker.runOnce();
      final waiting = await reload(j);
      expect(waiting.state, AudioIngestionState.queued);
      expect(waiting.nextAttemptAt!.isAfter(clock), isTrue);

      busy = false;
      await worker.runOnce();
      expect(
        (await reload(j)).state,
        AudioIngestionState.queued,
        reason: 'not before the retry time',
      );
      await advance(const Duration(minutes: 20));
      await worker.runOnce();
      expect((await reload(j)).state, AudioIngestionState.done);
      expect(
        server.calls.where((c) => c == 'create'),
        hasLength(1),
        reason: 'the same session is reused',
      );
    },
  );

  test('429 honours Retry-After', () async {
    final j = await job(bytes: [1]);
    server.failure = (route) => route == 'create'
        ? FakeReply.error(
            429,
            'RATE_LIMITED',
            retryable: true,
            headers: {
              'retry-after': ['120'],
            },
          )
        : null;
    await worker.runOnce();
    final after = await reload(j);
    expect(
      after.nextAttemptAt!.isAtSameMomentAs(
        clock.add(const Duration(seconds: 120)),
      ),
      isTrue,
    );
  });

  test(
    'the daily sharing limit defers for hours instead of failing the file',
    () async {
      final j = await job(bytes: [1]);
      server.failure = (route) => route == 'create'
          ? FakeReply.error(429, 'INGESTION_LIMIT_EXCEEDED')
          : null;
      await worker.runOnce();
      final after = await reload(j);
      expect(after.state, AudioIngestionState.queued);
      expect(
        after.nextAttemptAt!.difference(clock),
        greaterThan(const Duration(hours: 1)),
      );
    },
  );

  test(
    'the file changed after the session was declared: new session, new key',
    () async {
      final j = await job(bytes: [1, 2, 3]);
      // The file is edited right after the session is created, before the
      // upload step re-reads it.
      server.onCreate = () {
        File('${dir.path}/song.m4a').writeAsBytesSync([7, 7, 7, 7]);
      };

      await worker.runOnce();

      final restarted = await reload(j);
      expect(restarted.idempotencyKey, isNot(j.idempotencyKey));
      expect(server.calls, contains('cancel'));
      expect(
        server.received.values,
        everyElement(Uint8List.fromList([7, 7, 7, 7])),
        reason: 'the old bytes were never sent',
      );

      server.onCreate = null;
      await worker.runOnce();
      expect((await reload(j)).state, AudioIngestionState.done);
      final sha = sha256.convert([7, 7, 7, 7]).toString();
      expect(
        server.sessions.values.where((s) => s['source_sha256'] == sha),
        isNotEmpty,
      );
    },
  );

  test('an expired session restarts with a new idempotency key', () async {
    final j = await job(bytes: [1, 2]);
    var expire = true;
    server.failure = (route) {
      if (route == 'put' && expire) {
        expire = false;
        for (final session in server.sessions.values) {
          session['state'] = 'expired';
        }
        return FakeReply.error(410, 'AUDIO_INGESTION_EXPIRED');
      }
      return null;
    };
    await worker.runOnce();
    final after = await reload(j);
    expect(after.state, AudioIngestionState.done);
    expect(server.byKey.keys, hasLength(2), reason: 'two sessions, two keys');
  });

  test('a lost session id is recovered through the idempotency key', () async {
    final j = await job(bytes: [4, 4]);
    await worker.runOnce();
    // Pretend the app died right after POST: replay the same key.
    final sessionId = server.byKey[j.idempotencyKey]!;
    final replay = await OwlSonic2Api(cloud.client).createIngestion(
      idempotencyKey: j.idempotencyKey,
      sourceSha256: sha256.convert([4, 4]).toString(),
      sizeBytes: 2,
      claim: const IngestionClaim(
        provider: 'youtube',
        providerTrackId: 'abc123',
      ),
    );
    expect(replay.id, sessionId);
  });

  test('"already active" adopts the existing session', () async {
    final bytes = [5, 5, 5];
    final j = await job(bytes: bytes);
    // An earlier run of the app created the session under another key.
    server.sessions['018f2c3a-0000-7000-8000-000000000020'] = {
      'state': 'created',
      'source_sha256': sha256.convert(bytes).toString(),
      'size_bytes': 3,
      'claim': {
        'provider': 'youtube',
        'provider_track_id': 'abc123',
        'catalog_track_id': null,
      },
    };
    await worker.runOnce();
    expect((await reload(j)).state, AudioIngestionState.done);
    expect(server.received.keys.single, '018f2c3a-0000-7000-8000-000000000020');
  });

  test(
    '"already active" names the session in details[0].ingestion_id: no listing needed',
    () async {
      final bytes = [6, 6, 6];
      final j = await job(bytes: bytes);
      const existing = '018f2c3a-0000-7000-8000-000000000021';
      server.sessions[existing] = {
        'state': 'created',
        'source_sha256': sha256.convert(bytes).toString(),
        'size_bytes': 3,
        'claim': {
          'provider': 'youtube',
          'provider_track_id': 'abc123',
          'catalog_track_id': null,
        },
      };
      server.alreadyActiveReply = (id) => FakeReply.error(
        409,
        'INGESTION_ALREADY_ACTIVE',
        details: [
          {'ingestion_id': id},
        ],
      );
      await worker.runOnce();
      expect((await reload(j)).state, AudioIngestionState.done);
      expect(server.received.keys.single, existing);
      expect(server.calls, isNot(contains('list')));
    },
  );

  test('rejected audio fails the job with the server\'s code', () async {
    final j = await job(bytes: [1, 2, 3]);
    server.afterUploadStored = (id) {
      server.sessions[id]!['state'] = 'rejected';
      server.sessions[id]!['reject_code'] = 'INVALID_AUDIO';
    };
    await worker.runOnce();
    final after = await reload(j);
    expect(after.state, AudioIngestionState.failed);
    expect(after.lastErrorCode, 'INVALID_AUDIO');
  });

  test(
    'consent withdrawn before finalize parks the job; nothing is shared',
    () async {
      final j = await job(bytes: [1, 2, 3]);
      server.afterUploadStored = (_) => server.sharingOn = false;
      server.processingPolls = 0;
      await worker.runOnce();
      expect((await reload(j)).state, AudioIngestionState.waitingForConsent);
      expect(
        server.sessions.values.where((s) => s['state'] == 'finalized'),
        isEmpty,
      );
    },
  );

  test('switching account mid-upload leaves the job with its owner', () async {
    final j = await job(bytes: [1, 2, 3]);
    server.afterUploadStored = (_) => scope.change('acc-b');
    await worker.runOnce();
    final after = await reload(j);
    expect(after.ownerKey, 'acc-a');
    expect(after.state, AudioIngestionState.queued);
    expect(server.calls.where((c) => c == 'finalize'), isEmpty);
    // The other account's worker pass does not touch it.
    await worker.runOnce();
    expect((await reload(j)).state, AudioIngestionState.queued);
  });

  test('signed out: nothing runs', () async {
    final j = await job(bytes: [1]);
    scope.change(null);
    expect(await worker.runOnce(), 0);
    expect((await reload(j)).state, AudioIngestionState.queued);
    expect(server.calls, isEmpty);
  });

  test('cancel stops the job and cancels the server session', () async {
    final j = await job(bytes: [1, 2, 3]);
    server.afterUploadStored = (_) {};
    server.failure = (route) => route == 'put'
        ? FakeReply.error(503, 'INGESTION_BUSY', retryable: true)
        : null;
    await worker.runOnce();
    server.failure = null;
    await worker.cancel(j.id);
    expect((await reload(j)).state, AudioIngestionState.cancelled);
    expect(server.calls, contains('cancel'));
    await advance(const Duration(hours: 1));
    await worker.runOnce();
    expect((await reload(j)).state, AudioIngestionState.cancelled);
  });

  test('progress is reported while the file is sent', () async {
    final j = await job(bytes: List.filled(400, 3));
    final seen = <IngestionProgress>[];
    final sub = worker.progress.listen(seen.add);
    await worker.runOnce();
    await sub.cancel();
    expect(seen, isNotEmpty);
    expect(seen.every((p) => p.jobId == j.id && p.totalBytes == 400), isTrue);
  });

  test('a crashed worker\'s leased job is picked up again', () async {
    final j = await job(bytes: [1, 2, 3]);
    await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'dead-worker');
    await store.advance(
      j.id,
      leaseOwner: 'dead-worker',
      state: AudioIngestionState.uploading,
    );
    await worker.runOnce();
    expect(
      (await reload(j)).state,
      AudioIngestionState.uploading,
      reason: 'lease still valid: not stolen',
    );
    await advance(const Duration(minutes: 5));
    await worker.runOnce();
    expect((await reload(j)).state, AudioIngestionState.done);
  });

  test('two passes at once do the work once', () async {
    await job(bytes: [1, 2, 3]);
    await Future.wait([worker.runOnce(), worker.runOnce()]);
    expect(server.calls.where((c) => c == 'create'), hasLength(1));
  });
}
