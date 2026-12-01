import 'dart:async';

import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/repositories/track_preference_repository.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/remove_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/search_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/update_track_use_case.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';

part 'track_event.dart';
part 'track_state.dart';

class TrackBloc extends Bloc<TrackEvent, TrackState> {
  final GetTracksUseCase getTracksUseCase;
  final AddTrackUseCase addTrackUseCase;
  final SearchUseCase searchUseCase;
  final RemoveTrackUseCase removeTrackUseCase;
  final UpdateTrackUseCase updateTrackUseCase;
  final TrackPreferenceRepository? preferenceRepository;
  StreamSubscription<void>? _trackChangesSubscription;
  Timer? _changesDebounce;
  int _loadGeneration = 0;

  TrackBloc({
    required this.getTracksUseCase,
    required this.addTrackUseCase,
    required this.searchUseCase,
    required this.removeTrackUseCase,
    required this.updateTrackUseCase,
    required Stream<void> trackChangesStream,
    this.preferenceRepository,
  }) : super(TrackInitial()) {
    on<LoadTracksEvent>(_onLoadTracks);
    on<RemoveTrackEvent>(_onRemoveTrack);
    on<UpdateTrackEvent>(_onUpdateTrack);
    on<SetTrackLikeLevelEvent>(_onSetLikeLevel);
    on<_TrackStreamErrored>((e, emit) {
      emit(
        TrackError(
          UiError.fromException(
            e.error,
            e.stackTrace,
            operation: 'tracks.watch',
          ),
        ),
      );
    });

    _trackChangesSubscription = trackChangesStream.listen(
      (e) {
        if (isClosed) return;
        _changesDebounce?.cancel();
        _changesDebounce = Timer(const Duration(milliseconds: 750), () {
          if (!isClosed) add(LoadTracksEvent());
        });
      },
      onError: (error, stackTrace) {
        AppLogger.log(
          '[TrackBloc] Stream error: $error, stackTrace: $stackTrace',
        );
        if (!isClosed) add(_TrackStreamErrored(error, stackTrace));
      },
    );
  }

  @override
  Future<void> close() async {
    _changesDebounce?.cancel();
    await _trackChangesSubscription?.cancel();
    return super.close();
  }

  Future<void> _onLoadTracks(
    LoadTracksEvent event,
    Emitter<TrackState> emit,
  ) async {
    final generation = ++_loadGeneration;
    final stopwatch = Stopwatch()..start();
    final previous = state;
    if (previous is! TrackLoaded) emit(TrackLoading());

    try {
      final tracks = await getTracksUseCase();
      if (generation != _loadGeneration) return;

      emit(TrackLoaded(tracks));
    } catch (e, stackTrace) {
      if (generation != _loadGeneration) return;
      if (previous is TrackLoaded) {
        AppLogger.log(
          '[TrackBloc] Refresh failed: $e, stackTrace: $stackTrace',
        );
        return;
      }
      emit(
        TrackError(
          UiError.fromException(e, stackTrace, operation: 'tracks.load'),
        ),
      );
    } finally {
      stopwatch.stop();
      unawaited(
        AppLogger.info(
          'Track library load: ${stopwatch.elapsedMilliseconds} ms',
          operation: 'startup.tracks',
        ),
      );
    }
  }

  Future<void> _onRemoveTrack(
    RemoveTrackEvent event,
    Emitter<TrackState> emit,
  ) async {
    final current = state;
    if (current is TrackLoaded) {
      emit(
        TrackLoaded(
          current.tracks.where((t) => t.id != event.trackId).toList(),
        ),
      );
    }
    try {
      await removeTrackUseCase(event.trackId);
      _completeRemoveTrack(event);
    } catch (e, stackTrace) {
      await AppLogger.log(
        '[TrackBloc] Remove failed for ${event.trackId}: '
        '$e, stackTrace: $stackTrace',
      );
      if (current is TrackLoaded) {
        emit(current);
      } else {
        emit(
          TrackError(
            UiError.fromException(e, stackTrace, operation: 'tracks.remove'),
          ),
        );
      }
      _completeRemoveTrack(event, error: e, stackTrace: stackTrace);
    }
  }

  void _completeRemoveTrack(
    RemoveTrackEvent event, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    final completer = event.completer;
    if (completer == null || completer.isCompleted) return;
    if (error == null) {
      completer.complete();
    } else {
      completer.completeError(error, stackTrace);
    }
  }

  Future<void> _onUpdateTrack(
    UpdateTrackEvent event,
    Emitter<TrackState> emit,
  ) async {
    final current = state;
    try {
      await updateTrackUseCase(event.track);
    } catch (e, stackTrace) {
      await AppLogger.log(
        '[TrackBloc] Update failed for ${event.track.id}: '
        '$e, stackTrace: $stackTrace',
      );
      if (current is! TrackLoaded) {
        emit(
          TrackError(
            UiError.fromException(e, stackTrace, operation: 'tracks.update'),
          ),
        );
      }
    }
  }

  Future<void> _onSetLikeLevel(
    SetTrackLikeLevelEvent event,
    Emitter<TrackState> emit,
  ) async {
    final repo = preferenceRepository;
    if (repo == null) return;
    final previous = state;
    if (previous is TrackLoaded) {
      emit(
        TrackLoaded(
          previous.tracks
              .map(
                (t) => t.id == event.trackId
                    ? t.copyWith(likeLevel: event.level)
                    : t,
              )
              .toList(growable: false),
        ),
      );
    }
    try {
      await repo.setLikeLevel(event.trackId, event.level);
    } catch (e, stackTrace) {
      await AppLogger.log(
        '[TrackBloc] Set like level failed for ${event.trackId}: '
        '$e, stackTrace: $stackTrace',
      );
      if (previous is TrackLoaded) {
        emit(previous);
      }
    }
  }
}
