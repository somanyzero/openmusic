import 'package:drift/drift.dart';

class TrackTable extends Table {
  TextColumn get id => text()();
  TextColumn get contentIdentity => text().nullable()();
  TextColumn get title => text()();
  TextColumn get pathToFile => text().nullable()();
  IntColumn get durationMs => integer().nullable()();
  TextColumn get sourceType => text()();
  TextColumn get sourceUri => text()();
  TextColumn get mediaSourceType => text().nullable()();
  TextColumn get mediaSourceId => text().nullable()();
  TextColumn get mediaSourceUri => text().nullable()();
  DateTimeColumn get addedAt => dateTime().nullable()();
  TextColumn get album => text().nullable()();
  TextColumn get imageUrl => text().nullable()();
  TextColumn get trackDescriptorJson => text().nullable()();
  IntColumn get audioRevision => integer().withDefault(const Constant(0))();
  IntColumn get metadataRevision => integer().withDefault(const Constant(0))();
  IntColumn get likeLevel => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}
