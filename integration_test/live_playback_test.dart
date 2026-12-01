// StreamAudioSource is experimental in just_audio.
// ignore_for_file: experimental_member_use

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:owlsonic/core/config/owlsonic_api_config.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/auth_token_store.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/core/services/audio_player/shared_stream_source_factory.dart';
import 'package:owlsonic/core/services/playback/owlsonic_shared_gateway.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';

import '../test/support/fake_owlsonic_backend.dart' show MemoryTokenStore;

/// REAL decoded playback: the platform audio engine (AVPlayer on macOS) plays
/// an operator-verified shared asset streamed from the local MinIO through the
/// production SharedStreamAudioSource. Needs the hand-off written by
/// test/live/live_home_wave_test.dart (OWLSONIC_PLAYBACK_OUT), see
/// tool/live/run_playback_test.sh.
const _baseUrl = String.fromEnvironment('OWLSONIC_API_BASE_URL');
const _assetId = String.fromEnvironment('LIVE_ASSET_ID');
const _token = String.fromEnvironment('LIVE_ACCESS_TOKEN');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a shared asset is decoded and played, seeked and completed', (
    tester,
  ) async {
    expect(
      _assetId,
      isNotEmpty,
      reason: 'run through tool/live/run_playback_test.sh',
    );
    final store = MemoryTokenStore()
      ..tokens = AuthTokens(
        accessToken: _token,
        refreshToken: 'unused',
        accessExpiresAt: DateTime.now().add(const Duration(minutes: 10)),
        refreshExpiresAt: DateTime.now().add(const Duration(days: 1)),
      );
    final session = AuthSession(store: store);
    await session.restore();
    final client = OwlSonicApiClient(
      config: OwlSonicApiConfig(
        environment: OwlSonicEnvironment.development,
        baseUrl: _baseUrl,
      ),
      session: session,
      dio: Dio(),
    );
    final resolver = SharedSourceResolver(
      gateway: OwlSonicSharedGateway(OwlSonic2Api(client)),
    )..setOwner('playback-b');
    final source = buildSharedStreamSource(
      const SharedAssetRef(_assetId),
      ResolverSharedStreamLocator(resolver),
    );

    final player = AudioPlayer();
    addTearDown(player.dispose);
    final duration = await player.setAudioSource(source);
    expect(duration, isNotNull, reason: 'the engine decoded the container');
    expect(duration!.inMilliseconds, inInclusiveRange(3000, 5000));

    await player.setVolume(0);
    unawaited(player.play());
    final started = await player.positionStream
        .firstWhere((p) => p > const Duration(milliseconds: 800))
        .timeout(const Duration(seconds: 20));
    expect(
      started,
      greaterThan(Duration.zero),
      reason: 'the clock advanced by decoding',
    );
    expect(player.processingState, isNot(ProcessingState.idle));

    await player.seek(const Duration(milliseconds: 3000));
    final after = await player.positionStream
        .firstWhere((p) => p >= const Duration(milliseconds: 3000))
        .timeout(const Duration(seconds: 20));
    expect(after, greaterThanOrEqualTo(const Duration(milliseconds: 3000)));

    await player.processingStateStream
        .firstWhere((s) => s == ProcessingState.completed)
        .timeout(const Duration(seconds: 30));
  });
}
