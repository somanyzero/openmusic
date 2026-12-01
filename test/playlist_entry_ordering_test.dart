import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/data/repositories/playlist_entry_ordering.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_sync_events.dart';

CloudPlaylistEntryRef track(String id, int pos) =>
    CloudPlaylistEntryRef(itemId: id, position: pos, trackId: 't-$id');
CloudPlaylistEntryRef ext(String id, int pos) =>
    CloudPlaylistEntryRef(itemId: id, position: pos, externalItemId: 'x-$id');

void main() {
  test('external entries keep their slots; tracks fill the rest', () {
    final entries = [track('a', 0), ext('X', 1), track('b', 2), ext('Y', 3)];
    expect(mergeReorder(entries, ['b', 'a']), ['b', 'X', 'a', 'Y']);
  });

  test('only tracks: the order is the new order', () {
    expect(mergeReorder([track('a', 0), track('b', 1)], ['b', 'a']), [
      'b',
      'a',
    ]);
  });

  test('duplicates of one song (distinct item ids) are ordinary entries', () {
    final entries = [track('a1', 0), ext('X', 1), track('a2', 2)];
    expect(mergeReorder(entries, ['a2', 'a1']), ['a2', 'X', 'a1']);
  });

  test('an external-only playlist has nothing to reorder', () {
    expect(mergeReorder([ext('X', 0)], const []), ['X']);
  });

  test('a track order that omits or repeats an entry is refused', () {
    final entries = [track('a', 0), ext('X', 1), track('b', 2)];
    expect(() => mergeReorder(entries, ['a']), throwsArgumentError);
    expect(() => mergeReorder(entries, ['a', 'a']), throwsArgumentError);
    expect(() => mergeReorder(entries, ['a', 'b', 'c']), throwsArgumentError);
  });
}
