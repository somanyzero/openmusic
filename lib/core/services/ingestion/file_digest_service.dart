import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

class FileDigest {
  const FileDigest({required this.sha256Hex, required this.sizeBytes});

  /// Lowercase hex SHA-256 of the exact bytes read.
  final String sha256Hex;
  final int sizeBytes;
}

/// The file cannot be contributed: it is outside the app directory, missing,
/// or it changed while it was being read.
class FileDigestException implements Exception {
  const FileDigestException(this.code);
  final String code;

  @override
  String toString() => 'FileDigestException($code)';
}

/// Hashes a job's file in a background isolate by streaming it, so memory use
/// does not grow with the file size. Nothing is cached: an upload re-hashes
/// the file so an edited file is never sent under an old hash.
class FileDigestService {
  const FileDigestService({required this.appDir});

  final String appDir;

  /// Resolves an app-relative [relativePath] and refuses anything that leaves
  /// [appDir] (absolute paths, `..`, symlink-free by construction).
  String resolve(String relativePath) {
    if (relativePath.isEmpty || p.isAbsolute(relativePath)) {
      throw const FileDigestException('path_not_relative');
    }
    final resolved = p.normalize(p.join(appDir, relativePath));
    if (!p.isWithin(p.normalize(appDir), resolved)) {
      throw const FileDigestException('path_outside_app_dir');
    }
    return resolved;
  }

  Future<FileDigest> digest(String relativePath) async {
    final path = resolve(relativePath);
    final file = File(path);
    final FileStat before;
    try {
      before = await file.stat();
    } on FileSystemException {
      throw const FileDigestException('file_missing');
    }
    if (before.type != FileSystemEntityType.file) {
      throw const FileDigestException('file_missing');
    }
    final result = await Isolate.run(() => _hash(path));
    final after = await file.stat();
    if (after.size != result.sizeBytes ||
        after.modified != before.modified ||
        before.size != result.sizeBytes) {
      throw const FileDigestException('file_changed');
    }
    return result;
  }

  /// True when the file still has exactly [expected]'s bytes.
  Future<bool> matches(String relativePath, FileDigest expected) async {
    try {
      final now = await digest(relativePath);
      return now.sha256Hex == expected.sha256Hex &&
          now.sizeBytes == expected.sizeBytes;
    } on FileDigestException {
      return false;
    }
  }

  static Future<FileDigest> _hash(String path) async {
    var size = 0;
    final digest = await sha256
        .bind(
          File(path).openRead().map((chunk) {
            size += chunk.length;
            return chunk;
          }),
        )
        .first;
    return FileDigest(sha256Hex: digest.toString(), sizeBytes: size);
  }
}
