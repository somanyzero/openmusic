import 'package:drift/drift.dart';

/// Remembers Smart Cleanup suggestions that the user explicitly chose to keep
/// ("Keep" / "Keep both") so they are not re-suggested on every visit.
class PlaylistCleanupDismissalTable extends Table {
  TextColumn get ownerKey => text().withDefault(const Constant('_device'))();
  TextColumn get playlistId => text()();
  TextColumn get itemKey => text()();
  TextColumn get reason => text()();
  DateTimeColumn get dismissedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {ownerKey, playlistId, itemKey, reason};
}
