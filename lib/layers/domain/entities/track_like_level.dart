/// Multi-level track preference:
/// - [none] (0): unrated
/// - [liked] (1): standard like (❤️)
/// - [onRepeat] (2): heavy rotation / top track (🔥)
/// - [masterpiece] (3): all-time favorite (💎), immune to smart playlist cleanup
enum TrackLikeLevel {
  none(0),
  liked(1),
  onRepeat(2),
  masterpiece(3);

  const TrackLikeLevel(this.value);

  final int value;

  bool get isLiked => this != none;

  /// Masterpieces are never suggested as "forgotten" or "vibe mismatch"
  /// in smart playlist cleanup.
  bool get protectsFromSmartCleanup => this == masterpiece;

  /// Additive ranking boost applied in Wave recommendation engines.
  /// Kept subtle so audio/mood vibe relevance stays primary and likes act as
  /// tie-breakers among similar tracks.
  double get waveScoreBoost => switch (this) {
    TrackLikeLevel.none => 0.0,
    TrackLikeLevel.liked => 0.015,
    TrackLikeLevel.onRepeat => 0.03,
    TrackLikeLevel.masterpiece => 0.05,
  };

  static TrackLikeLevel fromValue(int? raw) {
    return switch (raw) {
      1 => TrackLikeLevel.liked,
      2 => TrackLikeLevel.onRepeat,
      3 => TrackLikeLevel.masterpiece,
      _ => TrackLikeLevel.none,
    };
  }
}
