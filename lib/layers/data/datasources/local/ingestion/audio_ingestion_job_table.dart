import 'package:drift/drift.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_table.dart';

/// A client-side job that contributes the complete audio file of one local
/// track. It never holds credentials or signed URLs, and it is not a
/// dependency of playback.
///
/// Jobs belong to one account ([ownerKey]); a worker only ever claims rows of
/// the account that is currently signed in, so audio of account A is never
/// sent with the credentials of account B.
class AudioIngestionJobTable extends Table {
  TextColumn get id => text()();

  /// The account the job was created for (never empty, set once).
  TextColumn get ownerKey => text().withLength(min: 1)();

  /// The local track whose file is contributed; the job goes with the track.
  TextColumn get trackId =>
      text().references(TrackTable, #id, onDelete: KeyAction.cascade)();

  /// App-relative path of the file as stored in [TrackTable.pathToFile]. It is
  /// resolved and validated against the app directory when the job runs.
  TextColumn get filePath => text()();

  /// Client-side state, see `AudioIngestionState`.
  TextColumn get state => text()();

  /// Hex SHA-256 and size of the exact bytes to upload, set when hashing
  /// finished. The file is hashed again before uploading to detect edits.
  TextColumn get sourceSha256 => text().nullable()();
  IntColumn get sourceSizeBytes => integer().nullable()();

  /// Generated once per logical contribution so a retried request replays.
  TextColumn get idempotencyKey => text()();

  /// Server-side session id once the backend created one.
  TextColumn get serverSessionId => text().nullable()();

  /// Provider identity of the track, if it has one (a claim, never proof).
  TextColumn get claimProvider => text().nullable()();
  TextColumn get claimProviderTrackId => text().nullable()();

  IntColumn get attempts => integer().withDefault(const Constant(0))();
  DateTimeColumn get nextAttemptAt => dateTime().nullable()();
  TextColumn get lastErrorCode => text().nullable()();
  TextColumn get leaseOwner => text().nullable()();
  DateTimeColumn get leaseUntil => dateTime().nullable()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};

  @override
  List<Set<Column>> get uniqueKeys => [
    {idempotencyKey},
  ];
}
