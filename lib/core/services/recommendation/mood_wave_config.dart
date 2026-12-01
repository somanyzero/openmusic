import '../../../layers/domain/entities/wave_session.dart';

class MoodWaveConfig {
  const MoodWaveConfig({
    this.batchSize = 5,
    this.remainingQueueThreshold = 3,
    this.recentContextSize = 3,
    this.radiusExpansionStep = 0.15,
    this.maxRadiusExpansion = 0.75,
    this.moodWeight = 0.50,
    this.globalWeight = 0.30,
    this.temporalWeight = 0.20,
    this.stayUserTargetWeight = 0.85,
    this.exploreUserTargetWeight = 0.65,
    this.exploreRadiusMultiplier = 1.25,
    this.liftValenceStep = 0.08,
    this.liftArousalStep = 0.03,
    this.calmValenceStep = 0,
    this.calmArousalStep = 0.08,
    this.moodNormalizationDistance = 2.8284271247461903,
    this.stayMoodSigma = 0.14,
    this.shiftMoodSigma = 0.20,
    this.exploreMoodSigma = 0.30,
    this.staySeedProfileWeight = 0.65,
    this.shiftSeedProfileWeight = 0.50,
    this.exploreSeedProfileWeight = 0.30,
  }) : assert(batchSize > 0),
       assert(remainingQueueThreshold >= 0),
       assert(recentContextSize > 0),
       assert(radiusExpansionStep > 0),
       assert(maxRadiusExpansion >= 0),
       assert(moodWeight >= 0),
       assert(globalWeight >= 0),
       assert(temporalWeight >= 0),
       assert(moodWeight + globalWeight + temporalWeight > 0),
       assert(stayUserTargetWeight >= 0 && stayUserTargetWeight <= 1),
       assert(exploreUserTargetWeight >= 0 && exploreUserTargetWeight <= 1),
       assert(exploreRadiusMultiplier >= 1),
       assert(liftValenceStep >= 0),
       assert(liftArousalStep >= 0),
       assert(calmValenceStep >= 0),
       assert(calmArousalStep >= 0),
       assert(moodNormalizationDistance > 0),
       assert(stayMoodSigma > 0),
       assert(shiftMoodSigma > 0),
       assert(exploreMoodSigma > 0),
       assert(staySeedProfileWeight >= 0 && staySeedProfileWeight <= 1),
       assert(shiftSeedProfileWeight >= 0 && shiftSeedProfileWeight <= 1),
       assert(exploreSeedProfileWeight >= 0 && exploreSeedProfileWeight <= 1);

  static const algorithmVersion = 'mood_wave_v2';
  static const temporalAlgorithmVersion = 'temporal_dtw_v1';

  /// Default internal reach derived from [mode] when the user chooses only a
  /// mood point + style (no manual radius slider).
  static double radiusForMode(MoodWaveMode mode) => switch (mode) {
    MoodWaveMode.stay => 0.16,
    MoodWaveMode.lift => 0.22,
    MoodWaveMode.calm => 0.22,
    MoodWaveMode.explore => 0.30,
  };

  double baseSigmaForMode(MoodWaveMode mode) => switch (mode) {
    MoodWaveMode.stay => stayMoodSigma,
    MoodWaveMode.lift => shiftMoodSigma,
    MoodWaveMode.calm => shiftMoodSigma,
    MoodWaveMode.explore => exploreMoodSigma,
  };

  double seedProfileWeightForMode(MoodWaveMode mode) => switch (mode) {
    MoodWaveMode.stay => staySeedProfileWeight,
    MoodWaveMode.lift => shiftSeedProfileWeight,
    MoodWaveMode.calm => shiftSeedProfileWeight,
    MoodWaveMode.explore => exploreSeedProfileWeight,
  };

  final int batchSize;
  final int remainingQueueThreshold;
  final int recentContextSize;
  final double radiusExpansionStep;
  final double maxRadiusExpansion;
  final double moodWeight;
  final double globalWeight;
  final double temporalWeight;
  final double stayUserTargetWeight;
  final double exploreUserTargetWeight;
  final double exploreRadiusMultiplier;
  final double liftValenceStep;
  final double liftArousalStep;
  final double calmValenceStep;
  final double calmArousalStep;
  final double moodNormalizationDistance;
  final double stayMoodSigma;
  final double shiftMoodSigma;
  final double exploreMoodSigma;
  final double staySeedProfileWeight;
  final double shiftSeedProfileWeight;
  final double exploreSeedProfileWeight;
}
