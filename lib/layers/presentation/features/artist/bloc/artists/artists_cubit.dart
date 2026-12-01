import 'dart:async';

import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/usecases/watch_artist_summaries_use_case.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';

sealed class ArtistsState extends Equatable {
  const ArtistsState();

  @override
  List<Object?> get props => [];
}

final class ArtistsLoading extends ArtistsState {}

final class ArtistsLoaded extends ArtistsState {
  const ArtistsLoaded(this.artists);

  final List<ArtistSummary> artists;

  @override
  List<Object> get props => [artists];
}

final class ArtistsError extends ArtistsState {
  const ArtistsError(this.error);

  final UiError error;

  @override
  List<Object> get props => [error];
}

class ArtistsCubit extends Cubit<ArtistsState> {
  ArtistsCubit(
    WatchArtistSummariesUseCase watchArtists, {
    Duration throttleWindow = const Duration(milliseconds: 600),
  }) : _throttleWindow = throttleWindow,
       super(ArtistsLoading()) {
    _subscription = watchArtists().listen(
      _onArtists,
      onError: (Object error, StackTrace stackTrace) {
        if (isClosed) return;
        emit(
          ArtistsError(
            UiError.fromException(
              error,
              stackTrace,
              operation: 'artists.watch',
            ),
          ),
        );
      },
    );
  }

  final Duration _throttleWindow;
  StreamSubscription<List<ArtistSummary>>? _subscription;
  Timer? _throttleTimer;
  List<ArtistSummary>? _pending;

  void _onArtists(List<ArtistSummary> artists) {
    if (isClosed) return;
    if (_throttleTimer == null) {
      emit(ArtistsLoaded(artists));
      _throttleTimer = Timer(_throttleWindow, _flushPending);
    } else {
      _pending = artists;
    }
  }

  void _flushPending() {
    _throttleTimer = null;
    final pending = _pending;
    _pending = null;
    if (pending != null && !isClosed) {
      emit(ArtistsLoaded(pending));
      _throttleTimer = Timer(_throttleWindow, _flushPending);
    }
  }

  @override
  Future<void> close() async {
    _throttleTimer?.cancel();
    await _subscription?.cancel();
    return super.close();
  }
}
