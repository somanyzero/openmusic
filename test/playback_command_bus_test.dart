import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/playback_command_bus_impl.dart';
import 'package:owlsonic/layers/domain/repositories/playback_command_bus.dart';

void main() {
  group('PlaybackCommandBusImpl', () {
    test('buffers cold-start commands until first subscriber listens', () async {
      final bus = PlaybackCommandBusImpl();
      bus.send(const PlayRequested());
      bus.send(const SkipNextRequested());

      final received = <PlaybackCommand>[];
      final sub = bus.commands.listen(received.add);
      await Future<void>.delayed(Duration.zero);

      expect(received, [isA<PlayRequested>(), isA<SkipNextRequested>()]);

      await sub.cancel();
      await bus.dispose();
    });

    test(
      'supports re-subscribing after workspace switch without StateError',
      () async {
        final bus = PlaybackCommandBusImpl();

        final first = <PlaybackCommand>[];
        final sub1 = bus.commands.listen(first.add);
        bus.send(const PlayRequested());
        await Future<void>.delayed(Duration.zero);
        expect(first, [isA<PlayRequested>()]);

        await sub1.cancel();

        // Command arriving while PlayerBloc is being recreated.
        bus.send(const PauseRequested());

        final second = <PlaybackCommand>[];
        final sub2 = bus.commands.listen(second.add);
        await Future<void>.delayed(Duration.zero);
        bus.send(const SkipPreviousRequested());
        await Future<void>.delayed(Duration.zero);

        expect(second, [isA<PauseRequested>(), isA<SkipPreviousRequested>()]);

        await sub2.cancel();
        await bus.dispose();
      },
    );
  });
}
