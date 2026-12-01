import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/recommendation/unsaved_wave_source.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:owlsonic/core/services/recommendation/wave_orchestrator.dart';
import 'package:owlsonic/layers/domain/entities/mood_wave.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/wave_session.dart';

class _Unsaved implements UnsavedWaveSource {
  final excludes = <Set<String>>[];
  @override
  bool get isAvailable => true;
  @override
  Future<List<UnsavedWaveCandidate>> take(
    int count, {
    required WaveSession session,
    required Set<String> exclude,
  }) async {
    excludes.add(exclude);
    return const [];
  }
}

void main() {
  test("Don't-recommend ids reach the unsaved source as exclusions", () async {
    final unsaved = _Unsaved();
    final orchestrator = WaveOrchestrator(
      unsavedSource: unsaved,
      mixMode: () => WaveMixMode.discover,
      blockedIds: () => {'shared:blocked', 'lib-blocked'},
    );
    final session = WaveSession.startMood(
      targetValence: 0,
      targetArousal: 0,
      radius: .3,
      mode: MoodWaveMode.stay,
    );
    await orchestrator.generateWave(session, currentTrackId: 'now');
    expect(
      unsaved.excludes.single,
      containsAll(['shared:blocked', 'lib-blocked', 'now']),
    );
    expect(
      const SharedPlayable.asset(assetId: 'blocked', title: 't').toTrack().id,
      'shared:blocked',
      reason: 'the id that is blocked is the id candidates are queued under',
    );
  });

  test('without blocked ids nothing extra is excluded', () async {
    final unsaved = _Unsaved();
    final orchestrator = WaveOrchestrator(
      unsavedSource: unsaved,
      mixMode: () => WaveMixMode.discover,
    );
    final session = WaveSession.startMood(
      targetValence: 0,
      targetArousal: 0,
      radius: .3,
      mode: MoodWaveMode.stay,
    );
    await orchestrator.generateWave(session, currentTrackId: 'now');
    expect(unsaved.excludes.single, {'now'});
  });
}
