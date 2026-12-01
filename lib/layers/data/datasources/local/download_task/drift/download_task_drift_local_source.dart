import 'package:drift/drift.dart';
import 'package:owlsonic/layers/data/models/download_task_dto.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/download_task/download_task_local_data_source.dart';
import 'package:owlsonic/layers/domain/entities/download_track_task.dart';

class DownloadTaskDriftLocalSource implements DownloadTaskLocalDataSource {
  final AppDatabase database;

  DownloadTaskDriftLocalSource(this.database);

  @override
  Future<List<DownloadTaskDto>> getAll() async {
    final rows = await database.select(database.downloadTaskTable).get();
    return rows.map(DownloadTaskDto.fromDataClass).toList();
  }

  @override
  Stream<List<DownloadTaskDto>> watchAll() {
    return database
        .select(database.downloadTaskTable)
        .watch()
        .map((rows) => rows.map(DownloadTaskDto.fromDataClass).toList());
  }

  @override
  Future<bool> enqueue({
    required String trackId,
    required String originalUrl,
    required DateTime createdAt,
  }) async {
    final affected = await database.customUpdate(
      '''
INSERT INTO download_task_table (
  track_id, original_url, status, created_at, lease_owner, lease_until,
  failure_code, failure_message, failure_details, failed_at
) VALUES (?, ?, ?, ?, NULL, NULL, NULL, NULL, NULL, NULL)
ON CONFLICT(track_id) DO UPDATE SET
  original_url = excluded.original_url,
  status = excluded.status,
  created_at = excluded.created_at,
  lease_owner = NULL,
  lease_until = NULL,
  failure_code = NULL,
  failure_message = NULL,
  failure_details = NULL,
  failed_at = NULL
WHERE download_task_table.status IN (?, ?)
''',
      variables: [
        Variable<String>(trackId),
        Variable<String>(originalUrl),
        Variable<String>(DownloadStatus.queued.name),
        Variable<DateTime>(createdAt),
        Variable<String>(DownloadStatus.completed.name),
        Variable<String>(DownloadStatus.failed.name),
      ],
      updates: {database.downloadTaskTable},
    );
    return affected == 1;
  }

  @override
  Future<DownloadTaskDto?> claimNext({
    required String ownerId,
    required DateTime leaseUntil,
  }) async {
    final now = DateTime.now();
    final rows = await database.customWriteReturning(
      '''
UPDATE download_task_table
SET
  status = ?,
  lease_owner = ?,
  lease_until = ?,
  failure_code = NULL,
  failure_message = NULL,
  failure_details = NULL,
  failed_at = NULL
WHERE track_id = (
  SELECT track_id
  FROM download_task_table
  WHERE status = ?
     OR (status = ? AND (lease_until IS NULL OR lease_until < ?))
  ORDER BY created_at ASC
  LIMIT 1
)
AND (
  status = ?
  OR (status = ? AND (lease_until IS NULL OR lease_until < ?))
)
RETURNING
  track_id, original_url, status, created_at,
  failure_code, failure_message, failure_details, failed_at
''',
      variables: [
        Variable<String>(DownloadStatus.downloading.name),
        Variable<String>(ownerId),
        Variable<DateTime>(leaseUntil),
        Variable<String>(DownloadStatus.queued.name),
        Variable<String>(DownloadStatus.downloading.name),
        Variable<DateTime>(now),
        Variable<String>(DownloadStatus.queued.name),
        Variable<String>(DownloadStatus.downloading.name),
        Variable<DateTime>(now),
      ],
      updates: {database.downloadTaskTable},
      updateKind: UpdateKind.update,
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return DownloadTaskDto(
      trackId: row.read<String>('track_id'),
      originalUrl: row.read<String>('original_url'),
      status: DownloadStatus.values.byName(row.read<String>('status')),
      createdAt: row.read<DateTime>('created_at'),
      failure: _failureFromColumns(
        code: row.readNullable<String>('failure_code'),
        message: row.readNullable<String>('failure_message'),
        details: row.readNullable<String>('failure_details'),
        failedAt: row.readNullable<DateTime>('failed_at'),
      ),
    );
  }

  @override
  Future<bool> renewLease({
    required String trackId,
    required String ownerId,
    required DateTime leaseUntil,
  }) async {
    final affected = await database.customUpdate(
      'UPDATE download_task_table SET lease_until = ? '
      'WHERE track_id = ? AND status = ? AND lease_owner = ?',
      variables: [
        Variable<DateTime>(leaseUntil),
        Variable<String>(trackId),
        Variable<String>(DownloadStatus.downloading.name),
        Variable<String>(ownerId),
      ],
      updates: const {},
      updateKind: UpdateKind.update,
    );
    return affected == 1;
  }

  @override
  Future<bool> releaseLease({
    required String trackId,
    required String ownerId,
  }) async {
    final affected =
        await (database.update(database.downloadTaskTable)..where(
              (t) => t.trackId.equals(trackId) & t.leaseOwner.equals(ownerId),
            ))
            .write(
              DownloadTaskTableCompanion(
                status: Value(DownloadStatus.queued.name),
                leaseOwner: const Value(null),
                leaseUntil: const Value(null),
              ),
            );
    return affected == 1;
  }

  @override
  Future<bool> markFailedIfOwned({
    required String trackId,
    required String ownerId,
    required DownloadFailureInfo failure,
  }) async {
    final affected =
        await (database.update(database.downloadTaskTable)..where(
              (t) => t.trackId.equals(trackId) & t.leaseOwner.equals(ownerId),
            ))
            .write(
              DownloadTaskTableCompanion(
                status: Value(DownloadStatus.failed.name),
                leaseOwner: const Value(null),
                leaseUntil: const Value(null),
                failureCode: Value(failure.code),
                failureMessage: Value(failure.message),
                failureDetails: Value(failure.details),
                failedAt: Value(failure.failedAt),
              ),
            );
    return affected == 1;
  }

  @override
  Future<int> requeueFailed({
    required Set<String> codes,
    required DateTime failedBefore,
  }) {
    if (codes.isEmpty) return Future.value(0);
    return (database.update(database.downloadTaskTable)..where(
          (t) =>
              t.status.equals(DownloadStatus.failed.name) &
              t.failureCode.isIn(codes) &
              t.failedAt.isSmallerThanValue(failedBefore),
        ))
        .write(
          DownloadTaskTableCompanion(
            status: Value(DownloadStatus.queued.name),
            failureCode: const Value(null),
            failureMessage: const Value(null),
            failureDetails: const Value(null),
            failedAt: const Value(null),
          ),
        );
  }

  @override
  Future<DownloadTaskDto?> getByTrackId(String trackId) async {
    final row = await (database.select(
      database.downloadTaskTable,
    )..where((t) => t.trackId.equals(trackId))).getSingleOrNull();
    return row == null ? null : DownloadTaskDto.fromDataClass(row);
  }

  static DownloadFailureInfo? _failureFromColumns({
    required String? code,
    required String? message,
    required String? details,
    required DateTime? failedAt,
  }) {
    if (code == null &&
        message == null &&
        details == null &&
        failedAt == null) {
      return null;
    }
    return DownloadFailureInfo(
      code: code ?? DownloadFailureCodes.unknown,
      message: message ?? '',
      details: details ?? '',
      failedAt: failedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}
