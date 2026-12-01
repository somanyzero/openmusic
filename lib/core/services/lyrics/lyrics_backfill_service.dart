import 'dart:async';

import 'package:owlsonic/layers/domain/entities/lyrics_resolution_state.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/repositories/lyrics_resolution_task_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_lyrics_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'lyrics_config.dart';

abstract interface class LyricsBackfill {
  Future<int> enqueueNextBatch();
}

class LyricsBackfillService implements LyricsBackfill {
  LyricsBackfillService({
    required TrackRepository tracks,
    required TrackLyricsRepository lyrics,
    required LyricsResolutionTaskRepository tasks,
    required LyricsConfig config,
  }) : _tracks = tracks,
       _lyrics = lyrics,
       _tasks = tasks,
       _config = config;

  final TrackRepository _tracks;
  final TrackLyricsRepository _lyrics;
  final LyricsResolutionTaskRepository _tasks;
  final LyricsConfig _config;

  final Map<String, int> _settledRevisions = <String, int>{};
  final StreamController<void> _changesController =
      StreamController<void>.broadcast();
  StreamSubscription<void>? _tracksSubscription;
  List<Track>? _scanSnapshot;
  int _scanCursor = 0;
  bool _libraryDirty = true;
  bool _running = false;

  /// Emits when the underlying track library changes so idle workers can wake
  /// immediately without polling SQLite on a short timer.
  Stream<void> get changes {
    _ensureSubscribed();
    return _changesController.stream;
  }

  void markDirty() {
    _libraryDirty = true;
    _scanSnapshot = null;
    _scanCursor = 0;
    if (!_changesController.isClosed) {
      _changesController.add(null);
    }
  }

  void _ensureSubscribed() {
    if (_tracksSubscription != null) return;
    _tracksSubscription = _tracks.watchChanges().listen(
      (_) => markDirty(),
      onError: (Object _) {},
    );
  }

  Future<void> dispose() async {
    await _tracksSubscription?.cancel();
    _tracksSubscription = null;
    if (!_changesController.isClosed) {
      await _changesController.close();
    }
  }

  @override
  Future<int> enqueueNextBatch() async {
    if (_running) return 0;
    _running = true;
    _ensureSubscribed();
    try {
      var snapshot = _scanSnapshot;
      if (snapshot == null || _libraryDirty) {
        _libraryDirty = false;
        snapshot = (await _tracks.getTracks())
            .where((track) => track.filePath != null || track.source.isAvailable)
            .toList(growable: false);
        _scanSnapshot = snapshot;
        _scanCursor = 0;

        final activeIds = {for (final track in snapshot) track.id};
        _settledRevisions.removeWhere((id, _) => !activeIds.contains(id));
      }

      var queued = 0;
      final seenInBatch = <String>{};
      while (_scanCursor < snapshot.length &&
          queued < _config.backfillBatchSize) {
        final track = snapshot[_scanCursor++];
        if ((track.filePath == null && !track.source.isAvailable) ||
            !seenInBatch.add(track.id)) {
          continue;
        }
        if (_settledRevisions[track.id] == track.metadataRevision) {
          continue;
        }
        final state = await _lyrics.getResolutionState(track.id);
        if (state != null &&
            state.status != LyricsResolutionStatus.unknown &&
            state.metadataRevision == track.metadataRevision) {
          _settledRevisions[track.id] = track.metadataRevision;
          continue;
        }
        await _tasks.enqueue(track.id);
        queued++;
      }

      if (_scanCursor >= snapshot.length) {
        _scanSnapshot = null;
        _scanCursor = 0;
      }
      return queued;
    } finally {
      _running = false;
    }
  }
}
