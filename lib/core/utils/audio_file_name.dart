import 'dart:convert';

const _maxNameBytes = 180;

final _invalidFileChars = RegExp(r'[\\/:*?"<>|\x00-\x1F\x7F]');
final _whitespace = RegExp(r'\s+');
final _leadingDots = RegExp(r'^\.+');
final _trailingDotsOrSpaces = RegExp(r'[.\s]+$');
final _windowsReservedDevice = RegExp(
  r'^(?:CON|PRN|AUX|NUL|COM[1-9\u00B9\u00B2\u00B3]|LPT[1-9\u00B9\u00B2\u00B3])(?:\..*)?$',
  caseSensitive: false,
);

String _sanitizePart(String? value) {
  var cleaned = (value ?? '')
      .replaceAll(_invalidFileChars, '_')
      .replaceAll(_whitespace, ' ')
      .trim()
      .replaceAll(_trailingDotsOrSpaces, '')
      .trim();
  if (cleaned.isNotEmpty && _windowsReservedDevice.hasMatch(cleaned)) {
    cleaned = '_$cleaned';
  }
  return cleaned;
}

/// File name (without extension) for audio kept on the device:
/// "Artist - Title - source - 1a2b3c4d". Readable in file managers and other
/// players; the short id keeps same-named tracks apart and makes the name
/// deterministic per track, so an existing file is recognised and reused.
String audioFileBase({
  required String? artist,
  required String? title,
  required String source,
  required String id,
}) {
  var name = [
    for (final part in [_sanitizePart(artist), _sanitizePart(title)])
      if (part.isNotEmpty) part,
  ].join(' - ');
  // Byte-budgeted, rune-safe cut: file systems allow 255 bytes per name, and
  // the source, id, extension and ".part" suffix still follow.
  if (utf8.encode(name).length > _maxNameBytes) {
    final cut = StringBuffer();
    var bytes = 0;
    for (final rune in name.runes) {
      final char = String.fromCharCode(rune);
      bytes += utf8.encode(char).length;
      if (bytes > _maxNameBytes) break;
      cut.write(char);
    }
    name = cut.toString();
  }
  name = name
      .replaceFirst(_leadingDots, '')
      .replaceAll(_trailingDotsOrSpaces, '')
      .trim();
  if (name.isNotEmpty && _windowsReservedDevice.hasMatch(name)) {
    name = '_$name';
  }

  final cleanSource = _sanitizePart(
    source,
  ).replaceFirst(_leadingDots, '').trim();
  final compactId = id.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
  final shortId = compactId.length > 8
      ? compactId.substring(compactId.length - 8)
      : compactId;

  var stem = [
    if (name.isNotEmpty) name,
    if (cleanSource.isNotEmpty) cleanSource,
    if (shortId.isNotEmpty) shortId,
  ].join(' - ');
  stem = stem
      .replaceFirst(_leadingDots, '')
      .replaceAll(_trailingDotsOrSpaces, '')
      .trim();
  if (stem.isEmpty) return 'track';
  if (_windowsReservedDevice.hasMatch(stem)) return '_$stem';
  return stem;
}
