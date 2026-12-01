import 'dart:async';

import 'package:owlsonic/layers/domain/repositories/playback_command_bus.dart';

/// Шина системных команд воспроизведения (уведомление, экран блокировки,
/// медиа-кнопки гарнитуры).
///
/// Использует broadcast-контроллер с буфером команд, пришедших в отсутствие
/// активного подписчика:
/// 1. На холодном старте Android (запуск сервиса по кнопке Play в нотификации
///    до построения дерева виджетов) команды не теряются и доставляются первому
///    `PlayerBloc` при подписке.
/// 2. При смене аккаунта / пересоздании `PlayerBloc` новый экземпляр может
///    повторно подписаться на шину без `StateError: Stream has already been
///    listened to`.
class PlaybackCommandBusImpl implements PlaybackCommandBus {
  final List<PlaybackCommand> _pending = [];
  bool _disposed = false;
  late final StreamController<PlaybackCommand> _controller =
      StreamController<PlaybackCommand>.broadcast(
        onListen: () => scheduleMicrotask(_flushPending),
      );

  @override
  Stream<PlaybackCommand> get commands => _controller.stream;

  @override
  void send(PlaybackCommand command) {
    if (_disposed || _controller.isClosed) return;
    if (!_controller.hasListener) {
      _pending.add(command);
      return;
    }
    _controller.add(command);
  }

  void _flushPending() {
    if (_pending.isEmpty ||
        _disposed ||
        _controller.isClosed ||
        !_controller.hasListener) {
      return;
    }
    final queued = List<PlaybackCommand>.of(_pending);
    _pending.clear();
    for (final command in queued) {
      if (_disposed || _controller.isClosed) break;
      _controller.add(command);
    }
  }

  @override
  Future<void> dispose() {
    _disposed = true;
    _pending.clear();
    return _controller.close();
  }
}
