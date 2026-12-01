import 'dart:async';

import 'package:bloc/bloc.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/download_track_task.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/usecases/retry_track_download_use_case.dart';

class DownloadStatusCubit extends Cubit<Map<String, DownloadTrackTask>> {
  DownloadStatusCubit({
    required Stream<List<DownloadTrackTask>> tasks,
    required RetryTrackDownloadUseCase retryDownload,
    Duration throttleWindow = const Duration(milliseconds: 500),
  }) : _retryDownload = retryDownload,
       _throttleWindow = throttleWindow,
       super(const {}) {
    _subscription = tasks.listen(
      _onSnapshot,
      onError: (error, stackTrace) {
        unawaited(
          AppLogger.log(
            '[DownloadStatusCubit] Stream error: '
            '$error, stackTrace: $stackTrace',
          ),
        );
      },
    );
  }

  final RetryTrackDownloadUseCase _retryDownload;
  final Duration _throttleWindow;
  late final StreamSubscription<List<DownloadTrackTask>> _subscription;
  Timer? _throttleTimer;
  List<DownloadTrackTask>? _pending;

  void _onSnapshot(List<DownloadTrackTask> items) {
    if (isClosed) return;
    if (_throttleTimer == null) {
      _emitIfChanged(items);
      _throttleTimer = Timer(_throttleWindow, _flushPending);
    } else {
      _pending = items;
    }
  }

  void _flushPending() {
    _throttleTimer = null;
    final pending = _pending;
    _pending = null;
    if (pending != null && !isClosed) {
      _emitIfChanged(pending);
      _throttleTimer = Timer(_throttleWindow, _flushPending);
    }
  }

  void _emitIfChanged(List<DownloadTrackTask> items) {
    final next = {for (final task in items) task.trackId: task};
    if (_sameTasks(state, next)) return;
    emit(next);
  }

  static bool _sameTasks(
    Map<String, DownloadTrackTask> a,
    Map<String, DownloadTrackTask> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      final other = b[entry.key];
      if (other == null || other != entry.value) return false;
    }
    return true;
  }

  Future<void> retry(Track track) => _retryDownload(track);

  @override
  Future<void> close() async {
    _throttleTimer?.cancel();
    await _subscription.cancel();
    return super.close();
  }
}
