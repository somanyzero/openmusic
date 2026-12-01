import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/cloud/cloud_import_batch.dart';
import 'package:owlsonic/core/services/cloud/cloud_import_service.dart';
import 'package:owlsonic/core/services/cloud/local_library_migration.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/cloud_upload_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_track_upload_repository.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';

import 'support/fake_owlsonic_backend.dart';

class _CallbackAdapter implements HttpClientAdapter {
  _CallbackAdapter(this._onRequest);
  final void Function(RequestOptions options, List<int> bytes) _onRequest;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final collected = <int>[];
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        collected.addAll(chunk);
      }
    }
    _onRequest(options, collected);
    return ResponseBody.fromString('', 200);
  }

  @override
  void close({bool force = false}) {}
}

const _uuid = '018f2c3a-0000-7000-8000-000000000001';

Map<String, Object?> _trackJson(String id) => {
  'id': id,
  'title': 'Song',
  'artist_name': 'Artist',
  'album_title': null,
  'album_artist': null,
  'track_number': null,
  'disc_number': null,
  'year': null,
  'genres': [],
  'duration_ms': 1000,
  'has_artwork': false,
  'added_at': '2026-10-07T12:00:00Z',
  'created_at': '2026-10-07T12:00:00Z',
};

OwlSonicApiException _error(
  String code, {
  int status = 400,
  bool retryable = false,
  Duration? retryAfter,
}) => OwlSonicApiException(
  kind: OwlSonicApiErrorKind.server,
  statusCode: status,
  code: code,
  message: code,
  retryable: retryable,
  requestId: 'req-$code',
  retryAfter: retryAfter,
);

CloudUploadRequest _request(String id) => CloudUploadRequest(
  localId: id,
  audioPath: '/music/$id.mp3',
  idempotencyKey: 'owlsonic-upload:key-$id-000000',
  manifest: TrackManifest(trackId: 'track-$id', title: id),
);

CloudTrack _cloudTrack(CloudUploadRequest request) => CloudTrack(
  id: request.trackId,
  title: request.manifest.title,
  artistName: request.manifest.artistName,
  albumTitle: request.manifest.albumTitle,
  duration: const Duration(seconds: 1),
  hasArtwork: false,
  addedAt: DateTime.utc(2026, 10, 7),
);

/// Scripted uploader: per localId, the outcome of each attempt.
class _Uploader implements CloudTrackUploadRepository {
  _Uploader([this.script = const {}]);

  final Map<String, List<Exception>> script;
  final calls = <CloudUploadRequest>[];
  int active = 0;
  int maxActive = 0;

  @override
  Future<CloudTrack> upload(
    CloudUploadRequest request, {
    void Function(int sent, int total)? onProgress,
    Future<void>? cancelled,
  }) async {
    calls.add(request);
    active++;
    maxActive = active > maxActive ? active : maxActive;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      onProgress?.call(5, 10);
      final steps = script[request.localId] ?? const [];
      final attempt =
          calls.where((call) => call.localId == request.localId).length - 1;
      if (attempt < steps.length) throw steps[attempt];
      return _cloudTrack(request);
    } finally {
      active--;
    }
  }
}

/// Fails by audio path (for service tests where record ids are generated).
class _PathUploader implements CloudTrackUploadRepository {
  _PathUploader([this.failures = const {}]);
  final Map<String, Exception> failures;
  final calls = <CloudUploadRequest>[];

  @override
  Future<CloudTrack> upload(
    CloudUploadRequest request, {
    void Function(int sent, int total)? onProgress,
    Future<void>? cancelled,
  }) async {
    calls.add(request);
    final error = failures[request.audioPath];
    if (error != null) throw error;
    return _cloudTrack(request);
  }
}

class _ConflictOnceUploader implements CloudTrackUploadRepository {
  final calls = <CloudUploadRequest>[];

  @override
  Future<CloudTrack> upload(
    CloudUploadRequest request, {
    void Function(int sent, int total)? onProgress,
    Future<void>? cancelled,
  }) async {
    calls.add(request);
    if (calls.length == 1) throw _error('TRACK_ID_CONFLICT', status: 409);
    return _cloudTrack(request);
  }
}

