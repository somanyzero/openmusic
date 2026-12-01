import 'package:owlsonic/layers/domain/entities/cloud/cloud_sync_events.dart';

/// Turns the user's new order of the TRACK entries into the full item order
/// the server expects. External entries are not shown in the track list, so
/// they keep their slots; tracks fill the remaining slots in the new order.
///
/// [entries] is the current full list sorted by position, [trackItemOrder] the
/// new order of exactly its track item ids.
List<String> mergeReorder(
  List<CloudPlaylistEntryRef> entries,
  List<String> trackItemOrder,
) {
  final trackSlots = entries.where((e) => !e.isExternal).length;
  if (trackItemOrder.length != trackSlots ||
      trackItemOrder.toSet().length != trackSlots) {
    throw ArgumentError.value(
      trackItemOrder,
      'trackItemOrder',
      'must list every track entry exactly once',
    );
  }
  final next = trackItemOrder.iterator;
  return [
    for (final entry in entries)
      if (entry.isExternal)
        entry.itemId
      else ...[
        if (next.moveNext()) next.current,
      ],
  ];
}
