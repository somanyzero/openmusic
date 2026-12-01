import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/track_content_identity_service.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:path/path.dart' as p;

typedef TrackImportOperation = Future<void> Function(ResolvedTrackInput input);

class ImportLocalTracksResult {
  const ImportLocalTracksResult({
    required this.added,
    required this.failed,
    this.failures = const [],
    this.localOnly = false,
  });

  final int added;
  final int failed;

  /// Why files failed (cloud uploads carry the backend error category).
  final List<Failure> failures;

  /// True when the user is signed out of a configured OwlSonic backend, so the
  /// imported music exists on this device only and is not synced.
  final bool localOnly;
}

class ImportLocalTracksUseCase {
  const ImportLocalTracksUseCase(
    this._addTrack, {
    TrackContentIdentityService? contentIdentityService,
  }) : _contentIdentityService = contentIdentityService;

  final TrackImportOperation _addTrack;
  final TrackContentIdentityService? _contentIdentityService;

  Future<ImportLocalTracksResult> call(List<TrackPreview> previews) async {
    var added = 0;
    var failed = 0;
    final failures = <Failure>[];
    final seenPaths = <String>{};
    final seenIdentities = <String>{};

    for (final preview in previews) {
      final rawPath = preview.originalUrl.trim().isNotEmpty
          ? preview.originalUrl.trim()
          : preview.urlFile.trim();

      if (rawPath.isEmpty) {
        failed++;
        failures.add(const FileNotFoundFailure());
        continue;
      }

      final normalizedPath = p.normalize(rawPath);
      if (!seenPaths.add(normalizedPath)) {
        continue;
      }

      try {
        String? contentIdentity;
        final identityService = _contentIdentityService;
        if (p.isAbsolute(normalizedPath)) {
          final file = File(normalizedPath);
          if (!await file.exists()) {
            throw const FileNotFoundFailure();
          }
          final stat = await file.stat();
          if (stat.type != FileSystemEntityType.file) {
            throw const FileNotFoundFailure();
          }
          if (stat.size <= 0) {
            throw UnsupportedMediaFailure('$normalizedPath: empty file');
          }
          if (identityService != null) {
            contentIdentity = await identityService.forLocalFile(
              normalizedPath,
            );
          } else {
            final digest = await sha256.bind(file.openRead()).first;
            contentIdentity = 'sha256:$digest';
          }
        } else if (identityService != null) {
          contentIdentity = await identityService.createFor(preview);
        }

        if (contentIdentity != null &&
            contentIdentity.isNotEmpty &&
            !seenIdentities.add(contentIdentity)) {
          continue;
        }

        await _addTrack(ResolvedTrackInput.single(preview));
        added++;
      } catch (error, stackTrace) {
        final failure = failureFromException(error);
        await AppLogger.warning(
          'Local track import failed with ${failure.runtimeType}.',
          operation: 'import.local_track',
          error: error,
          stackTrace: stackTrace,
        );
        failures.add(failure);
        failed++;
      }
    }

    return ImportLocalTracksResult(
      added: added,
      failed: failed,
      failures: List.unmodifiable(failures),
    );
  }
}
