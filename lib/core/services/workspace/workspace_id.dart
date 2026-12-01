import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Identifies the active local SQLite workspace:
/// - [WorkspaceId.guest] -> `owlsonic_guest.sqlite`
/// - [WorkspaceId.account] -> `owlsonic_account_<sanitizedId>.sqlite`
final class WorkspaceId {
  const WorkspaceId._({required this.accountId});

  const WorkspaceId.guest() : accountId = null;

  factory WorkspaceId.account(String accountId) {
    final trimmed = accountId.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId', 'Must not be empty');
    }
    return WorkspaceId._(accountId: trimmed);
  }

  final String? accountId;

  bool get isGuest => accountId == null;

  /// Stable logical key for scoping preferences/caches (e.g. `guest`,
  /// `account:018f...`).
  String get key => isGuest ? 'guest' : 'account:$sanitizedAccountId';

  String get sanitizedAccountId {
    final raw = accountId;
    if (raw == null) return 'guest';
    return raw.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  }

  /// Drift database stem (Drift appends `.sqlite`).
  String get databaseName =>
      isGuest ? 'owlsonic_guest' : 'owlsonic_account_$sanitizedAccountId';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is WorkspaceId && other.accountId == accountId);

  @override
  int get hashCode => accountId.hashCode;

  @override
  String toString() => 'WorkspaceId($key)';
}

/// Manages physical per-workspace SQLite files on disk.
class WorkspaceDatabaseFiles {
  WorkspaceDatabaseFiles({Future<Directory> Function()? supportDirectory})
    : _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  static const legacyDatabaseStem = 'owlsonic_database';
  static const _accountPrefix = 'owlsonic_account_';
  static const _sidecars = ['', '-wal', '-shm'];

  final Future<Directory> Function() _supportDirectory;

  Future<Future<Directory> Function()> get directoryProvider async {
    final dir = await _supportDirectory();
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return () async => dir;
  }

  Future<File> sqliteFile(WorkspaceId id) async {
    final dir = await _supportDirectory();
    return File(p.join(dir.path, '${id.databaseName}.sqlite'));
  }

  Future<bool> exists(WorkspaceId id) async {
    final file = await sqliteFile(id);
    return file.exists();
  }

  Future<bool> hasAnyAccountDatabase() async {
    final dir = await _supportDirectory();
    if (!await dir.exists()) return false;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (name.startsWith(_accountPrefix) && name.endsWith('.sqlite')) {
        return true;
      }
    }
    return false;
  }

  /// One-time migration from the legacy shared `owlsonic_database.sqlite`:
  /// - Pure offline users (`!hasCloudOwnerOrSession`) keep their library by
  ///   moving `owlsonic_database.sqlite` -> `owlsonic_guest.sqlite`.
  /// - Cloud users archive the mixed legacy DB to `owlsonic_database.v1.bak`
  ///   so each account initializes a clean isolated `owlsonic_account_<id>.sqlite`.
  Future<void> migrateLegacyIfNeeded({
    required bool hasCloudOwnerOrSession,
  }) async {
    final dir = await _supportDirectory();
    if (!await dir.exists()) return;
    final legacyMain = File(p.join(dir.path, '$legacyDatabaseStem.sqlite'));
    if (!await legacyMain.exists()) return;

    if (!hasCloudOwnerOrSession) {
      const guest = WorkspaceId.guest();
      if (!await exists(guest)) {
        await _moveDatabaseGroup(
          dir.path,
          fromBase: '$legacyDatabaseStem.sqlite',
          toBase: '${guest.databaseName}.sqlite',
        );
        return;
      }
    }

    await _moveDatabaseGroup(
      dir.path,
      fromBase: '$legacyDatabaseStem.sqlite',
      toBase: '$legacyDatabaseStem.v1.bak',
    );
  }

  /// When a brand-new user adds local music in Guest mode before ever signing
  /// into any account on this device, promotes `owlsonic_guest.sqlite` to that
  /// very first account so their pre-signup music is preserved seamlessly.
  /// Subsequent account switches stay 100% isolated.
  Future<bool> claimGuestForFirstAccountIfEligible(
    WorkspaceId accountWorkspace,
  ) async {
    if (accountWorkspace.isGuest) return false;
    if (await hasAnyAccountDatabase()) return false;
    const guest = WorkspaceId.guest();
    if (!await exists(guest)) return false;

    final dir = await _supportDirectory();
    await _moveDatabaseGroup(
      dir.path,
      fromBase: '${guest.databaseName}.sqlite',
      toBase: '${accountWorkspace.databaseName}.sqlite',
    );
    return true;
  }

  /// Deletes the SQLite file (+ `-wal` / `-shm`) for [id], e.g. after account
  /// deletion. Caller must ensure the database is already closed.
  Future<void> deleteWorkspaceDatabase(WorkspaceId id) async {
    final dir = await _supportDirectory();
    if (!await dir.exists()) return;
    for (final suffix in _sidecars) {
      final f = File(p.join(dir.path, '${id.databaseName}.sqlite$suffix'));
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _moveDatabaseGroup(
    String dirPath, {
    required String fromBase,
    required String toBase,
  }) async {
    for (final suffix in _sidecars) {
      final src = File(p.join(dirPath, '$fromBase$suffix'));
      if (!await src.exists()) continue;
      final dst = File(p.join(dirPath, '$toBase$suffix'));
      if (await dst.exists()) {
        try {
          await dst.delete();
        } catch (_) {}
      }
      try {
        await src.rename(dst.path);
      } catch (_) {
        await src.copy(dst.path);
        try {
          await src.delete();
        } catch (_) {}
      }
    }
  }
}
