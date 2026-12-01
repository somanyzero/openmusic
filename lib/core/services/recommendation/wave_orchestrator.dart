import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'mood_wave_engine.dart';
import 'unsaved_wave_source.dart';
import 'wave_mix.dart';
import 'wave_recommendation_engine.dart';

/// Builds a Wave batch before anything reaches the player queue:
///
/// saved candidates (the existing engines) + unsaved candidates
/// ([UnsavedWaveSource]) -> [mixWave] -> one [WaveRecommendationBatch] of
/// ready-to-queue tracks. The player only ever sees the finished batch, so
/// unsaved music is never inserted by touching player state.
///
/// Without an unsaved source (or with it unavailable) the batch is exactly
/// what the saved engines produce.
class WaveOrchestrator {
  final WaveRecommendationEngine? waveRecommendationEngine;
  final MoodWaveEngine? moodWaveEngine;
  final UnsavedWaveSource? unsavedSource;
  final WaveMixMode Function()? mixMode;

  /// Songs the user asked never to get in a Wave (see WaveFeedbackStore).
  final Set<String> Function()? blockedIds;

  const WaveOrchestrator({
    this.waveRecommendationEngine,
    this.moodWaveEngine,
    this.unsavedSource,
    this.mixMode,
    this.blockedIds,
  });

  /// Tracks per batch; also the size of a mixed batch.
  int get batchSize =>
      waveRecommendationEngine?.continuationConfig.batchSize ??
      moodWaveEngine?.config.batchSize ??
      5;

  bool get _mixesUnsaved => unsavedSource?.isAvailable ?? false;

  WaveMixMode get _mode => _mixesUnsaved
      ? (mixMode?.call() ?? WaveMixMode.balanced)
      : WaveMixMode.myLibrary;

  WaveMixMode get activeMixMode => _mode;

  bool canGenerate(WaveSession session) =>
      waveRecommendationEngine != null ||
      (moodWaveEngine != null && session.source is MoodWaveSource) ||
      (_mode == WaveMixMode.discover && _mixesUnsaved);

  int get remainingQueueThreshold =>
      waveRecommendationEngine?.continuationConfig.remainingQueueThreshold ??
      moodWaveEngine?.config.remainingQueueThreshold ??
      3;

  int get recentContextSize =>
      waveRecommendationEngine?.continuationConfig.recentContextSize ??
      moodWaveEngine?.config.recentContextSize ??
      3;

  int get recentCooldownSize =>
      waveRecommendationEngine?.continuationConfig.recentCooldownSize ??
      recentContextSize;

  List<int> get cooldownRelaxationSteps =>
      waveRecommendationEngine?.continuationConfig.cooldownRelaxationSteps ??
      const [0];

  Future<WaveRecommendationBatch?> generateWave(
    WaveSession session, {
    required String? currentTrackId,
    Set<String> queuedTrackIds = const {},
  }) async {
    final stopwatch = Stopwatch()..start();
    final blocked = blockedIds?.call();
    if (blocked != null && blocked.isNotEmpty) {
      queuedTrackIds = {...queuedTrackIds, ...blocked};
    }
    final mode = _mode;
    if (mode == WaveMixMode.myLibrary) {
      final result = await _generateSaved(
        session,
        currentTrackId: currentTrackId,
        queuedTrackIds: queuedTrackIds,
      );
      stopwatch.stop();
      AppLogger.event(
        'wave.batch_generated',
        message:
            'Wave batch (${mode.name}): ${result?.candidates.length ?? 0} saved tracks',
        durationMs: stopwatch.elapsedMilliseconds,
        fields: {
          'mix_mode': mode.name,
          'saved_count': result?.candidates.length ?? 0,
          'fresh_count': 0,
        },
      );
      return result;
    }
    final exclude = <String>{
      ...session.recentTrackIds,
      ...session.cycleTrackIds,
      ...queuedTrackIds,
      ?currentTrackId,
    };
    if (mode == WaveMixMode.discover) {
      // Only unsaved music; an empty answer is an empty batch, never a quiet
      // fall-back to saved tracks.
      final fresh = await _fresh(session, exclude, allowFallbackOnError: false);
      stopwatch.stop();
      AppLogger.event(
        'wave.batch_generated',
        message: 'Wave batch (${mode.name}): ${fresh.length} fresh tracks',
        durationMs: stopwatch.elapsedMilliseconds,
        fields: {
          'mix_mode': mode.name,
          'saved_count': 0,
          'fresh_count': fresh.length,
        },
      );
      return WaveRecommendationBatch(
        candidates: fresh,
        session: session.withGeneratedTracks(fresh.map((c) => c.track.id)),
      );
    }
    final savedFuture = _generateSaved(
      session,
      currentTrackId: currentTrackId,
      queuedTrackIds: queuedTrackIds,
    );
    final freshFuture = _fresh(session, exclude, allowFallbackOnError: true);
    final saved = await savedFuture;
    final fresh = await freshFuture;
    final savedCandidates = saved?.candidates ?? const <WaveCandidate>[];
    stopwatch.stop();
    AppLogger.event(
      'wave.batch_generated',
      message:
          'Wave batch (${mode.name}): ${savedCandidates.length} saved, ${fresh.length} fresh',
      durationMs: stopwatch.elapsedMilliseconds,
      fields: {
        'mix_mode': mode.name,
        'saved_count': savedCandidates.length,
        'fresh_count': fresh.length,
      },
    );
    if (fresh.isEmpty) return saved;
    final mix = mixWave<WaveCandidate>(
      mode: WaveMixMode.balanced,
      saved: savedCandidates,
      fresh: fresh,
      count: batchSize,
    );
    final keptSaved = {
      for (final c in mix.items)
        if (savedCandidates.contains(c)) c.track.id,
    };
    final dropped = {
      for (final c in savedCandidates)
        if (!keptSaved.contains(c.track.id)) c.track.id,
    };
    // Saved tracks the mix left out were not offered: they stay eligible.
    final base = saved?.session ?? session;
    final next = base
        .copyWith(cycleTrackIds: base.cycleTrackIds.difference(dropped))
        .withGeneratedTracks(
          mix.items
              .map((c) => c.track.id)
              .where((id) => !keptSaved.contains(id)),
        );
    return WaveRecommendationBatch(candidates: mix.items, session: next);
  }

