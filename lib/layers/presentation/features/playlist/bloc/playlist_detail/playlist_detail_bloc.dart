import 'dart:async';

import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/domain/entities/playlist.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_to_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/delete_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/get_playlist_with_tracks_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/update_playlist_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/watch_playlist_use_case.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';

part 'playlist_detail_event.dart';
part 'playlist_detail_state.dart';

class PlaylistDetailBloc
    extends Bloc<PlaylistDetailEvent, PlaylistDetailState> {
  PlaylistDetailBloc({
    required GetPlaylistWithTracksUseCase getPlaylistWithTracks,
    required UpdatePlaylistUseCase updatePlaylist,
    required DeletePlaylistUseCase deletePlaylist,
    required AddTrackToPlaylistUseCase addTrack,
    required WatchPlaylistUseCase watchPlaylist,
    required Stream<void> trackChanges,
  }) : _getPlaylistWithTracks = getPlaylistWithTracks,
       _updatePlaylist = updatePlaylist,
       _deletePlaylist = deletePlaylist,
       _addTrack = addTrack,
       _watchPlaylist = watchPlaylist,
       _trackChanges = trackChanges,
       super(PlaylistDetailInitial()) {
    on<PlaylistDetailEvent>(_onEvent, transformer: _sequential());
  }

  final GetPlaylistWithTracksUseCase _getPlaylistWithTracks;
  final UpdatePlaylistUseCase _updatePlaylist;
  final DeletePlaylistUseCase _deletePlaylist;
  final AddTrackToPlaylistUseCase _addTrack;
  final WatchPlaylistUseCase _watchPlaylist;
  final Stream<void> _trackChanges;

  StreamSubscription<Playlist?>? _playlistSubscription;
  StreamSubscription<void>? _trackSubscription;
  bool _hasLoaded = false;

  @override
  Future<void> close() async {
    await _playlistSubscription?.cancel();
    await _trackSubscription?.cancel();
    return super.close();
  }

  Future<void> _onEvent(
    PlaylistDetailEvent event,
    Emitter<PlaylistDetailState> emit,
  ) async {
    if (event is PlaylistDetailLoad) {
      await _onLoad(event, emit);
    } else if (event is PlaylistDetailAddTrack) {
      await _onAddTrack(event, emit);
    } else if (event is PlaylistDetailRemoveTrack) {
      await _onRemoveTrack(event, emit);
    } else if (event is PlaylistDetailReorder) {
      await _onReorder(event, emit);
    } else if (event is PlaylistDetailRename) {
      await _onRename(event, emit);
    } else if (event is PlaylistDetailDelete) {
      await _onDelete(emit);
    } else if (event is _PlaylistDetailSnapshotReceived) {
      await _onSnapshot(event, emit);
    } else if (event is _PlaylistTrackDataChanged) {
      await _refreshTracks(emit);
    } else if (event is _PlaylistDetailStreamErrored) {
      _emitFailure(event.error, event.stackTrace, emit);
    }
  }

  Future<void> _onLoad(
    PlaylistDetailLoad event,
    Emitter<PlaylistDetailState> emit,
  ) async {
    emit(PlaylistDetailLoading());
    _hasLoaded = false;
    await _playlistSubscription?.cancel();
    await _trackSubscription?.cancel();
    _playlistSubscription = _watchPlaylist(event.playlistId).listen(
      (playlist) {
        if (!isClosed) add(_PlaylistDetailSnapshotReceived(playlist));
      },
      onError: (error, stackTrace) {
        if (!isClosed) add(_PlaylistDetailStreamErrored(error, stackTrace));
      },
    );
    _trackSubscription = _trackChanges.listen(
      (_) {
        if (!isClosed) add(const _PlaylistTrackDataChanged());
      },
      onError: (error, stackTrace) {
        if (!isClosed) add(_PlaylistDetailStreamErrored(error, stackTrace));
      },
    );
  }

  Future<void> _onSnapshot(
    _PlaylistDetailSnapshotReceived event,
    Emitter<PlaylistDetailState> emit,
  ) async {
    final playlist = event.playlist;
    if (playlist == null) {
      if (_hasLoaded) {
        emit(PlaylistDetailDeleted());
      } else {
        emit(
          PlaylistDetailError(
            UiError.fromException(
              const NotFoundFailure('playlist'),
              StackTrace.current,
              operation: 'playlist_detail.load',
            ),
          ),
        );
      }
      return;
    }

    try {
      final result = await _getPlaylistWithTracks.fromPlaylist(playlist);
      _hasLoaded = true;
      emit(
        PlaylistDetailLoaded(playlist: result.playlist, tracks: result.tracks),
      );
    } catch (error, stackTrace) {
      _emitFailure(error, stackTrace, emit);
    }
  }

  Future<void> _refreshTracks(Emitter<PlaylistDetailState> emit) async {
    final current = state;
    if (current is! PlaylistDetailLoaded) return;
    try {
      final result = await _getPlaylistWithTracks.fromPlaylist(
        current.playlist,
      );
      emit(
        PlaylistDetailLoaded(playlist: result.playlist, tracks: result.tracks),
      );
    } catch (error, stackTrace) {
      _emitFailure(error, stackTrace, emit);
    }
  }

  Future<void> _onAddTrack(
    PlaylistDetailAddTrack event,
    Emitter<PlaylistDetailState> emit,
  ) async {
    final current = state;
    if (current is! PlaylistDetailLoaded) return;
    if (current.playlist.trackIds.contains(event.track.id)) return;

    emit(
      PlaylistDetailLoaded(
        playlist: current.playlist,
        tracks: current.tracks,
        isMutating: true,
      ),
    );
    try {
      await _addTrack(playlistId: current.playlist.id, trackId: event.track.id);
      emit(
        PlaylistDetailLoaded(
          playlist: current.playlist.copyWith(
            trackIds: [...current.playlist.trackIds, event.track.id],
            revision: current.playlist.revision + 1,
          ),
          tracks: [...current.tracks, event.track],
        ),
      );
    } catch (error, stackTrace) {
      _emitLoadedFailure(current, error, stackTrace, emit);
    }
  }

  Future<void> _onRemoveTrack(
    PlaylistDetailRemoveTrack event,
    Emitter<PlaylistDetailState> emit,
  ) async {
    final current = state;
    if (current is! PlaylistDetailLoaded) return;

    final targetIndex = event.index;
    final hasDuplicate =
        current.tracks.where((t) => t.id == event.trackId).length > 1;
    final List<Track> tracks;
    final List<String> nextIds;
    if (targetIndex != null &&
        targetIndex >= 0 &&
        targetIndex < current.tracks.length &&
        current.tracks[targetIndex].id == event.trackId &&
        hasDuplicate) {
      tracks = List<Track>.of(current.tracks)..removeAt(targetIndex);
      nextIds = List<String>.of(current.playlist.trackIds);
      var seen = 0;
      final targetOccurrence = current.tracks
          .take(targetIndex + 1)
          .where((t) => t.id == event.trackId)
          .length;
      for (var i = 0; i < nextIds.length; i++) {
        if (nextIds[i] == event.trackId) {
          seen++;
          if (seen == targetOccurrence) {
            nextIds.removeAt(i);
            break;
          }
        }
      }
    } else {
      tracks = current.tracks
          .where((track) => track.id != event.trackId)
          .toList();
      nextIds = current.playlist.trackIds
          .where((id) => id != event.trackId)
          .toList();
    }

    final optimistic = current.playlist.copyWith(
      trackIds: nextIds,
      revision: current.playlist.revision + 1,
    );
    emit(PlaylistDetailLoaded(playlist: optimistic, tracks: tracks));
    try {
      await _updatePlaylist.removeTrack(current.playlist, event.trackId);
    } catch (error, stackTrace) {
      _emitLoadedFailure(current, error, stackTrace, emit);
    }
  }

  Future<void> _onReorder(
    PlaylistDetailReorder event,
    Emitter<PlaylistDetailState> emit,
  ) async {
    final current = state;
    if (current is! PlaylistDetailLoaded) return;

    var newIndex = event.newIndex;
    if (event.oldIndex < 0 ||
        event.oldIndex >= current.tracks.length ||
        newIndex < 0 ||
        newIndex >= current.tracks.length) {
      _emitLoadedFailure(
        current,
        RangeError('playlist reorder'),
        StackTrace.current,
        emit,
      );
      return;
    }

    final tracks = List<Track>.from(current.tracks);
    final ids = List<String>.from(current.playlist.trackIds);

    // Map visible `current.tracks` positions to their exact slots in
    // `current.playlist.trackIds` in case any trackIds are unresolved locally.
    final resolvedSlots = <int>[];
    var trackCursor = 0;
    for (
      var i = 0;
      i < ids.length && trackCursor < current.tracks.length;
      i++
    ) {
      if (ids[i] == current.tracks[trackCursor].id) {
        resolvedSlots.add(i);
        trackCursor++;
      }
    }

    final rawOld = resolvedSlots.length == current.tracks.length
        ? resolvedSlots[event.oldIndex]
        : event.oldIndex;
    final rawNew = resolvedSlots.length == current.tracks.length
        ? resolvedSlots[newIndex]
        : newIndex;

    tracks.insert(newIndex, tracks.removeAt(event.oldIndex));
    ids.insert(rawNew, ids.removeAt(rawOld));
    final optimistic = current.playlist.copyWith(
      trackIds: ids,
      revision: current.playlist.revision + 1,
    );
    emit(PlaylistDetailLoaded(playlist: optimistic, tracks: tracks));
    try {
      await _updatePlaylist.reorderTracks(current.playlist, rawOld, rawNew);
    } catch (error, stackTrace) {
      _emitLoadedFailure(current, error, stackTrace, emit);
    }
  }

  Future<void> _onRename(
    PlaylistDetailRename event,
    Emitter<PlaylistDetailState> emit,
  ) async {
    final current = state;
    if (current is! PlaylistDetailLoaded) return;

    final optimistic = current.playlist.copyWith(
      name: event.name,
      description: event.description,
      imageUrl: event.imageUrl,
      clearDescription: event.description == null,
      clearImageUrl: event.imageUrl == null,
      revision: current.playlist.revision + 1,
    );
    emit(PlaylistDetailLoaded(playlist: optimistic, tracks: current.tracks));
    try {
      await _updatePlaylist.updateMetadata(
        current.playlist,
        name: event.name,
        description: event.description,
        imageUrl: event.imageUrl,
        clearDescription: event.description == null,
        clearImageUrl: event.imageUrl == null,
      );
    } catch (error, stackTrace) {
      _emitLoadedFailure(current, error, stackTrace, emit);
    }
  }

  Future<void> _onDelete(Emitter<PlaylistDetailState> emit) async {
    final current = state;
    if (current is! PlaylistDetailLoaded) return;
    try {
      await _deletePlaylist(current.playlist.id);
      emit(PlaylistDetailDeleted());
    } catch (error, stackTrace) {
      _emitLoadedFailure(current, error, stackTrace, emit);
    }
  }

  void _emitLoadedFailure(
    PlaylistDetailLoaded previous,
    Object error,
    StackTrace stackTrace,
    Emitter<PlaylistDetailState> emit,
  ) {
    emit(
      PlaylistDetailLoaded(
        playlist: previous.playlist,
        tracks: previous.tracks,
        error: UiError.fromException(
          error,
          stackTrace,
          operation: 'playlist_detail.mutate',
        ),
      ),
    );
  }

  void _emitFailure(
    Object error,
    StackTrace stackTrace,
    Emitter<PlaylistDetailState> emit,
  ) {
    final current = state;
    if (current is PlaylistDetailLoaded) {
      _emitLoadedFailure(current, error, stackTrace, emit);
    } else {
      emit(
        PlaylistDetailError(
          UiError.fromException(
            error,
            stackTrace,
            operation: 'playlist_detail.load',
          ),
        ),
      );
    }
  }
}

EventTransformer<E> _sequential<E>() =>
    (events, mapper) => events.asyncExpand(mapper);
