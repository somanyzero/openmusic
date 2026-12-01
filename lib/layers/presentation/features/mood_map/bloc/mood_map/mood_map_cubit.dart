import 'dart:async';

import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';

import 'package:owlsonic/core/services/recommendation/mood_wave_config.dart';
import 'package:owlsonic/core/telemetry/analytics_tracker.dart';
import 'package:owlsonic/layers/domain/entities/mood_map.dart';
import 'package:owlsonic/layers/domain/entities/track_emotion_analysis.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/logic/mood_map_geometry.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';

part 'mood_map_state.dart';

class MoodMapCubit extends Cubit<MoodMapState> {
  MoodMapCubit({
    required MoodMapRepository repository,
    required AnalyticsTracker analytics,
  }) : _repository = repository,
       super(const MoodMapState());

  final MoodMapRepository _repository;
  StreamSubscription<void>? _changes;
  Timer? _reloadDebounce;

  Future<void> initialize() async {
    if (_changes != null) return;

    _changes = _repository.watchChanges().listen(
      (_) {
        if (isClosed) return;
        _reloadDebounce?.cancel();
        _reloadDebounce = Timer(const Duration(milliseconds: 350), () {
          if (!isClosed) unawaited(_load());
        });
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!isClosed) {
          emit(
            state.copyWith(
              error: UiError.fromException(
                error,
                stackTrace,
                operation: 'mood_map.watch',
              ),
            ),
          );
        }
      },
    );
    await _load(showLoading: true);
  }

  /// Retry after a failed load.
  Future<void> reload() => _load(showLoading: true);

  Future<void> _load({bool showLoading = false}) async {
    if (isClosed) return;
    if (showLoading) emit(state.copyWith(status: MoodMapStatus.loading));
    try {
      final tracks = await _repository.loadTracks();
      if (isClosed) return;
      emit(
        state.copyWith(
          status: MoodMapStatus.ready,
          tracks: tracks,
          error: null,
        ),
      );
    } catch (error, stackTrace) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: MoodMapStatus.failure,
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'mood_map.load',
          ),
        ),
      );
    }
  }

  void selectTrack(String? trackId) {
    if (!isClosed) emit(state.copyWith(selectedTrackId: trackId));
  }

  void setTarget(double valence, double arousal) {
    if (isClosed) return;
    emit(
      state.copyWith(
        targetValence: valence.clamp(-1.0, 1.0),
        targetArousal: arousal.clamp(-1.0, 1.0),
      ),
    );
  }

  void clearTarget() {
    if (!isClosed) {
      emit(state.copyWith(targetValence: null, targetArousal: null));
    }
  }

  void setMode(MoodWaveMode mode) {
    if (!isClosed) {
      emit(
        state.copyWith(
          mode: mode,
          radius: MoodWaveConfig.radiusForMode(mode),
        ),
      );
    }
  }

  void setRadius(double radius) {
    if (!isClosed) emit(state.copyWith(radius: radius.clamp(0.05, 2.0)));
  }

  void previewPersonalPosition(String trackId, double valence, double arousal) {
    if (isClosed) return;
    final now = DateTime.now();
    emit(
      state.copyWith(
        selectedTrackId: trackId,
        tracks: state.tracks
            .map(
              (entry) => entry.track.id == trackId
                  ? entry.copyWith(
                      personalAdjustment: PersonalMoodAdjustment(
                        trackId: trackId,
                        valence: valence.clamp(-1.0, 1.0),
                        arousal: arousal.clamp(-1.0, 1.0),
                        updatedAt: now,
                      ),
                    )
                  : entry,
            )
            .toList(growable: false),
      ),
    );
  }

  Future<void> savePersonalPosition(
    String trackId,
    double valence,
    double arousal,
  ) async {
    final beforeSave = state.tracks;
    previewPersonalPosition(trackId, valence, arousal);
    final adjustment = state.tracks
        .where((entry) => entry.track.id == trackId)
        .firstOrNull
        ?.personalAdjustment;
    if (adjustment == null) return;
    try {
      await _repository.savePersonalPosition(adjustment);
    } catch (error, stackTrace) {
      if (isClosed) return;
      List<MoodMapTrack> reverted = beforeSave;
      try {
        reverted = await _repository.loadTracks();
      } catch (_) {}
      if (isClosed) return;
      emit(
        state.copyWith(
          tracks: reverted,
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'mood_map.save_position',
          ),
        ),
      );
    }
  }

  Future<void> resetPersonalPosition(String trackId) async {
    try {
      await _repository.resetPersonalPosition(trackId);
    } catch (error, stackTrace) {
      if (isClosed) return;
      emit(
        state.copyWith(
          error: UiError.fromException(
            error,
            stackTrace,
            operation: 'mood_map.reset_position',
          ),
        ),
      );
      return;
    }
    if (isClosed) return;
    emit(
      state.copyWith(
        tracks: state.tracks
            .map(
              (entry) => entry.track.id == trackId
                  ? MoodMapTrack(
                      track: entry.track,
                      modelAnalysis: entry.modelAnalysis,
                    )
                  : entry,
            )
            .toList(growable: false),
      ),
    );
  }

  @override
  Future<void> close() async {
    _reloadDebounce?.cancel();
    await _changes?.cancel();
    return super.close();
  }
}
