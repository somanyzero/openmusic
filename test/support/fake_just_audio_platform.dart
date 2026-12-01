import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for the just_audio platform plugin and records what reaches it.
/// It answers `load` and `seek` with the ready event the real plugin sends,
/// because AudioPlayer waits for it; [emit] pushes any other engine event.
class FakeJustAudioPlatform {
  static const _main = MethodChannel('com.ryanheise.just_audio.methods');
  final calls = <String>[];
  var players = 0;
  final _ids = <String>[];
  MockStreamHandlerEventSink? _sink;

  TestDefaultBinaryMessenger get _messenger =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void install() {
    _messenger.setMockMethodCallHandler(_main, (call) async {
      if (call.method == 'init') {
        _addPlayer((call.arguments as Map)['id'] as String);
        return null;
      }
      calls.add(call.method == 'disposePlayer' ? 'dispose' : call.method);
      return <String, Object?>{};
    });
  }

  /// Sends a playback event as the native player would. [processingState] is
  /// the index of just_audio's ProcessingState.
  void emit({
    int processingState = 3,
    int? index,
    Duration position = Duration.zero,
    Duration buffered = Duration.zero,
    Duration? duration = const Duration(seconds: 180),
  }) {
    _sink?.success({
      'processingState': processingState,
      'updateTime': DateTime.now().millisecondsSinceEpoch,
      'updatePosition': position.inMicroseconds,
      'bufferedPosition': buffered.inMicroseconds,
      'duration': duration?.inMicroseconds,
      'currentIndex': index ?? 0,
    });
  }

  void _addPlayer(String id) {
    players++;
    _ids.add(id);
    _messenger.setMockMethodCallHandler(
      MethodChannel('com.ryanheise.just_audio.methods.$id'),
      (call) async {
        calls.add(call.method);
        final args = call.arguments as Map?;
        switch (call.method) {
          case 'load':
            emit(index: args?['initialIndex'] as int?);
            return {'duration': 180000000};
          case 'seek':
            emit(index: args?['index'] as int?);
        }
        return <String, Object?>{};
      },
    );
    _messenger.setMockStreamHandler(
      EventChannel('com.ryanheise.just_audio.events.$id'),
      MockStreamHandler.inline(
        onListen: (_, events) => _sink = events,
        onCancel: (_) => _sink = null,
      ),
    );
    _messenger.setMockStreamHandler(
      EventChannel('com.ryanheise.just_audio.data.$id'),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
  }

  void uninstall() {
    _messenger.setMockMethodCallHandler(_main, null);
    for (final id in _ids) {
      _messenger.setMockMethodCallHandler(
        MethodChannel('com.ryanheise.just_audio.methods.$id'),
        null,
      );
      _messenger.setMockStreamHandler(
        EventChannel('com.ryanheise.just_audio.events.$id'),
        null,
      );
      _messenger.setMockStreamHandler(
        EventChannel('com.ryanheise.just_audio.data.$id'),
        null,
      );
    }
  }
}
