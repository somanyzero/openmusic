import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/auth_token_store.dart';
import 'package:owlsonic/core/services/cloud/cloud_duplicate_cleaner.dart';
import 'package:owlsonic/core/services/cloud/cloud_import_service.dart';
import 'package:owlsonic/core/services/cloud/local_library_migration.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_drift_local_source.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/cloud_upload_store.dart';
import 'package:owlsonic/layers/data/repositories/track_repository_impl.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_models.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/cloud_repositories.dart';

class _FakeUploader implements CloudTrackUploadRepository {
  final List<CloudUploadRequest> uploadedRequests = [];
  String? overrideReturnedId;

  @override
  Future<CloudTrack> upload(
    CloudUploadRequest request, {
    void Function(int sent, int total)? onProgress,
    Future<void>? cancelled,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    uploadedRequests.add(request);
    final now = DateTime.utc(2026, 11, 29);
    return CloudTrack(
      id: overrideReturnedId ?? request.manifest.trackId,
      title: request.manifest.title,
      artistName: request.manifest.artistName,
      albumTitle: request.manifest.albumTitle,
      duration: const Duration(seconds: 185),
      hasArtwork: false,
      addedAt: now,
    );
  }
}

class _FakeCloudLibrary implements CloudLibraryRepository {
  final List<String> deletedIds = [];

  @override
  Future<void> delete(String trackId) async {
    deletedIds.add(trackId);
  }

  @override
  Future<SignedUrl> artworkUrl(String trackId) => throw UnimplementedError();

  @override
  Future<CloudLibraryItem> get(String trackId) => throw UnimplementedError();

  @override
  Future<CloudPage<CloudLibraryItem>> list({String? cursor, int? limit}) =>
      throw UnimplementedError();

  @override
  Future<CloudLibraryItem> patch(String trackId, LibraryItemPatch patch) =>
      throw UnimplementedError();

