import 'package:owlsonic/layers/domain/entities/track_like_level.dart';

/// Persists user preference ratings ([TrackLikeLevel]) for library tracks.
abstract interface class TrackPreferenceRepository {
  Future<void> setLikeLevel(String trackId, TrackLikeLevel level);
}
