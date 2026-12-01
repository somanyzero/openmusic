import 'package:drift/drift.dart';

/// A recommendation session (`WaveSessionId` is [id]). Distinct from track ids
/// and queue slot ids. At most one row per owner is [stateActive]; ended rows
/// only stay while queue slots still point at them.
class WaveSessionTable extends Table {
  static const stateActive = 'active';
  static const stateEnded = 'ended';

  TextColumn get id => text()();
  TextColumn get state => text()();

  /// `WaveOwner.key`: the account (or the signed-out device) this Wave
  /// belongs to. Set once; a trigger refuses any later change.
  TextColumn get ownerKey => text().withLength(min: 1)();

  /// `mood`, `track` or `artist`.
  TextColumn get sourceType => text()();

  /// The source's own fields (mood target/radius/mode, or track/artist
  /// identity and profile ids) as JSON.
  TextColumn get sourceJson => text()();
  TextColumn get seedTrackId => text().nullable()();
  IntColumn get seedAudioRevision => integer().nullable()();
  TextColumn get recentTrackIdsJson => text()();
  TextColumn get profileTrackIdsJson => text()();
  TextColumn get cycleTrackIdsJson => text()();
  IntColumn get generationCount => integer()();

  /// Microseconds since epoch (UTC): a DateTime column would round to seconds.
  IntColumn get startedAtMicros => integer()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

/// One row (`id = 'current'`): the owner whose Waves this device may resume
/// after a restart. Written when `/v1/me` confirms an account (or the device
/// is signed out) and removed when a new sign-in begins, so a persisted
/// session of one account is never trusted with another account's Waves.
/// For an account, [sessionMark] is the fingerprint of the session it was
/// confirmed for: tokens stored over it (another sign-in the app did not see
/// end) no longer match, and nothing is trusted.
class WaveContextTable extends Table {
  static const currentId = 'current';

  TextColumn get id => text()();
  TextColumn get ownerKey => text().withLength(min: 1)();
  TextColumn get sessionMark => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}
