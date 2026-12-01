import 'dart:math' as math;

import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

/// How much of a Wave comes from the user's Library and how much is new.
enum WaveMixMode {
  /// 100% saved items.
  myLibrary,

  /// About half saved, half new.
  balanced,

  /// 100% unsaved items.
  discover,
}

class WaveMix<T> {
  const WaveMix(this.items, {required this.shortOfNew});

  final List<T> items;

  /// Balanced mode wanted new items and had too few; saved ones filled the
  /// rest so the music does not stop (for example while offline).
  final bool shortOfNew;
}

/// Mixes the two sources of a Wave. Pure and deterministic; ranking inside
/// each source is decided elsewhere.
///
/// * [WaveMixMode.myLibrary]: only [saved], never a new item.
/// * [WaveMixMode.discover]: only [fresh]; if there is none the result is
///   empty rather than falling back to saved items.
/// * [WaveMixMode.balanced]: alternates saved and new, saved first, so any
///   prefix is about half and half; a missing side is filled from the other.
WaveMix<T> mixWave<T>({
  required WaveMixMode mode,
  required List<T> saved,
  required List<T> fresh,
  required int count,
}) {
  if (count <= 0) return WaveMix<T>(const [], shortOfNew: false);
  switch (mode) {
    case WaveMixMode.myLibrary:
      return WaveMix(saved.take(count).toList(), shortOfNew: false);
    case WaveMixMode.discover:
      return WaveMix(fresh.take(count).toList(), shortOfNew: false);
    case WaveMixMode.balanced:
      final wantFresh = count ~/ 2;
      final result = <T>[];
      var s = 0, f = 0;
      for (var i = 0; i < count; i++) {
        final preferFresh = i.isOdd;
        final canFresh = f < fresh.length;
        final canSaved = s < saved.length;
        if (preferFresh && canFresh) {
          result.add(fresh[f++]);
        } else if (!preferFresh && canSaved) {
          result.add(saved[s++]);
        } else if (canSaved) {
          result.add(saved[s++]);
        } else if (canFresh) {
          result.add(fresh[f++]);
        } else {
          break;
        }
      }
      final freshUsed = f;
      return WaveMix(result, shortOfNew: freshUsed < wantFresh);
  }
}

/// Orders server candidates by similarity of their analysis to a taste
/// profile. Only candidates analysed by the SAME model, version and
/// dimension as the profile are comparable; anything else keeps the server's
/// order after the ranked ones (no embedding is ever invented).
List<ServerWaveCandidate> rankCandidates(
  List<ServerWaveCandidate> candidates, {
  required List<double>? profile,
  required String? model,
  required String? version,
}) {
  if (profile == null || profile.isEmpty || model == null || version == null) {
    return List.of(candidates);
  }
  final scored = <(double, int, ServerWaveCandidate)>[];
  final rest = <ServerWaveCandidate>[];
  for (var i = 0; i < candidates.length; i++) {
    final a = candidates[i].analysis;
    if (a.embeddingModel == model &&
        a.embeddingVersion == version &&
        a.embedding.length == profile.length) {
      scored.add((_cosine(profile, a.embedding), i, candidates[i]));
    } else {
      rest.add(candidates[i]);
    }
  }
  scored.sort((x, y) {
    final byScore = y.$1.compareTo(x.$1);
    return byScore != 0 ? byScore : x.$2.compareTo(y.$2);
  });
  return [for (final s in scored) s.$3, ...rest];
}

double _cosine(List<double> a, List<double> b) {
  var dot = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  if (na == 0 || nb == 0) return -1;
  return dot / (math.sqrt(na) * math.sqrt(nb));
}

/// Whether a server candidate can be played right now without being saved:
/// a shared asset the server lists as ready. It is played by its own asset id
/// (`POST /v1/playback/assets/{id}/resolve`), so no provider identity is
/// needed. A catalog Track that is not in the user's library is not playable
/// until it is added.
bool canPlayCandidateNow(ServerWaveCandidate candidate) =>
    candidate.availability == WaveAvailability.sharedReady &&
    candidate.kind == WaveRefKind.sharedAsset;
