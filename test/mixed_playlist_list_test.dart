import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_sync_events.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/presentation/features/playlist/ui/mixed_playlist_list.dart';

import 'support/ux_harness.dart';

ExternalItem _ext(String id, {String provider = 'soundcloud'}) => ExternalItem(
  id: id,
  provider: provider,
  providerTrackId: 'p-$id',
  title: 'Saved $id',
  artistName: 'Ext Artist',
  albumTitle: null,
  durationMs: 1000,
  artworkUrl: null,
  favorite: false,
  addedAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

MixedPlaylistEntry _track(String entryId, String trackId, int pos) =>
    MixedPlaylistEntry(
      ref: CloudPlaylistEntryRef(
        itemId: entryId,
        position: pos,
        trackId: trackId,
      ),
    );

MixedPlaylistEntry _external(
  String entryId,
  String itemId,
  int pos, {
  ExternalItem? item,
}) => MixedPlaylistEntry(
  ref: CloudPlaylistEntryRef(
    itemId: entryId,
    position: pos,
    externalItemId: itemId,
  ),
  external: item,
);

void main() {
  useTestLocalization();
  late List<List<String>> reorders;
  late List<String> removed;
  late List<String> playedTracks;
  late List<String> playedExternal;
  Object? failWith;

  setUp(() {
    reorders = [];
    removed = [];
    playedTracks = [];
    playedExternal = [];
    failWith = null;
  });

  // Order: track A, saved X, saved X again (duplicate), track A again, gone.
  List<MixedPlaylistEntry> entries() => [
    _track('e1', 'ta', 0),
    _external('e2', 'x', 1, item: _ext('x')),
    _external('e3', 'x', 2, item: _ext('x')),
    _track('e4', 'ta', 3),
    _external('e5', 'gone', 4),
  ];

  Future<void> pump(WidgetTester tester, {Locale locale = const Locale('en')}) {
    final tracks = [localTrack('ta', 'Local Song')];
    return pumpApp(
      tester,
      theme: ThemeData(),
      locale: locale,
      size: const Size(420, 900),
      home: Scaffold(
        body: MixedPlaylistList(
          entries: entries(),
          tracksOf: tracks,
          onReorder: (ids) async {
            if (failWith != null) throw failWith!;
            reorders.add(ids);
          },
          onRemove: (id) async {
            if (failWith != null) throw failWith!;
            removed.add(id);
          },
          onPlayTrack: (t, q) => playedTracks.add('${t.id}/${q.length}'),
          onPlayExternal: (i) async => playedExternal.add(i.id),
        ),
      ),
    );
  }

  testWidgets(
    'every entry is a row in server order; duplicates and unavailable are shown',
    (tester) async {
      await pump(tester);
      final rows = ['e1', 'e2', 'e3', 'e4', 'e5']
          .map(
            (id) =>
                tester.getTopLeft(find.byKey(ValueKey('mixed-entry-$id'))).dy,
          )
          .toList();
      expect([...rows]..sort(), rows, reason: 'rows follow the server order');
      expect(
        find.text('Local Song'),
        findsNWidgets(2),
        reason: 'a track twice = two rows',
      );
      expect(find.text('Saved x'), findsNWidgets(2));
      expect(find.text('Added more than once'), findsNWidgets(4));
      expect(find.text('No longer in your Library'), findsWidgets);
      expect(find.text('Ext Artist · SoundCloud'), findsNWidgets(2));
      expect(find.text('Saved, not downloaded'), findsNWidgets(2));
    },
  );

  testWidgets(
    'tracks play with the playable tracks as queue; saved songs play by identity; unavailable do nothing',
    (tester) async {
      await pump(tester);
      await tester.tap(find.byKey(const ValueKey('mixed-entry-e1')));
      await tester.tap(find.byKey(const ValueKey('mixed-entry-e2')));
      await tester.tap(find.byKey(const ValueKey('mixed-entry-e5')));
      expect(playedTracks, ['ta/2']);
      expect(playedExternal, ['x']);
    },
  );

  testWidgets('remove removes that one entry only (by entry id)', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('mixed-remove-e3')));
    await tester.pump();
    expect(removed, ['e3']);
  });

  testWidgets('dragging sends the order of ALL entries, duplicates included', (
    tester,
  ) async {
    await pump(tester);
    final handle = find.byIcon(Icons.drag_handle_rounded).at(1); // row e2
    await tester.timedDrag(
      handle,
      const Offset(0, 130),
      const Duration(milliseconds: 600),
    );
    await tester.pumpAndSettle();
    expect(reorders, hasLength(1));
    expect(reorders.single.toSet(), {'e1', 'e2', 'e3', 'e4', 'e5'});
    expect(reorders.single.length, 5);
    expect(reorders.single, isNot(['e1', 'e2', 'e3', 'e4', 'e5']));
    expect(reorders.single.indexOf('e2'), greaterThan(1));
  });

  testWidgets('a failed reorder or remove is explained, never silent', (
    tester,
  ) async {
    await pump(tester);
    failWith = const ValidationFailure('cloud.signedOut');
    await tester.tap(find.byKey(const ValueKey('mixed-remove-e1')));
    await tester.pump();
    expect(
      find.text('Saving songs is not available right now'),
      findsOneWidget,
    );
  });

  testWidgets('Russian', (tester) async {
    await pump(tester, locale: const Locale('ru'));
    expect(find.text('Больше нет в медиатеке'), findsWidgets);
    expect(find.text('Добавлено несколько раз'), findsWidgets);
  });
}
