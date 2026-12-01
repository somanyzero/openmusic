import 'package:drift/drift.dart';

/// System archive of tracks removed from playlists via Smart Cleanup.
/// Separate from normal user playlists so archived items remember their
/// source playlist and removal reason and can be restored in one tap.
class ArchivedPlaylistTrackTable extends Table {
  TextColumn get id => text()();
  TextColumn get ownerKey => text().withDefault(const Constant('_device'))();
  TextColumn get playlistId => text()();
  TextColumn get playlistName => text()();
  TextColumn get trackId => text()();
  TextColumn get reason => text()();
  TextColumn get reasonDetail => text().nullable()();
  DateTimeColumn get archivedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}
