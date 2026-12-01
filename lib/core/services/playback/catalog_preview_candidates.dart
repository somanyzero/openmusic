import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';

final RegExp _unwantedVariantPattern = RegExp(
  r'\b(?:slowed|sped\s+up|nightcore|karaoke|tribute|8d|cover|instrumental|lullaby|reverb)\b',
  caseSensitive: false,
);

String _norm(String value) => value
    .toLowerCase()
    .replaceAll('ё', 'е')
    .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Ranks online search results (SoundCloud + YouTube) for a catalog track
/// without penalizing YouTube items for appearing after 30 SoundCloud items,
/// and returns up to [maxCandidates] diverse candidates so callers can try the
/// next stream if the top candidate is region-locked or Go+ snipped.
List<TrackPreview> rankPreviewCandidates(
  List<TrackPreview> results, {
  required String title,
  required String artist,
  Duration? duration,
  int maxCandidates = 4,
}) {
  if (results.isEmpty) return const [];

  final targetTitle = _norm(title);
  final targetArtist = _norm(artist);
  final targetHasVariant = _unwantedVariantPattern.hasMatch(title);
  final targetMs = duration?.inMilliseconds ?? 0;

  final perSourceIndex = <SourceType, int>{};
  final scored = <({TrackPreview preview, double score})>[];

  for (final r in results) {
    final localIdx = perSourceIndex.update(
      r.source,
      (v) => v + 1,
      ifAbsent: () => 0,
    );
    var score = -localIdx * 0.025;

    final rTitle = _norm(r.title);
    final rArtist = _norm(r.artist);
    final combined = '$rArtist $rTitle';

    if (targetTitle.isNotEmpty) {
      if (rTitle == targetTitle) {
        score += 0.65;
      } else if (rTitle.contains(targetTitle) ||
          combined.contains(targetTitle)) {
        score += 0.45;
      } else {
        score -= 0.35;
      }
    }

    if (targetArtist.isNotEmpty) {
      if (rArtist == targetArtist || rArtist.contains(targetArtist)) {
        score += 0.45;
      } else if (combined.contains(targetArtist)) {
        score += 0.35;
      }
    }

    if (!targetHasVariant &&
        (_unwantedVariantPattern.hasMatch(r.title) ||
            _unwantedVariantPattern.hasMatch(r.artist))) {
      score -= 1.25;
    }

    final durMs = r.duration?.inMilliseconds ?? 0;
    if (targetMs > 0 && durMs > 0) {
      final delta = (durMs - targetMs).abs();
      if (delta <= 6000) {
        score += 0.70 * (1.0 - delta / 6000.0) + 0.15;
      } else if (delta <= 15000) {
        score += 0.25;
      } else if (delta > 35000) {
        score -= 0.95;
      }
    }

    scored.add((preview: r, score: score));
  }

  scored.sort((a, b) => b.score.compareTo(a.score));

  final out = <TrackPreview>[];
  final seenKeys = <String>{};
  for (final item in scored) {
    if (out.length >= maxCandidates) break;
    final key = '${item.preview.source.name}:${item.preview.id}';
    if (seenKeys.add(key)) {
      out.add(item.preview);
    }
  }

  // Ensure both YouTube and SoundCloud have at least one representative when
  // available so a failure on one provider seamlessly falls over to the other.
  for (final wantSource in const [SourceType.youtube, SourceType.soundcloud]) {
    if (out.any((p) => p.source == wantSource)) continue;
    final bestOther = scored
        .where((s) => s.preview.source == wantSource)
        .firstOrNull;
    if (bestOther != null) {
      if (out.length >= maxCandidates && out.isNotEmpty) {
        out[out.length - 1] = bestOther.preview;
      } else {
        out.add(bestOther.preview);
      }
    }
  }

  return out;
}