  @override
  Future<SignedUrl> playbackUrl(String trackId) => throw UnimplementedError();
}

class _MemTokenStore implements AuthTokenStore {
  _MemTokenStore(this._tokens);
  AuthTokens? _tokens;
  @override
  Future<AuthTokens?> read() async => _tokens;
  @override
  Future<void> write(AuthTokens tokens) async => _tokens = tokens;
  @override
  Future<void> clear() async => _tokens = null;
}

Future<AuthSession> _signedInSession() async {
  final now = DateTime.now().toUtc();
  final store = _MemTokenStore(
    AuthTokens(
      accessToken: 'acc',
      refreshToken: 'ref',
      accessExpiresAt: now.add(const Duration(hours: 1)),
      refreshExpiresAt: now.add(const Duration(days: 7)),
    ),
  );
  final session = AuthSession(store: store, now: () => now);
  await session.restore();
  return session;
}

void main() {
  late Directory tempDir;
  late AppDatabase db;
  late CloudLocalStore localStore;
  late CloudUploadStore uploadStore;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('owlsonic_dedup_test_');
    db = AppDatabase(NativeDatabase.memory());
    localStore = CloudLocalStore(db);
    uploadStore = CloudUploadStore(db);
  });

  tearDown(() async {
    await localStore.dispose();
    await db.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'concurrent LocalLibraryMigration.run() and uploadWaiting() upload each track only once',
    () async {
      final audioFile = File('${tempDir.path}/pink_white.m4a');
      await audioFile.writeAsBytes([1, 2, 3, 4]);

      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 'local-342393211',
              title: 'Pink + White',
              sourceType: SourceType.youtube.name,
              sourceUri: 'https://youtube.com/watch?v=uzS3WG6__G4',
              pathToFile: const Value('pink_white.m4a'),
              contentIdentity: const Value('youtube:uzS3WG6__G4'),
              durationMs: const Value(184553),
            ),
          );

      final session = await _signedInSession();
      final uploader = _FakeUploader();
      final importer = CloudImportService(
        session: session,
        configured: true,
        uploader: uploader,
        uploads: uploadStore,
        local: localStore,
      );
      final tracksRepo = TrackRepositoryImpl(
        localDataSource: TrackDriftLocalSource(db),
      );
      final migration = LocalLibraryMigration(
        tracks: tracksRepo,
        uploads: uploadStore,
        importer: importer,
        appDir: tempDir.path,
      );

      // Fire auto-sync `uploadWaiting()` and manual `run()` concurrently!
      await Future.wait([migration.uploadWaiting(), migration.run()]);

      expect(uploader.uploadedRequests, hasLength(1));
      final rows = await db.select(db.trackTable).get();
      expect(rows, hasLength(1));
      expect(rows.single.sourceType, SourceType.owlsonic.name);
      expect(rows.single.pathToFile, 'pink_white.m4a');
    },
  );

  test(
    'server-deduplicated Track.id still adopts and removes local migrated track',
    () async {
      final audioFile = File('${tempDir.path}/nights.m4a');
      await audioFile.writeAsBytes([9, 8, 7]);

      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 'local-nights',
              title: 'Nights',
              sourceType: SourceType.youtube.name,
              sourceUri: 'https://youtube.com/watch?v=r4l9bFqgMaQ',
              pathToFile: const Value('nights.m4a'),
              contentIdentity: const Value('youtube:r4l9bFqgMaQ'),
              durationMs: const Value(307177),
            ),
          );

      final session = await _signedInSession();
      final uploader = _FakeUploader()
        ..overrideReturnedId = '01a224b5-canonical-server-id';
      final importer = CloudImportService(
        session: session,
        configured: true,
        uploader: uploader,
        uploads: uploadStore,
        local: localStore,
      );
      final tracksRepo = TrackRepositoryImpl(
        localDataSource: TrackDriftLocalSource(db),
      );
      final migration = LocalLibraryMigration(
        tracks: tracksRepo,
        uploads: uploadStore,
        importer: importer,
        appDir: tempDir.path,
      );

      await migration.run();

      final rows = await db.select(db.trackTable).get();
      expect(rows, hasLength(1));
      expect(rows.single.id, '01a224b5-canonical-server-id');
      expect(rows.single.pathToFile, 'nights.m4a');
      expect(rows.single.contentIdentity, 'youtube:r4l9bFqgMaQ');
    },
  );

  test(
    'upsertLibraryItem adopts existing local track on sign-in without duplicating',
    () async {
      final artistId = stableArtistId(
        source: SourceType.youtube,
        artistName: 'Kanye West',
      );
      await db
          .into(db.artistTable)
          .insert(
            ArtistTableCompanion.insert(id: artistId, name: 'Kanye West'),
          );
      await db
          .into(db.trackTable)
          .insert(
            TrackTableCompanion.insert(
              id: 'local-new-slaves',
              title: 'New Slaves (Album Version (Explicit))',
              sourceType: SourceType.youtube.name,
              sourceUri: 'https://youtube.com/watch?v=vQ0u09mFodw',
              pathToFile: const Value('new_slaves.m4a'),
              contentIdentity: const Value('youtube:vQ0u09mFodw'),
              durationMs: const Value(256117),
              likeLevel: const Value(1),
            ),
          );
      await db
          .into(db.trackArtistTable)
          .insert(
            TrackArtistTableCompanion.insert(
              trackId: 'local-new-slaves',
              artistId: artistId,
              position: 0,
            ),
          );

      final now = DateTime.utc(2026, 11, 29);
      await localStore.upsertLibraryItem(
        _item(
          id: '01a224b5-cloud-new-slaves',
          title: 'New Slaves (Album Version (Explicit))',
          artistName: 'Kanye West',
          duration: const Duration(milliseconds: 256117),
          addedAt: now,
        ),
      );

      final rows = await db.select(db.trackTable).get();
      expect(rows, hasLength(1));
      expect(rows.single.id, '01a224b5-cloud-new-slaves');
      expect(rows.single.pathToFile, 'new_slaves.m4a');
      expect(rows.single.contentIdentity, 'youtube:vQ0u09mFodw');
      expect(rows.single.likeLevel, 1);
    },
  );

  test(
    'CloudDuplicateCleaner merges existing duplicate cloud pairs locally and remotely while keeping files and playlists',
    () async {
      final now = DateTime.utc(2026, 11, 29, 0, 30);
      const winnerId = '01a224b5-71b5-70e9-812b-c3040019c4f8';
      const loserId = '01a224b6-25d6-7ea6-a917-320bb5a3e965';

      await localStore.upsertLibraryItem(
        _item(
          id: winnerId,
          title: 'Pink + White',
          artistName: 'blonded',
          duration: const Duration(milliseconds: 184553),
          addedAt: now,
        ),
      );
      await (db.update(
        db.trackTable,
      )..where((t) => t.id.equals(winnerId))).write(
        const TrackTableCompanion(
          pathToFile: Value('Frank Ocean - Pink + White.m4a'),
          contentIdentity: Value('youtube:uzS3WG6__G4'),
        ),
      );

      await localStore.upsertLibraryItem(
        _item(
          id: loserId,
          title: 'Pink + White',
          artistName: 'blonded',
          duration: const Duration(milliseconds: 184553),
          addedAt: now.add(const Duration(seconds: 43)),
        ),
      );

      await db
          .into(db.playlistTable)
          .insert(
            PlaylistTableCompanion.insert(
              id: 'pl-1',
              name: 'tуые',
              createdAt: now,
            ),
          );
      await db
          .into(db.playlistTrackTable)
          .insert(
            PlaylistTrackTableCompanion.insert(
              playlistId: 'pl-1',
              trackId: winnerId,
              position: 0,
            ),
          );

      final session = await _signedInSession();
      final fakeRemote = _FakeCloudLibrary();
      final cleaner = CloudDuplicateCleaner(
        db: db,
        store: localStore,
        session: session,
        remoteLibrary: fakeRemote,
      );

      final merged = await cleaner.run();
      expect(merged, 1);
      expect(fakeRemote.deletedIds, [loserId]);

      final tracks = await db.select(db.trackTable).get();
      expect(tracks, hasLength(1));
      expect(tracks.single.id, winnerId);
      expect(tracks.single.pathToFile, 'Frank Ocean - Pink + White.m4a');

      final plItems = await db.select(db.playlistTrackTable).get();
      expect(plItems.map((e) => e.trackId), [winnerId]);
    },
  );
}

CloudLibraryItem _item({
  required String id,
  required String title,
  required String artistName,
  required Duration duration,
  required DateTime addedAt,
}) => CloudLibraryItem(
  id: id,
  title: title,
  artistName: artistName,
  albumTitle: null,
  albumArtist: null,
  trackNumber: null,
  discNumber: null,
  year: null,
  genres: const [],
  duration: duration,
  hasArtwork: true,
  analysisStatus: CloudAnalysisStatus.ready,
  customTitle: null,
  customArtistName: null,
  customAlbumTitle: null,
  addedAt: addedAt,
  updatedAt: addedAt,
  favorite: false,
  customValence: null,
  customArousal: null,
  playCount: 0,
  lastPlayedAt: null,
);
