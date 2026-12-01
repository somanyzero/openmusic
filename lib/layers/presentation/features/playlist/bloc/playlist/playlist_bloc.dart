import 'dart:async';

import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/usecases/create_playlist_use_case.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';

part 'playlist_event.dart';
part 'playlist_state.dart';

class PlaylistBloc extends Bloc<PlaylistEvent, PlaylistState> {
  final CreatePlaylistUseCase createPlaylistUseCase;
  final Duration _throttleWindow;

  StreamSubscription<List<PlaylistSummary>>? _changesSubscription;
  Timer? _throttleTimer;
  List<PlaylistSummary>? _pendingSnapshot;

  PlaylistBloc({
    required this.createPlaylistUseCase,
    required Stream<List<PlaylistSummary>> playlistChangesStream,
    Duration throttleWindow = const Duration(milliseconds: 600),
  }) : _throttleWindow = throttleWindow,
       super(PlaylistLoading()) {
    on<PlaylistEvent>(_onEvent, transformer: _sequential());

    _changesSubscription = playlistChangesStream.listen(
      _onSnapshot,
      onError: (error, stackTrace) {
        AppLogger.warning(
          'Stream error: $error, stackTrace: $stackTrace',
          operation: 'playlists.watch',
        );
        if (!isClosed) add(_PlaylistStreamErrored(error, stackTrace));
      },
    );
  }

  void _onSnapshot(List<PlaylistSummary> playlists) {
    if (isClosed) return;
    if (_throttleTimer == null) {
      add(_PlaylistSnapshotReceived(playlists));
      _throttleTimer = Timer(_throttleWindow, _flushPendingSnapshot);
    } else {
      _pendingSnapshot = playlists;
    }
  }

  void _flushPendingSnapshot() {
    _throttleTimer = null;
    final pending = _pendingSnapshot;
    _pendingSnapshot = null;
    if (pending != null && !isClosed) {
      add(_PlaylistSnapshotReceived(pending));
      _throttleTimer = Timer(_throttleWindow, _flushPendingSnapshot);
    }
  }

  @override
  Future<void> close() async {
    _throttleTimer?.cancel();
    await _changesSubscription?.cancel();
    return super.close();
  }

  Future<void> _onEvent(
    PlaylistEvent event,
    Emitter<PlaylistState> emit,
  ) async {
    switch (event) {
      case _PlaylistSnapshotReceived():
        emit(PlaylistLoaded(event.playlists));
        return;
      case CreatePlaylistEvent():
        await _onCreate(event, emit);
        return;
      case _PlaylistStreamErrored():
        _emitFailure(event.error, event.stackTrace, emit);
        return;
    }
  }

  Future<void> _onCreate(
    CreatePlaylistEvent event,
    Emitter<PlaylistState> emit,
  ) async {
    final playlists = _currentPlaylists;
    emit(PlaylistLoaded(playlists, isMutating: true));
    try {
      await createPlaylistUseCase(event.playlist);
      emit(PlaylistLoaded(playlists, completedOperationId: event.playlist.id));
    } catch (e, stackTrace) {
      _emitOperationFailure(e, stackTrace, event.playlist.id, playlists, emit);
    }
  }

  List<PlaylistSummary> get _currentPlaylists => switch (state) {
    PlaylistLoaded(:final playlists) => playlists,
    _ => const [],
  };

  void _emitOperationFailure(
    Object error,
    StackTrace stackTrace,
    String operationId,
    List<PlaylistSummary> playlists,
    Emitter<PlaylistState> emit,
  ) {
    emit(
      PlaylistLoaded(
        playlists,
        failedOperationId: operationId,
        error: UiError.fromException(
          error,
          stackTrace,
          operation: 'playlists.create',
          occurrenceId: operationId,
        ),
      ),
    );
  }

  void _emitFailure(
    Object error,
    StackTrace stackTrace,
    Emitter<PlaylistState> emit,
  ) {
    final uiError = UiError.fromException(
      error,
      stackTrace,
      operation: 'playlists.watch',
    );
    final playlists = _currentPlaylists;
    if (state is PlaylistLoaded) {
      emit(PlaylistLoaded(playlists, error: uiError));
    } else {
      emit(PlaylistError(uiError));
    }
  }
}

EventTransformer<E> _sequential<E>() =>
    (events, mapper) => events.asyncExpand(mapper);
