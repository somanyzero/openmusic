import 'package:drift/drift.dart';
import 'package:owlsonic/layers/data/database/playback_session_table.dart';
import 'package:owlsonic/layers/data/database/wave_session_table.dart';
import 'package:owlsonic/layers/data/datasources/local/track/drift/track_table.dart';

class PlaybackQueueItemTable extends Table {
  TextColumn get sessionId => text().references(
    PlaybackSessionTable,
    #id,
    onDelete: KeyAction.cascade,
  )();

  /// Identifies the queue slot. The same track can occupy several slots.
  TextColumn get queueItemId => text()();

  /// The Track row of a `track` slot; null for the other kinds of slot (a
  /// provider item played from a verified shared stream, see [refKind]).
  TextColumn get trackId => text().nullable().references(
    TrackTable,
    #id,
    onDelete: KeyAction.cascade,
  )();

  /// What the slot points at: `track` (a row of the Track table) or
  /// `provider` (a provider song whose OwlSonic audio is resolved on play;
  /// [refId] is `<provider>:<provider track id>`). No fake Track row exists
  /// for the second kind.
  TextColumn get refKind => text().withDefault(const Constant('track'))();
  TextColumn get refId => text().nullable()();
  IntColumn get position => integer()();

  /// The Wave that generated this slot; null for a manual slot.
  TextColumn get waveSessionId => text().nullable().references(
    WaveSessionTable,
    #id,
    onDelete: KeyAction.setNull,
  )();

  @override
  Set<Column> get primaryKey => {sessionId, queueItemId};

  /// A `track` slot has its Track row; every other kind has none.
  @override
  List<String> get customConstraints => [
    "CHECK ((ref_kind = 'track') = (track_id IS NOT NULL))",
  ];

  @override
  List<Set<Column>> get uniqueKeys => [
    {sessionId, position},
  ];
}

/// Display data of a provider song queued for playback from a shared stream.
/// It is the only thing remembered about it: no Track, no file. Rows exist
/// while a queue slot refers to them.
class SharedPlayableSnapshotTable extends Table {
  /// `provider:<provider>:<provider track id>`.
  TextColumn get refKey => text()();
  TextColumn get provider => text()();
  TextColumn get providerTrackId => text()();
  TextColumn get title => text()();
  TextColumn get artistsJson => text().withDefault(const Constant('[]'))();
  TextColumn get album => text().nullable()();
  IntColumn get durationMs => integer().nullable()();
  TextColumn get artworkUrl => text().nullable()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {refKey};
}
