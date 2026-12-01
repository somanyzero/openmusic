import 'dart:math' as math;

import 'package:owlsonic/core/services/recommendation/wave_candidate_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_artwork.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_embedding.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/repositories/track_embedding_repository.dart';

/// A song Wave may offer that the user has not saved, already shaped as a
/// player item (a provider identity, no Track row, no file).
class UnsavedWaveCandidate {
  const UnsavedWaveCandidate({required this.track, this.similarity});

  final Track track;

  /// Cosine similarity to the taste profile, 0..1; null when the candidate's
  /// analysis is not comparable with the local one.
  final double? similarity;
}

/// The unsaved half of a Wave. Every candidate it returns can be played now.
abstract interface class UnsavedWaveSource {
  /// False when there is nothing to offer (feature off, signed out).
  bool get isAvailable;

  /// Up to [count] playable candidates, none of them in [exclude].
  Future<List<UnsavedWaveCandidate>> take(
    int count, {
    required WaveSession session,
    required Set<String> exclude,
  });
}

/// [UnsavedWaveSource] over the server's Wave candidates.
///
/// Pipeline: pull candidates, keep those playable without saving (a shared
/// asset with a provider identity), drop what the server no longer lists as
/// available, rank by the user's taste only where the analysis is comparable,
/// and turn them into queue items. Whatever fails here leaves the Wave with
/// its saved half; no candidate is ever invented.
class ServerUnsavedWaveSource implements UnsavedWaveSource {
  ServerUnsavedWaveSource({
    required WaveCandidateSource candidates,
    required SharedPlayableSnapshotStore snapshots,
    required TrackEmbeddingRepository embeddings,
  }) : _candidates = candidates,
       _snapshots = snapshots,
       _embeddings = embeddings;

  final WaveCandidateSource _candidates;
  final SharedPlayableSnapshotStore _snapshots;
  final TrackEmbeddingRepository _embeddings;

  @override
  bool get isAvailable => _candidates.isAvailable;

  @override
  Future<List<UnsavedWaveCandidate>> take(
    int count, {
    required WaveSession session,
    required Set<String> exclude,
  }) async {
    if (!isAvailable || count <= 0) return const [];
    _candidates.beginSession(session.id);
    try {
      // Over-fetch: some will be excluded or not playable. The server lists
      // only ready, verified, analysed assets; a later revocation shows up as
      // a refused resolve, which the player handles like any unplayable item.
      final raw = await _candidates.take(count * 3);
      final playable = <ServerWaveCandidate>[];
      for (final c in raw) {
        if (!canPlayCandidateNow(c)) continue;
        if (exclude.contains(SharedAssetRef(c.id).storageKey)) continue;
        playable.add(c);
      }
      if (playable.isEmpty) return const [];

      final profile = await _profile(session);
      final ranked = rankCandidates(
        playable,
        profile: profile?.vector,
        model: profile?.model,
        version: profile?.version,
      );
      final result = <UnsavedWaveCandidate>[];
      for (final c in ranked.take(count)) {
        final item = SharedPlayable.asset(
          assetId: c.id,
          title: c.title,
          artists: c.artists,
          duration: c.durationMs == null
              ? null
              : Duration(milliseconds: c.durationMs!),
          artworkUrl: c.hasArtwork ? cloudArtworkUri(c.id) : null,
        );
        // Saved before the queue that will hold it is written.
        await _snapshots.save(item);
        result.add(
          UnsavedWaveCandidate(
            track: item.toTrack(),
            similarity: profile == null
                ? null
                : _similarityOf(
                    c,
                    profile.vector,
                    profile.model,
                    profile.version,
                  ),
          ),
        );
      }
      return result;
    } on Object catch (error) {
      await AppLogger.warning(
        'Unsaved Wave candidates unavailable',
        operation: 'wave.unsaved',
        error: error.runtimeType.toString(),
      );
      return const [];
    }
  }

  /// The user's taste: the centroid of the local embeddings of the tracks the
  /// Wave is built around, in the one analysis space most of them share.
  Future<({List<double> vector, String model, String version})?> _profile(
    WaveSession session,
  ) async {
    final ids = <String>{
      ?session.seedTrackId,
      ...session.profileTrackIds,
    }.where((id) => !isVirtualPlayableId(id)).toList();
    if (ids.isEmpty) return null;
    final bySpace = <String, List<List<double>>>{};
    final spaces = <String, ({String model, String version})>{};
    for (final id in ids) {
      for (final e in await _embeddings.getForTrack(id)) {
        if (e.modality != TrackEmbeddingModality.audio) continue;
        final key = '${e.modelId}|${e.modelVersion}|${e.vector.length}';
        bySpace.putIfAbsent(key, () => []).add(e.vector);
        spaces[key] = (model: e.modelId, version: e.modelVersion);
      }
    }
    if (bySpace.isEmpty) return null;
    final best = bySpace.entries.reduce(
      (a, b) => b.value.length > a.value.length ? b : a,
    );
    final dim = best.value.first.length;
    final centroid = List<double>.filled(dim, 0);
    for (final v in best.value) {
      for (var i = 0; i < dim; i++) {
        centroid[i] += v[i] / best.value.length;
      }
    }
    final space = spaces[best.key]!;
    return (vector: centroid, model: space.model, version: space.version);
  }

  static bool isProviderItemLike(String id) => isVirtualPlayableId(id);

  static double? _similarityOf(
    ServerWaveCandidate c,
    List<double> profile,
    String model,
    String version,
  ) {
    final a = c.analysis;
    if (a.embeddingModel != model ||
        a.embeddingVersion != version ||
        a.embedding.length != profile.length) {
      return null;
    }
    var dot = 0.0, na = 0.0, nb = 0.0;
    for (var i = 0; i < profile.length; i++) {
      dot += profile[i] * a.embedding[i];
      na += profile[i] * profile[i];
      nb += a.embedding[i] * a.embedding[i];
    }
    if (na == 0 || nb == 0) return null;
    return ((dot / (math.sqrt(na) * math.sqrt(nb))) + 1) / 2;
  }
}
