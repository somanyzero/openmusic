import 'package:equatable/equatable.dart';
import 'package:uuid/uuid.dart';
import 'package:owlsonic/layers/domain/entities/queue_entry_provenance.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';
import 'package:owlsonic/layers/domain/services/wave_scope.dart';
import 'package:owlsonic/layers/domain/repositories/audio_player_port.dart';
import 'package:owlsonic/layers/domain/repositories/playback_session_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';

class RestoredPlaybackSession extends Equatable {
  const RestoredPlaybackSession({
    required this.tracks,
    required this.queueItemIds,
    required this.startIndex,
    required this.position,
    required this.shuffleEnabled,
    required this.loopMode,
    required this.queueProvenance,
    this.waveSession,
  });

  final List<Track> tracks;

  /// Slot id of each entry in [tracks].
  final List<String> queueItemIds;

  /// Origin of each entry in [tracks], parallel to it.
  final List<QueueEntryProvenance> queueProvenance;

  /// The Wave to resume, exactly as saved; null when none was active.
  final WaveSession? waveSession;
  final int startIndex;
  final Duration position;
  final bool shuffleEnabled;
  final PlaybackLoopMode loopMode;

  @override
  List<Object?> get props => [
    tracks,
    queueItemIds,
    queueProvenance,
    waveSession,
    startIndex,
    position,
    shuffleEnabled,
    loopMode,
  ];
}

class RestorePlaybackSessionUseCase {
  const RestorePlaybackSessionUseCase({
    required this.sessions,
    required this.tracks,
    this.newQueueItemId = _mintQueueItemId,
    this.waveScope,
    this.sharedTracks,
  });

  /// Rebuilds the player items of provider songs saved in the queue (they have
  /// no Track row). A slot whose display data is gone is dropped like any
  /// other track that no longer exists.
  final Future<Map<String, Track>> Function(List<String> ids)? sharedTracks;

  final PlaybackSessionRepository sessions;
  final TrackRepository tracks;

  /// Fences the clean-up write below: if the account context ends while this
  /// runs, that write keeps the queue but not the Wave it read.
  final WaveScope? waveScope;

  /// Only used for a session saved without slot ids; ids that were saved are
  /// always reused. The ids made here are written back, so they are made once.
  final String Function() newQueueItemId;

  static String _mintQueueItemId() => const Uuid().v7();

  Future<RestoredPlaybackSession?> call() async {
    final generation = waveScope?.generation;
    final snapshot = await sessions.load();
    if (snapshot == null) return null;
    final storedTracks = await tracks.getTracksByIds(snapshot.queueTrackIds);
    final byId = {for (final track in storedTracks) track.id: track};
    final lookup = sharedTracks;
    if (lookup != null) byId.addAll(await lookup(snapshot.queueTrackIds));
    final slotIds = snapshot.queueItemIds;
    final available =
        <
          ({
            int originalPosition,
            String queueItemId,
            QueueEntryProvenance provenance,
            Track track,
          })
        >[];
    final savedProvenance = snapshot.queueProvenance;
    for (var index = 0; index < snapshot.queueTrackIds.length; index++) {
      final track = byId[snapshot.queueTrackIds[index]];
      if (track != null && track.isReadyToPlay) {
        available.add((
          originalPosition: index,
          queueItemId: slotIds != null && index < slotIds.length
              ? slotIds[index]
              : newQueueItemId(),
          provenance: savedProvenance != null && index < savedProvenance.length
              ? savedProvenance[index]
              : const QueueEntryProvenance.manual(),
          track: track,
        ));
      }
    }
    if (available.isEmpty) {
      await sessions.clear();
      return null;
    }

    var startIndex = snapshot.currentQueueItemId == null
        ? -1
        : available.indexWhere(
            (entry) => entry.queueItemId == snapshot.currentQueueItemId,
          );
    if (startIndex == -1) {
      // Sessions saved before slot ids: the same track can sit in several
      // slots, so prefer the one at the saved position.
      startIndex = available.indexWhere(
        (entry) =>
            entry.track.id == snapshot.currentTrackId &&
            entry.originalPosition == snapshot.currentQueuePosition,
      );
    }
    if (startIndex == -1) {
      startIndex = available.indexWhere(
        (entry) => entry.track.id == snapshot.currentTrackId,
      );
    }
    if (startIndex == -1) {
      startIndex = available.indexWhere(
        (entry) => entry.originalPosition >= snapshot.currentQueuePosition,
      );
      if (startIndex == -1) startIndex = available.length - 1;
    }
    final selected = available[startIndex].track;
    var position = selected.id == snapshot.currentTrackId
        ? snapshot.position
        : Duration.zero;
    if (position < Duration.zero) position = Duration.zero;
    if (selected.duration > Duration.zero) {
      final latestUsefulPosition =
          selected.duration - const Duration(seconds: 3);
      if (position >= latestUsefulPosition) position = Duration.zero;
    }

    final cleanedTrackIds = available.map((entry) => entry.track.id).toList();
    final cleanedSlotIds = available.map((entry) => entry.queueItemId).toList();
    final cleanedProvenance = available
        .map((entry) => entry.provenance)
        .toList();
    final selectedSlotId = available[startIndex].queueItemId;
    if (cleanedTrackIds.length != snapshot.queueTrackIds.length ||
        slotIds == null ||
        savedProvenance == null ||
        savedProvenance.length != snapshot.queueTrackIds.length ||
        slotIds.length != snapshot.queueTrackIds.length ||
        selectedSlotId != snapshot.currentQueueItemId ||
        selected.id != snapshot.currentTrackId ||
        startIndex != snapshot.currentQueuePosition ||
        position != snapshot.position) {
      await sessions.replace(
        snapshot.copyWith(
          queueTrackIds: cleanedTrackIds,
          queueItemIds: cleanedSlotIds,
          queueProvenance: cleanedProvenance,
          waveScopeGeneration: generation ?? snapshot.waveScopeGeneration,
          currentTrackId: selected.id,
          currentQueueItemId: selectedSlotId,
          currentQueuePosition: startIndex,
          position: position,
          updatedAt: DateTime.now(),
        ),
      );
    }

    return RestoredPlaybackSession(
      tracks: available.map((entry) => entry.track).toList(),
      queueItemIds: cleanedSlotIds,
      queueProvenance: cleanedProvenance,
      waveSession: snapshot.waveSession,
      startIndex: startIndex,
      position: position,
      shuffleEnabled: snapshot.shuffleEnabled,
      loopMode: snapshot.loopMode,
    );
  }
}
