import 'package:equatable/equatable.dart';

class SyncedLyricLine extends Equatable {
  const SyncedLyricLine({required this.timestamp, required this.text});

  final Duration timestamp;
  final String text;

  @override
  List<Object> get props => [timestamp, text];
}

/// Timeline parsed from LRC synced text for real-time highlighting and
/// tap-to-seek in the player.
class SyncedLyricsTimeline extends Equatable {
  const SyncedLyricsTimeline(this.lines);

  final List<SyncedLyricLine> lines;

  bool get isEmpty => lines.isEmpty;
  bool get isNotEmpty => lines.isNotEmpty;

  static final RegExp _offsetTag = RegExp(
    r'^\s*\[offset:\s*([+-]?\d+)\s*\]\s*$',
    caseSensitive: false,
  );
  static final RegExp _timestampedLine = RegExp(
    r'^\s*((?:\[\d{1,3}:\d{2}(?:[\.:]\d{1,3})?\])+)(.*)$',
  );
  static final RegExp _timestamp = RegExp(
    r'\[(\d{1,3}):(\d{2})(?:[\.:](\d{1,3}))?\]',
  );
  static final RegExp _enhancedTimestamp = RegExp(
    r'<\d{1,3}:\d{2}(?:[\.:]\d{1,3})?>',
  );

  static SyncedLyricsTimeline? tryParse(String? syncedText) {
    if (syncedText == null || syncedText.trim().isEmpty) return null;
    final normalized = syncedText
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceFirst('\ufeff', '');

    var offsetMs = 0;
    final parsed = <({int order, SyncedLyricLine line})>[];
    var order = 0;

    for (final rawLine in normalized.split('\n')) {
      final offsetMatch = _offsetTag.firstMatch(rawLine);
      if (offsetMatch != null) {
        offsetMs = int.tryParse(offsetMatch.group(1)!) ?? 0;
        continue;
      }
      final match = _timestampedLine.firstMatch(rawLine);
      if (match == null) continue;
      final stamps = _timestamp.allMatches(match.group(1)!).toList();
      if (stamps.isEmpty) continue;
      final text = match.group(2)!.replaceAll(_enhancedTimestamp, '').trim();
      if (text.isEmpty) continue;

      for (final stamp in stamps) {
        final minutes = int.parse(stamp.group(1)!);
        final seconds = int.parse(stamp.group(2)!);
        if (seconds >= 60) continue;
        final fractionRaw = stamp.group(3);
        var millis = 0;
        if (fractionRaw != null) {
          millis = switch (fractionRaw.length) {
            1 => int.parse(fractionRaw) * 100,
            2 => int.parse(fractionRaw) * 10,
            _ => int.parse(fractionRaw.substring(0, 3)),
          };
        }
        final totalMs = ((minutes * 60 + seconds) * 1000 + millis - offsetMs)
            .clamp(0, 86400000);
        parsed.add((
          order: order++,
          line: SyncedLyricLine(
            timestamp: Duration(milliseconds: totalMs),
            text: text,
          ),
        ));
      }
    }

    if (parsed.isEmpty) return null;
    parsed.sort((a, b) {
      final cmp = a.line.timestamp.compareTo(b.line.timestamp);
      return cmp != 0 ? cmp : a.order.compareTo(b.order);
    });
    return SyncedLyricsTimeline(
      List.unmodifiable([for (final entry in parsed) entry.line]),
    );
  }

  /// Active line index at [position], or `-1` before the first timestamp.
  int activeIndexAt(Duration position) {
    if (lines.isEmpty || position < lines.first.timestamp) return -1;
    var low = 0;
    var high = lines.length - 1;
    var best = 0;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (lines[mid].timestamp <= position) {
        best = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return best;
  }

  @override
  List<Object> get props => [lines];
}
