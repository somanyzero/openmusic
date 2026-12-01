import 'dart:io';

import 'package:drift/drift.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/domain/repositories/track_removal_repository.dart';
import 'package:path/path.dart' as path;

class TrackRemovalRepositoryImpl implements TrackRemovalRepository {
  TrackRemovalRepositoryImpl({required this.database, required this.appDir});

  final AppDatabase database;
  final String appDir;

  @override
  Future<void> removeTrack(String trackId) async {
    await database.transaction(() async {
      final track = await (database.select(
        database.trackTable,
      )..where((row) => row.id.equals(trackId))).getSingleOrNull();
      if (track == null) throw NotFoundFailure('track', trackId);

      final artistRows = await (database.select(
        database.trackArtistTable,
      )..where((row) => row.trackId.equals(trackId))).get();
      final artistIds = artistRows.map((row) => row.artistId).toSet();

      await (database.delete(
        database.downloadTaskTable,
      )..where((row) => row.trackId.equals(trackId))).go();
      await (database.delete(
        database.playlistTrackTable,
      )..where((row) => row.trackId.equals(trackId))).go();
      await (database.delete(
        database.trackArtistTable,
      )..where((row) => row.trackId.equals(trackId))).go();
      await (database.delete(
        database.trackTable,
      )..where((row) => row.id.equals(trackId))).go();

      final assets = [
        track.pathToFile,
        track.imageUrl,
      ].whereType<String>().where((asset) => asset.isNotEmpty).toSet();
      if (assets.isNotEmpty) {
        final referencedManagedPaths = await _referencedManagedPaths();
        for (final asset in assets) {
          final managed = _resolveManagedPath(asset);
          if (managed == null || referencedManagedPaths.contains(managed)) {
            continue;
          }
          await database
              .into(database.fileCleanupTaskTable)
              .insert(
                FileCleanupTaskTableCompanion.insert(
                  path: asset,
                  createdAt: DateTime.now(),
                ),
                mode: InsertMode.insertOrIgnore,
              );
        }
      }

      for (final artistId in artistIds) {
        final stillReferenced =
            await (database.select(database.trackArtistTable)
                  ..where((row) => row.artistId.equals(artistId))
                  ..limit(1))
                .getSingleOrNull();
        if (stillReferenced == null) {
          await (database.delete(
            database.artistTable,
          )..where((row) => row.id.equals(artistId))).go();
        }
      }
    });

    await cleanupPending();
  }

  @override
  Future<void> cleanupPending() async {
    final tasks = await database.select(database.fileCleanupTaskTable).get();
    if (tasks.isEmpty) return;
    final referencedManagedPaths = await _referencedManagedPaths();
    for (final task in tasks) {
      final managed = _resolveManagedPath(task.path);
      if (managed == null || referencedManagedPaths.contains(managed)) {
        await (database.delete(
          database.fileCleanupTaskTable,
        )..where((row) => row.path.equals(task.path))).go();
        continue;
      }
      if (await _deleteOwnedAsset(managed)) {
        await (database.delete(
          database.fileCleanupTaskTable,
        )..where((row) => row.path.equals(task.path))).go();
      }
    }
  }

  Future<Set<String>> _referencedManagedPaths() async {
    final rows = await database.select(database.trackTable).get();
    final referenced = <String>{};
    for (final row in rows) {
      final audioPath = _resolveManagedPath(row.pathToFile);
      if (audioPath != null) referenced.add(audioPath);
      final imagePath = _resolveManagedPath(row.imageUrl);
      if (imagePath != null) referenced.add(imagePath);
    }
    return referenced;
  }

  String? _resolveManagedPath(String? storedPath) {
    if (storedPath == null || storedPath.isEmpty) return null;
    final uri = Uri.tryParse(storedPath);
    if (uri != null &&
        uri.hasScheme &&
        uri.scheme.length > 1 &&
        uri.scheme != 'file') {
      return null;
    }
    final rawPath = uri?.scheme == 'file' ? uri!.toFilePath() : storedPath;
    final root = path.normalize(path.absolute(appDir));
    final candidate = path.normalize(
      path.isAbsolute(rawPath) ? rawPath : path.join(root, rawPath),
    );
    if (!path.isWithin(root, candidate)) return null;
    return candidate;
  }

  Future<bool> _deleteOwnedAsset(String managedCandidate) async {
    try {
      final file = File(managedCandidate);
      if (await file.exists()) await file.delete();
      return true;
    } catch (error, stackTrace) {
      await AppLogger.log(
        '[TrackRemovalRepository] Failed to delete $managedCandidate: '
        '$error, stackTrace: $stackTrace',
      );
      return false;
    }
  }
}