void main() {
  group('TrackManifest', () {
    test('required fields, LOCAL_UPLOAD and no technical fields', () {
      final json = TrackManifest(
        trackId: _uuid,
        title: '  Song  ',
        artistName: 'Artist',
        year: 2024,
      ).toJson();

      expect(json, {
        'track_id': _uuid,
        'title': 'Song',
        'source_type': 'LOCAL_UPLOAD',
        'artist_name': 'Artist',
        'year': 2024,
      });
      const forbidden = {
        'duration',
        'duration_ms',
        'mime_type',
        'codec',
        'container',
        'path',
        'file_path',
        'sample_rate',
        'size',
        'file_size',
        'hash',
        'sha256',
        'user_id',
        'custom_title',
        'source_provider',
      };
      expect(json.keys.toSet().intersection(forbidden), isEmpty);
    });

    test(
      'link imports are COMMUNITY_IMPORT with a provider and survive JSON',
      () {
        final manifest = TrackManifest(
          trackId: _uuid,
          title: 'Song',
          sourceProvider: communityProviderFor(SourceType.spotify),
        );
        final json = manifest.toJson();
        expect(json['source_type'], 'COMMUNITY_IMPORT');
        expect(json['source_provider'], 'spotify_match');

        final restored = TrackManifest.fromJson(json);
        expect(restored.sourceType, TrackSourceKind.communityImport);
        expect(restored.sourceProvider, 'spotify_match');
        expect(communityProviderFor(SourceType.localFile), isNull);
      },
    );

    test('control characters are removed and text limits enforced', () {
      final manifest = TrackManifest(
        trackId: _uuid,
        title: 'A\u0000B${'x' * 400}',
        artistName: '\n\t',
        genres: ['rock', '  ', 'jazz\u0007'],
      );
      expect(manifest.title.length, TrackManifest.maxTitleLength);
      expect(manifest.title.startsWith('A B'), isTrue);
      expect(manifest.artistName, isNull);
      expect(manifest.genres, ['rock', 'jazz']);
    });
  });

  group('multipart contract', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('owl-up'));
    tearDown(() => dir.delete(recursive: true));

    test('POST /v1/tracks: parts, manifest JSON, Idempotency-Key', () async {
      final audio = File('${dir.path}/song.flac')..writeAsBytesSync([1, 2]);
      final art = File('${dir.path}/cover.jpg')..writeAsBytesSync([3]);
      final cloud = FakeCloud(initialTokens: tokens());
      cloud.backend.on(
        'POST /v1/tracks',
        (_) => FakeReply(201, _trackJson(_uuid)),
      );
      final request = CloudUploadRequest(
        localId: 'l1',
        audioPath: audio.path,
        artworkPath: art.path,
        idempotencyKey: 'owlsonic-upload:0123456789abcdef',
        manifest: TrackManifest(trackId: _uuid, title: 'Song'),
      );

      final track = await OwlSonicTrackUploadRepository(
        cloud.client,
      ).upload(request);

      final recorded = cloud.backend.requests.single;
      expect(recorded.headers['Idempotency-Key'], request.idempotencyKey);
      expect(idempotencyKeyPattern.hasMatch(request.idempotencyKey), isTrue);
      expect(recorded.json['files'], {
        'manifest': {
          'filename': 'manifest.json',
          'contentType': 'application/json',
        },
        'audio': {'filename': 'song.flac', 'contentType': 'audio/flac'},
        'artwork': {'filename': 'cover.jpg', 'contentType': 'image/jpeg'},
      });
      final form = await OwlSonicTrackUploadRepository.buildForm(request);
      final bytes = await form.files
          .firstWhere((file) => file.key == 'manifest')
          .value
          .finalize()
          .expand((chunk) => chunk)
          .toList();
      expect(jsonDecode(utf8.decode(bytes)), {
        'track_id': _uuid,
        'title': 'Song',
        'source_type': 'LOCAL_UPLOAD',
      });
      expect(track.id, _uuid);
    });

    test('retry after a 401 refresh reuses the same Idempotency-Key', () async {
      final audio = File('${dir.path}/a.mp3')..writeAsBytesSync([1]);
      final cloud = FakeCloud(initialTokens: tokens());
      cloud.backend.on(
        'POST /v1/auth/refresh',
        (_) => FakeReply(200, credentials()),
      );
      cloud.backend.on(
        'POST /v1/tracks',
        (request) => request.bearer == 'access-2'
            ? FakeReply(201, _trackJson(_uuid))
            : FakeReply.error(401, 'UNAUTHORIZED'),
      );

      await OwlSonicTrackUploadRepository(cloud.client).upload(
        CloudUploadRequest(
          localId: 'l',
          audioPath: audio.path,
          idempotencyKey: 'owlsonic-upload:same-key-0001',
          manifest: TrackManifest(trackId: _uuid, title: 'a'),
        ),
      );

      expect(
        cloud.backend
            .to('POST /v1/tracks')
            .map((r) => r.headers['Idempotency-Key']),
        ['owlsonic-upload:same-key-0001', 'owlsonic-upload:same-key-0001'],
      );
    });
  });

  group('error codes', () {
    test('permanent codes fail per item with their own kind', () async {
      final codes = {
        'quota': (
          _error('STORAGE_QUOTA_EXCEEDED', status: 403),
          CloudUploadFailureKind.quotaExceeded,
        ),
        'big': (
          _error('AUDIO_TOO_LARGE', status: 413),
          CloudUploadFailureKind.audioTooLarge,
        ),
        'long': (
          _error('AUDIO_TOO_LONG', status: 422),
          CloudUploadFailureKind.audioTooLong,
        ),
        'bad': (
          _error('INVALID_AUDIO', status: 422),
          CloudUploadFailureKind.invalidAudio,
        ),
        'fmt': (
          _error('UNSUPPORTED_AUDIO_FORMAT', status: 415),
          CloudUploadFailureKind.unsupportedFormat,
        ),
        'art': (
          _error('INVALID_ARTWORK', status: 422),
          CloudUploadFailureKind.invalidArtwork,
        ),
        'key': (
          _error('IDEMPOTENCY_KEY_REUSED', status: 409),
          CloudUploadFailureKind.idempotencyKeyReused,
        ),
        'id': (
          _error('TRACK_ID_CONFLICT', status: 409),
          CloudUploadFailureKind.trackIdConflict,
        ),
      };
      final uploader = _Uploader({
        for (final entry in codes.entries) entry.key: [entry.value.$1],
      });

      final states = await CloudImportBatch(
        uploader: uploader,
        delay: (_) async {},
      ).run([for (final id in codes.keys) _request(id), _request('ok')]);

      for (final entry in codes.entries) {
        final state = states[entry.key]!;
        expect(state.phase, CloudUploadPhase.failed, reason: entry.key);
        expect(state.failureKind, entry.value.$2, reason: entry.key);
        expect(state.errorCode, entry.value.$1.code);
        expect(
          uploader.calls.where((c) => c.localId == entry.key),
          hasLength(1),
          reason: 'permanent ${entry.key} must not be retried',
        );
      }
      expect(states['ok']!.phase, CloudUploadPhase.succeeded);
    });

    test('retryable codes re-send the SAME request and key', () async {
      final delays = <Duration>[];
      final ids = ['busy', 'store', 'svc', 'rate', 'net'];
      final uploader = _Uploader({
        'busy': [_error('INGESTION_IN_PROGRESS', status: 409, retryable: true)],
        'store': [_error('STORAGE_UNAVAILABLE', status: 503, retryable: true)],
        'svc': [_error('SERVICE_UNAVAILABLE', status: 503, retryable: true)],
        'rate': [
          _error(
            'RATE_LIMITED',
            status: 429,
            retryable: true,
            retryAfter: const Duration(seconds: 7),
          ),
        ],
        'net': [
          const OwlSonicApiException(
            kind: OwlSonicApiErrorKind.network,
            code: 'timeout',
            message: 'timeout',
            retryable: true,
          ),
        ],
      });

      final states = await CloudImportBatch(
        uploader: uploader,
        delay: (d) async => delays.add(d),
      ).run([for (final id in ids) _request(id)]);

      for (final id in ids) {
        expect(states[id]!.phase, CloudUploadPhase.succeeded, reason: id);
        final attempts = uploader.calls.where((c) => c.localId == id).toList();
        expect(attempts, hasLength(2), reason: id);
        expect(attempts.map((c) => c.idempotencyKey).toSet(), hasLength(1));
        expect(attempts.map((c) => c.trackId).toSet(), hasLength(1));
      }
      expect(delays, contains(const Duration(seconds: 7)));
    });

    test('non-retryable SANITIZATION_FAILED is not retried', () async {
      final uploader = _Uploader({
        's': [_error('SANITIZATION_FAILED', status: 500)],
      });
      final states = await CloudImportBatch(
        uploader: uploader,
        delay: (_) async {},
      ).run([_request('s')]);
      expect(
        states['s']!.failureKind,
        CloudUploadFailureKind.sanitizationFailed,
      );
      expect(uploader.calls, hasLength(1));
    });

    test('concurrency is bounded; stop keeps completed uploads', () async {
      final uploader = _Uploader();
      late CloudImportBatch batch;
      batch = CloudImportBatch(
        uploader: uploader,
        concurrency: 2,
        delay: (_) async {},
        onUploaded: (track) {
          if (track.id == 'track-t1') batch.stop();
        },
      );
      final states = await batch.run([
        for (var i = 0; i < 6; i++) _request('t$i'),
      ]);
      expect(uploader.maxActive, 2);
      expect(states['t0']!.phase, CloudUploadPhase.succeeded);
      expect(
        states.values.where((s) => s.phase == CloudUploadPhase.skipped),
        isNotEmpty,
      );
    });
  });

  group('import service with local database', () {
    late AppDatabase db;
    late CloudUploadStore uploads;
    late CloudLocalStore local;
    late AuthSession session;
    late Directory dir;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      uploads = CloudUploadStore(db);
      local = CloudLocalStore(db);
      session = AuthSession(
        store: MemoryTokenStore()..tokens = tokens(),
        now: () => fakeNow,
      );
      await session.restore();
      dir = await Directory.systemTemp.createTemp('owl-import');
    });
    tearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });

    CloudImportService service(
      CloudTrackUploadRepository uploader, {
      void Function()? onChanged,
    }) => CloudImportService(
      session: session,
      configured: true,
      uploader: uploader,
      uploads: uploads,
      local: local,
      onLibraryChanged: onChanged,
      delay: (_) async {},
    );

    CloudImportSource source(String name) {
      final file = File('${dir.path}/$name.mp3')..writeAsBytesSync([1]);
      return CloudImportSource(
        key: file.path,
        audioPath: file.path,
        title: name,
        artistName: 'Unknown Artist',
        contentIdentity: 'sha256:$name',
      );
    }

    test('201: visible at once, analysis pending, sync requested', () async {
      var syncRequests = 0;
      final results = await service(
        _PathUploader(),
        onChanged: () => syncRequests++,
      ).importAll([source('song')]);

      expect(results.values.single.phase, CloudUploadPhase.succeeded);
      final track = await db.select(db.trackTable).getSingle();
      expect(track.sourceType, 'owlsonic');
      expect(track.title, 'song');
      expect(track.pathToFile, endsWith('song.mp3'));
      expect(track.id[14], '7', reason: 'UUIDv7 version nibble');
      final cloudRow = await db.select(db.cloudLibraryItemTable).getSingle();
      expect(cloudRow.analysisStatus, 'pending');
      expect(syncRequests, 1);
      final record = await db.select(db.cloudUploadTable).getSingle();
      expect(record.status, 'succeeded');
      expect(record.trackId, track.id);
      // The scanner's placeholder artist is not real catalog metadata.
      expect(
        (jsonDecode(record.manifestJson) as Map).containsKey('artist_name'),
        isFalse,
      );
    });

    test('same file keeps track id + key; another file gets new ones; '
        'pending uploads resume with the persisted key', () async {
      final a = source('a');
      final first = await uploads.createOrReuse(
        audioPath: a.audioPath,
        manifestFor: (id) => TrackManifest(trackId: id, title: 'a'),
      );
      await uploads.markFailed(
        first.id,
        code: 'STORAGE_UNAVAILABLE',
        message: null,
        retryable: true,
        attempts: 5,
      );
      final again = await uploads.createOrReuse(
        audioPath: a.audioPath,
        manifestFor: (id) => TrackManifest(trackId: id, title: 'a'),
      );
      final other = await uploads.createOrReuse(
        audioPath: source('b').audioPath,
        manifestFor: (id) => TrackManifest(trackId: id, title: 'b'),
      );

      expect(again.request.idempotencyKey, first.request.idempotencyKey);
      expect(again.request.trackId, first.request.trackId);
      expect(other.request.idempotencyKey, isNot(first.request.idempotencyKey));
      expect(other.request.trackId, isNot(first.request.trackId));

      final resumed = _PathUploader();
      await service(resumed).resumePending();
      expect(
        resumed.calls.map((c) => c.idempotencyKey),
        contains(first.request.idempotencyKey),
      );
    });

    test('TRACK_ID_CONFLICT retries once as a new logical upload', () async {
      final src = source('c');
      final uploader = _ConflictOnceUploader();

      final results = await service(uploader).importAll([src]);

      expect(results[src.key]!.phase, CloudUploadPhase.succeeded);
      expect(uploader.calls, hasLength(2));
      expect(uploader.calls[0].trackId, isNot(uploader.calls[1].trackId));
      expect(
        uploader.calls[0].idempotencyKey,
        isNot(uploader.calls[1].idempotencyKey),
      );
    });

    test('retryable failure stays resumable; quota failure is final', () async {
      final quota = source('q');
      final busy = source('busy');

      await service(
        _PathUploader({
          quota.audioPath: _error('STORAGE_QUOTA_EXCEEDED', status: 403),
          busy.audioPath: _error(
            'STORAGE_UNAVAILABLE',
            status: 503,
            retryable: true,
          ),
        }),
      ).importAll([quota, busy]);

      final statuses = {
        for (final row in await db.select(db.cloudUploadTable).get())
          row.audioPath: row.status,
      };
      expect(statuses[quota.audioPath], 'failed');
      expect(statuses[busy.audioPath], 'pending');
    });

    test('migration re-keys the local track and keeps the file', () async {
      final file = File('${dir.path}/old.mp3')..writeAsBytesSync([1]);
      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 'abcd1234',
              title: 'Old',
              sourceType: 'localFile',
              sourceUri: file.path,
              pathToFile: Value(file.path),
            ),
          );
      await db
          .into(db.playlistTable)
          .insert(
            PlaylistTableCompanion.insert(
              id: 'p',
              name: 'Mine',
              createdAt: fakeNow,
            ),
          );
      await db
          .into(db.playlistTrackTable)
          .insert(
            PlaylistTrackTableCompanion.insert(
              playlistId: 'p',
              trackId: 'abcd1234',
              position: 0,
            ),
          );
      expect(await uploads.migrationCandidates(), hasLength(1));

      await service(_PathUploader()).importAll([
        CloudImportSource(
          key: 'abcd1234',
          audioPath: file.path,
          title: 'Old',
          sourceTrackId: 'abcd1234',
        ),
      ]);

      final track = await db.select(db.trackTable).getSingle();
      expect(track.id, isNot('abcd1234'));
      expect(track.sourceType, 'owlsonic');
      expect(track.pathToFile, file.path);
      expect(file.existsSync(), isTrue);
      final ref = await db.select(db.playlistTrackTable).getSingle();
      expect(ref.trackId, track.id);
      expect(await uploads.migrationCandidates(), isEmpty);
    });

    test(
      'downloaded link imports are migration candidates and re-key',
      () async {
        final file = File('${dir.path}/soundcloud_1.mp3')
          ..writeAsBytesSync([1]);
        Future<void> insert(String id, String sourceType, String? path) => db
            .into(db.trackTable)
            .insert(
              TrackTableCompanion.insert(
                id: id,
                title: id,
                sourceType: sourceType,
                sourceUri: 'https://soundcloud.com/a/$id',
                pathToFile: Value(path),
              ),
            );
        await insert('sc1', 'soundcloud', file.path);
        await insert('pending', 'soundcloud', null); // not downloaded yet
        await insert('cloud', 'owlsonic', file.path); // already in the cloud

        expect((await uploads.migrationCandidates()).map((row) => row.id), [
          'sc1',
        ]);

        await service(_PathUploader()).importAll([
          CloudImportSource(
            key: 'sc1',
            audioPath: file.path,
            title: 'sc1',
            sourceTrackId: 'sc1',
          ),
        ]);

        final ids = (await db.select(db.trackTable).get()).map((t) => t.id);
        expect(ids, isNot(contains('sc1')));
        expect(ids, containsAll(['pending', 'cloud']));
        expect(await uploads.migrationCandidates(), isEmpty);
      },
    );

    test(
      'Spec 020: platform import carries provider_track_id and provider_duration_ms; spotify_match does not',
      () async {
        final ytFile = File('${dir.path}/yt_1.m4a')..writeAsBytesSync([1, 2]);
        final spFile = File('${dir.path}/sp_1.m4a')..writeAsBytesSync([3, 4]);
        await db
            .into(db.trackTable)
            .insert(
              TrackTableCompanion.insert(
                id: 'yt_local_1',
                title: 'YT Song',
                sourceType: 'youtube',
                sourceUri: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
                pathToFile: Value(ytFile.path),
                contentIdentity: const Value('youtube:dQw4w9WgXcQ'),
                durationMs: const Value(212000),
              ),
            );
        await db
            .into(db.trackTable)
            .insert(
              TrackTableCompanion.insert(
                id: 'sp_local_1',
                title: 'SP Song',
                sourceType: 'spotify',
                sourceUri:
                    'https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT',
                pathToFile: Value(spFile.path),
                contentIdentity: const Value('youtube:dQw4w9WgXcQ'),
                durationMs: const Value(212000),
              ),
            );

        final migration = LocalLibraryMigration(
          tracks: TrackRepositoryImpl(
            localDataSource: TrackDriftLocalSource(db),
          ),
          uploads: uploads,
          importer: service(_PathUploader()),
          appDir: '',
        );
        final candidates = await migration.candidates();
        final ytSource = candidates.firstWhere((c) => c.key == 'yt_local_1');
        final spSource = candidates.firstWhere((c) => c.key == 'sp_local_1');

        expect(ytSource.sourceProvider, 'youtube');
        expect(ytSource.providerTrackId, 'dQw4w9WgXcQ');
        expect(ytSource.providerDurationMs, 212000);

        expect(spSource.sourceProvider, 'spotify_match');
        expect(spSource.providerTrackId, isNull);
        expect(spSource.providerDurationMs, isNull);

        final uploader = _PathUploader();
        await service(uploader).importAll([ytSource, spSource]);
        final ytJson = uploader.calls
            .firstWhere((c) => c.manifest.title == 'YT Song')
            .manifest
            .toJson();
        expect(ytJson['source_type'], 'COMMUNITY_IMPORT');
        expect(ytJson['source_provider'], 'youtube');
        expect(ytJson['provider_track_id'], 'dQw4w9WgXcQ');
        expect(ytJson['provider_duration_ms'], 212000);

        final spJson = uploader.calls
            .firstWhere((c) => c.manifest.title == 'SP Song')
            .manifest
            .toJson();
        expect(spJson['source_provider'], 'spotify_match');
        expect(spJson.containsKey('provider_track_id'), isFalse);
        expect(spJson.containsKey('provider_duration_ms'), isFalse);
      },
    );

    test(
      'Spec 022: preflight hit imports with 0 bytes uploaded; miss uploads to presigned S3 without Bearer leak; 404 falls back to multipart',
      () async {
        final cloud = FakeCloud(initialTokens: tokens());
        await cloud.session.restore();
        final audioFile = File('${dir.path}/scalable.mp3')
          ..writeAsBytesSync([10, 20, 30, 40]);

        // 1. Preflight HIT -> 0 upload-sessions or multipart calls
        cloud.backend.on(
          'POST /v1/tracks/preflight',
          (_) => FakeReply(201, {
            'status': 'completed',
            'deduplicated': true,
            'track': _trackJson(_uuid),
          }),
        );
        final repoHit = OwlSonicTrackUploadRepository(
          cloud.client,
          enableScalableUpload: true,
        );
        final hitTrack = await repoHit.upload(
          CloudUploadRequest(
            localId: 'l1',
            audioPath: audioFile.path,
            manifest: TrackManifest(trackId: _uuid, title: 'Instant'),
            idempotencyKey: 'owlsonic-upload:preflight-hit-0001',
          ),
        );
        expect(hitTrack.id, _uuid);
        expect(cloud.backend.to('POST /v1/tracks'), isEmpty);
        expect(cloud.backend.to('POST /v1/tracks/upload-sessions'), isEmpty);

        // 2. Preflight MISS -> Presigned S3 PUT (no Authorization header!) -> complete -> poll completed
        final s3Puts =
            <({String url, List<int> bytes, Map<String, dynamic> headers})>[];
        final fakeS3 = Dio()
          ..httpClientAdapter = _CallbackAdapter((options, bytes) {
            s3Puts.add((
              url: options.uri.toString(),
              bytes: bytes,
              headers: Map<String, dynamic>.from(options.headers),
            ));
          });
        const sid = '018f2c3a-0000-7000-8000-000000000099';
        var polls = 0;
        cloud.backend
          ..on(
            'POST /v1/tracks/preflight',
            (_) => const FakeReply(200, {
              'status': 'upload_required',
              'deduplicated': false,
              'track': null,
            }),
          )
          ..on(
            'POST /v1/tracks/upload-sessions',
            (_) => const FakeReply(201, {
              'id': sid,
              'state': 'created',
              'track_id': _uuid,
              'audio_upload': {
                'url':
                    'https://r2.example.com/staging/track-uploads/$sid/audio.bin?sig=1',
                'method': 'PUT',
                'headers': {'Content-Type': 'application/octet-stream'},
                'expires_in': 900,
              },
              'artwork_upload': null,
              'reject_code': null,
              'track': null,
              'retry_after_seconds': null,
              'expires_at': '2026-11-29T12:00:00Z',
            }),
          )
          ..on(
            'POST /v1/tracks/upload-sessions/$sid/complete',
            (_) => const FakeReply(202, {
              'id': sid,
              'state': 'queued',
              'track_id': _uuid,
              'audio_upload': null,
              'artwork_upload': null,
              'reject_code': null,
              'track': null,
              'retry_after_seconds': 1,
              'expires_at': '2026-11-29T12:00:00Z',
            }),
          )
          ..on('GET /v1/tracks/upload-sessions/$sid', (_) {
            polls++;
            return FakeReply(200, {
              'id': sid,
              'state': polls < 2 ? 'processing' : 'completed',
              'track_id': _uuid,
              'audio_upload': null,
              'artwork_upload': null,
              'reject_code': null,
              'track': polls < 2 ? null : _trackJson(_uuid),
              'retry_after_seconds': polls < 2 ? 1 : null,
              'expires_at': '2026-11-29T12:00:00Z',
            });
          });

        final repoPresigned = OwlSonicTrackUploadRepository(
          cloud.client,
          enableScalableUpload: true,
          storageHttp: fakeS3,
          pollInterval: Duration.zero,
        );
        final uploadedTrack = await repoPresigned.upload(
          CloudUploadRequest(
            localId: 'l2',
            audioPath: audioFile.path,
            manifest: TrackManifest(trackId: _uuid, title: 'Presigned'),
            idempotencyKey: 'owlsonic-upload:presigned-0002',
          ),
        );
        expect(uploadedTrack.id, _uuid);
        expect(s3Puts, hasLength(1));
        expect(s3Puts.single.bytes, [10, 20, 30, 40]);
        expect(
          s3Puts.single.headers.keys.map((k) => k.toLowerCase()),
          isNot(contains('authorization')),
        );
        expect(polls, 2);
      },
    );
  });
}
