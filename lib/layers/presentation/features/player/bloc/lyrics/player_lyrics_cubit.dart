import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/layers/domain/entities/lyrics_resolution_state.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_lyrics.dart';
import 'package:owlsonic/layers/domain/repositories/track_lyrics_repository.dart';
import 'package:owlsonic/layers/domain/services/synced_lyrics_timeline.dart';

enum PlayerLyricsStatus {
  idle,
  loading,
  ready,
  instrumental,
  notFound,
  unavailableForSource,
  failed,
}

class PlayerLyricsState extends Equatable {
  const PlayerLyricsState({
    this.trackId,
    this.status = PlayerLyricsStatus.idle,
    this.lyrics,
    this.timeline,
    this.plainLines = const [],
  });

  final String? trackId;
  final PlayerLyricsStatus status;
  final TrackLyrics? lyrics;
  final SyncedLyricsTimeline? timeline;
  final List<String> plainLines;

  bool get isSynced => timeline != null && timeline!.isNotEmpty;

  @override
  List<Object?> get props => [trackId, status, lyrics, timeline, plainLines];
}

class PlayerLyricsCubit extends Cubit<PlayerLyricsState> {
  PlayerLyricsCubit({
    required TrackLyricsRepository repository,
    Future<LyricsResolutionState> Function(String trackId)? resolveTrack,
    Future<LyricsResolutionState> Function(String trackId, {bool force})?
    resolveTrackWithForce,
    Future<TrackLyrics?> Function(Track track, {bool force})?
    resolveTransientTrack,
  }) : _repository = repository,
       _resolveTrack = resolveTrack,
       _resolveTrackWithForce = resolveTrackWithForce,
       _resolveTransientTrack = resolveTransientTrack,
       super(const PlayerLyricsState());

  final TrackLyricsRepository _repository;
  final Future<LyricsResolutionState> Function(String trackId)? _resolveTrack;
  final Future<LyricsResolutionState> Function(String trackId, {bool force})?
  _resolveTrackWithForce;
  final Future<TrackLyrics?> Function(Track track, {bool force})?
  _resolveTransientTrack;
  String? _activeTrackId;
  int _generation = 0;

  Future<void> loadForTrack(Track? track, {bool forceRetry = false}) async {
    if (track == null) {
      _activeTrackId = null;
      _generation++;
      if (!isClosed) emit(const PlayerLyricsState());
      return;
    }
    if (!forceRetry &&
        _activeTrackId == track.id &&
        state.status != PlayerLyricsStatus.idle) {
      return;
    }
    _activeTrackId = track.id;
    final generation = ++_generation;

    if (isVirtualPlayableId(track.id)) {
      if (_resolveTransientTrack == null) {
        if (!isClosed) {
          emit(
            PlayerLyricsState(
              trackId: track.id,
              status: PlayerLyricsStatus.unavailableForSource,
            ),
          );
        }
        return;
      }
      emit(
        PlayerLyricsState(
          trackId: track.id,
          status: PlayerLyricsStatus.loading,
        ),
      );
      try {
        final transient = await _resolveTransientTrack(
          track,
          force: forceRetry,
        );
        if (isClosed || generation != _generation) return;
        if (transient != null) {
          _emitFound(track.id, transient);
        } else {
          emit(
            PlayerLyricsState(
              trackId: track.id,
              status: PlayerLyricsStatus.notFound,
            ),
          );
        }
      } on Object {
        if (isClosed || generation != _generation) return;
        emit(
          PlayerLyricsState(
            trackId: track.id,
            status: PlayerLyricsStatus.failed,
          ),
        );
      }
      return;
    }

    try {
      final cached = await _repository.getForTrack(track.id);
      if (isClosed || generation != _generation) return;
      if (cached != null) {
        _emitFound(track.id, cached);
        return;
      }

      final resolution = await _repository.getResolutionState(track.id);
      if (isClosed || generation != _generation) return;

      final canResolve =
          _resolveTrackWithForce != null || _resolveTrack != null;
      final shouldResolveNow =
          canResolve &&
          (forceRetry ||
              resolution == null ||
              resolution.status == LyricsResolutionStatus.unknown ||
              resolution.status == LyricsResolutionStatus.searching ||
              resolution.metadataRevision != track.metadataRevision);

      if (shouldResolveNow) {
        emit(
          PlayerLyricsState(
            trackId: track.id,
            status: PlayerLyricsStatus.loading,
          ),
        );
        final resolved = _resolveTrackWithForce != null
            ? await _resolveTrackWithForce(track.id, force: forceRetry)
            : await _resolveTrack!(track.id);
        if (isClosed || generation != _generation) return;
        if (resolved.status == LyricsResolutionStatus.found ||
            resolved.status == LyricsResolutionStatus.instrumental) {
          final fresh = await _repository.getForTrack(track.id);
          if (isClosed || generation != _generation) return;
          if (fresh != null) {
            _emitFound(track.id, fresh);
            return;
          }
          if (resolved.status == LyricsResolutionStatus.instrumental) {
            emit(
              PlayerLyricsState(
                trackId: track.id,
                status: PlayerLyricsStatus.instrumental,
              ),
            );
            return;
          }
        }
        _emitFromResolution(track.id, resolved.status);
        return;
      }

      _emitFromResolution(
        track.id,
        resolution?.status ?? LyricsResolutionStatus.notFound,
      );
    } on Object {
      if (isClosed || generation != _generation) return;
      emit(
        PlayerLyricsState(trackId: track.id, status: PlayerLyricsStatus.failed),
      );
    }
  }

  void _emitFound(String trackId, TrackLyrics found) {
    if (found.isInstrumental) {
      emit(
        PlayerLyricsState(
          trackId: trackId,
          status: PlayerLyricsStatus.instrumental,
          lyrics: found,
        ),
      );
      return;
    }
    final timeline = SyncedLyricsTimeline.tryParse(found.syncedText);
    final plainLines = found.plainText
        .replaceAll('\r\n', '\n')
        .split('\n')
        .map((line) => line.trim())
        .toList(growable: false);
    emit(
      PlayerLyricsState(
        trackId: trackId,
        status: PlayerLyricsStatus.ready,
        lyrics: found,
        timeline: timeline,
        plainLines: plainLines,
      ),
    );
  }

  void _emitFromResolution(String trackId, LyricsResolutionStatus status) {
    final mapped = switch (status) {
      LyricsResolutionStatus.instrumental => PlayerLyricsStatus.instrumental,
      LyricsResolutionStatus.failed => PlayerLyricsStatus.failed,
      LyricsResolutionStatus.searching => PlayerLyricsStatus.loading,
      _ => PlayerLyricsStatus.notFound,
    };
    emit(PlayerLyricsState(trackId: trackId, status: mapped));
  }
}
