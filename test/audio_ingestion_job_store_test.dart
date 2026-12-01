import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';

void main() {
  late AppDatabase db;
  late AudioIngestionJobStore store;
  var clock = DateTime.utc(2026, 10, 23, 12);
  var ids = 0;

  setUp(() async {
    clock = DateTime.utc(2026, 10, 23, 12);
    ids = 0;
    db = AppDatabase(NativeDatabase.memory());
    store = AudioIngestionJobStore(
      db,
      now: () => clock,
      newId: () => 'id-${++ids}',
    );
    for (final id in ['t1', 't2']) {
      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: id,
              title: id,
              sourceType: 'localFile',
              sourceUri: '/$id.mp3',
              pathToFile: Value('$id.mp3'),
            ),
          );
    }
  });
  tearDown(() => db.close());

  Future<AudioIngestionJob> enqueue(
    String owner,
    String track, {
    bool consent = true,
  }) => store.enqueue(
    ownerKey: owner,
    trackId: track,
    filePath: '$track.mp3',
    consentGiven: consent,
  );

  test('enqueue is idempotent while a job is unfinished', () async {
    final a = await enqueue('acc-a', 't1');
    final again = await enqueue('acc-a', 't1');
    expect(again.id, a.id);
    expect(a.state, AudioIngestionState.queued);
    expect(a.idempotencyKey, isNot(a.id));
    expect(await store.listFor('acc-a'), hasLength(1));
  });

  test('without consent the job waits and is not claimable', () async {
    final job = await enqueue('acc-a', 't1', consent: false);
    expect(job.state, AudioIngestionState.waitingForConsent);
    expect(await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w'), isNull);

    expect(await store.releaseConsentWaiters('acc-a'), 1);
    expect(
      await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w'),
      isNotNull,
    );
  });

  test('a worker only ever claims jobs of its own account', () async {
    await enqueue('acc-a', 't1');
    expect(await store.claimNext(ownerKey: 'acc-b', leaseOwner: 'w'), isNull);
    final claimed = await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w');
    expect(claimed!.ownerKey, 'acc-a');
    expect(claimed.attempts, 1);
  });

  test('a leased job is not claimed twice; a stale holder is fenced', () async {
    final job = await enqueue('acc-a', 't1');
    await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w1');
    expect(await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w2'), isNull);

    expect(
      await store.advance(
        job.id,
        leaseOwner: 'w2',
        state: AudioIngestionState.uploading,
      ),
      isFalse,
      reason: 'w2 never held the lease',
    );
    expect(
      await store.advance(
        job.id,
        leaseOwner: 'w1',
        state: AudioIngestionState.hashing,
        sourceSha256: 'ab' * 32,
        sourceSizeBytes: 10,
      ),
      isTrue,
    );
    final saved = (await store.get(job.id))!;
    expect(saved.sourceSha256, 'ab' * 32);
    expect(saved.sourceSizeBytes, 10);
  });

  test('retry honours the delay and keeps the idempotency key', () async {
    final job = await enqueue('acc-a', 't1');
    await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w');
    await store.advance(
      job.id,
      leaseOwner: 'w',
      state: AudioIngestionState.queued,
      errorCode: 'network',
      retryAfter: const Duration(minutes: 5),
    );
    expect(await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w'), isNull);

    clock = clock.add(const Duration(minutes: 6));
    final retry = await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w');
    expect(retry!.id, job.id);
    expect(retry.idempotencyKey, job.idempotencyKey);
    expect(retry.attempts, 2);
  });

  test('a crashed worker: stale leases requeue, fresh ones do not', () async {
    final job = await enqueue('acc-a', 't1');
    await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w');
    await store.advance(
      job.id,
      leaseOwner: 'w',
      state: AudioIngestionState.uploading,
      serverSessionId: 'srv-1',
    );
    expect(await store.recoverStaleLeases(), 0);

    clock = clock.add(const Duration(minutes: 3));
    expect(await store.recoverStaleLeases(), 1);
    final recovered = (await store.get(job.id))!;
    expect(recovered.state, AudioIngestionState.queued);
    expect(recovered.serverSessionId, 'srv-1', reason: 'session survives');
    expect(recovered.leaseOwner, isNull);
  });

  test(
    'releaseLeasesFor requeues in-flight jobs of that account only',
    () async {
      final a = await enqueue('acc-a', 't1');
      final b = await enqueue('acc-b', 't1');
      for (final owner in ['acc-a', 'acc-b']) {
        final job = (await store.claimNext(ownerKey: owner, leaseOwner: 'w'))!;
        await store.advance(
          job.id,
          leaseOwner: 'w',
          state: AudioIngestionState.uploading,
          serverSessionId: 'srv-$owner',
        );
      }

      expect(await store.releaseLeasesFor('acc-a'), 1);

      final released = (await store.get(a.id))!;
      expect(released.state, AudioIngestionState.queued);
      expect(released.leaseOwner, isNull);
      expect(released.serverSessionId, 'srv-acc-a');
      expect((await store.get(b.id))!.state, AudioIngestionState.uploading);
      expect(
        await store.advance(
          a.id,
          leaseOwner: 'w',
          state: AudioIngestionState.finalizing,
        ),
        isFalse,
        reason: 'the old in-flight worker is fenced out',
      );
    },
  );

  test('cancelAllFor touches only that account and spares finished', () async {
    final a = await enqueue('acc-a', 't1');
    await enqueue('acc-b', 't1');
    await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w');
    await store.advance(a.id, leaseOwner: 'w', state: AudioIngestionState.done);
    await enqueue('acc-a', 't2');

    expect(await store.cancelAllFor('acc-a'), 1);
    final states = {
      for (final j in await store.listFor('acc-a')) j.trackId: j.state,
    };
    expect(states['t1'], AudioIngestionState.done);
    expect(states['t2'], AudioIngestionState.cancelled);
    expect(
      (await store.listFor('acc-b')).single.state,
      AudioIngestionState.queued,
    );
  });

  test('a finished job allows a new one for the same track', () async {
    final a = await enqueue('acc-a', 't1');
    await store.claimNext(ownerKey: 'acc-a', leaseOwner: 'w');
    await store.advance(
      a.id,
      leaseOwner: 'w',
      state: AudioIngestionState.failed,
      errorCode: 'invalid_audio',
    );
    final b = await enqueue('acc-a', 't1');
    expect(b.id, isNot(a.id));
    expect(b.state, AudioIngestionState.queued);
  });

  test('deleting the track removes its job', () async {
    await enqueue('acc-a', 't1');
    await (db.delete(db.trackTable)..where((t) => t.id.equals('t1'))).go();
    expect(await store.listFor('acc-a'), isEmpty);
  });

  group('migration v22 -> v23', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('owl_v23_'));
    tearDown(() => dir.delete(recursive: true));

    test('adds the table and keeps existing data', () async {
      final file = File('${dir.path}/m.sqlite');
      final old = AppDatabase(NativeDatabase(file));
      await old.customSelect('SELECT 1').get();
      await old.customStatement('DROP TABLE audio_ingestion_job_table');
      await old.customStatement(
        "INSERT INTO track_table (id, title, source_type, source_uri, "
        "path_to_file) VALUES ('keep', 'Keep', 'localFile', '/k.mp3', 'k.mp3')",
      );
      await old.customStatement('PRAGMA user_version = 22');
      await old.close();

      final upgraded = AppDatabase(NativeDatabase(file));
      addTearDown(upgraded.close);
      final tracks = await upgraded.select(upgraded.trackTable).get();
      expect(tracks.single.id, 'keep');
      final version = await upgraded
          .customSelect('PRAGMA user_version')
          .getSingle();
      expect(version.read<int>('user_version'), 27);

      final s = AudioIngestionJobStore(upgraded);
      final job = await s.enqueue(
        ownerKey: 'acc',
        trackId: 'keep',
        filePath: 'k.mp3',
        consentGiven: true,
      );
      expect(job.state, AudioIngestionState.queued);
      final duplicate = await s.enqueue(
        ownerKey: 'acc',
        trackId: 'keep',
        filePath: 'k.mp3',
        consentGiven: true,
      );
      expect(duplicate.id, job.id, reason: 'unique active index exists');
    });
  });
}