  Future<List<WaveCandidate>> _fresh(
    WaveSession session,
    Set<String> exclude, {
    required bool allowFallbackOnError,
  }) async {
    try {
      final found = await unsavedSource!.take(
        batchSize,
        session: session,
        exclude: exclude,
      );
      return [
        for (final c in found)
          WaveCandidate(
            track: c.track,
            finalScore: c.similarity ?? 0,
            globalSimilarity: c.similarity,
            availableWeight: c.similarity == null ? 0 : 1,
          ),
      ];
    } catch (error, stackTrace) {
      await AppLogger.warning(
        'Fresh Wave candidates failed: $error',
        operation: 'wave.fresh_failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (allowFallbackOnError) return const <WaveCandidate>[];
      rethrow;
    }
  }

  Future<WaveRecommendationBatch?> _generateSaved(
    WaveSession session, {
    required String? currentTrackId,
    Set<String> queuedTrackIds = const {},
  }) async {
    final engine = waveRecommendationEngine;
    if (engine != null) {
      return engine.generate(
        session: session,
        currentTrackId: currentTrackId,
        queuedTrackIds: queuedTrackIds,
      );
    }
    if (session.source is MoodWaveSource) {
      return moodWaveEngine?.generate(
        session: session,
        currentTrackId: currentTrackId,
        queuedTrackIds: queuedTrackIds,
      );
    }
    return null;
  }

  Future<WaveRecommendationBatch?> generateWaveWithFallback(
    WaveSession session, {
    required String? currentTrackId,
    required Set<String> futureQueueTrackIds,
    required bool excludeFutureQueue,
  }) async {
    final fullRecent = session.recentTrackIds;
    final attempts = <WaveSession>[session];
    final newCycle = session.beginNewCycle();
    if (session.cycleTrackIds.isNotEmpty) attempts.add(newCycle);
    for (final limit in cooldownRelaxationSteps) {
      final relaxed = limit <= 0
          ? const <String>[]
          : fullRecent.length <= limit
          ? fullRecent
          : fullRecent.sublist(fullRecent.length - limit);
      final previousRecent = attempts.last.recentTrackIds;
      if (previousRecent.length == relaxed.length &&
          previousRecent.every(relaxed.contains)) {
        continue;
      }
      attempts.add(newCycle.copyWith(recentTrackIds: relaxed));
    }
    WaveRecommendationBatch? lastBatch;
    for (final attempt in attempts) {
      final batch = await generateWave(
        attempt,
        currentTrackId: currentTrackId,
        queuedTrackIds: excludeFutureQueue ? futureQueueTrackIds : const {},
      );
      if (batch == null) continue;
      lastBatch = batch;
      if (!batch.isEmpty) {
        return WaveRecommendationBatch(
          candidates: batch.candidates,
          session: batch.session.copyWith(
            recentTrackIds: fullRecent,
            profileTrackIds: session.profileTrackIds,
          ),
        );
      }
    }
    return lastBatch == null
        ? null
        : WaveRecommendationBatch(
            candidates: const [],
            session: lastBatch.session.copyWith(
              recentTrackIds: fullRecent,
              profileTrackIds: session.profileTrackIds,
            ),
          );
  }
}
