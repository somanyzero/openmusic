import 'package:owlsonic/layers/domain/entities/track_preview.dart';

abstract class SearchSource {
  Future<List<TrackPreview>> searchExternal(String query, {int offset = 0});

  /// Returns fast SoundCloud full-stream matches immediately (~250ms) when
  /// available without blocking on slower YouTube search, while keeping the
  /// full combined search warm for fallback.
  Future<List<TrackPreview>> searchFastTrack(String query) =>
      searchExternal(query);
}
