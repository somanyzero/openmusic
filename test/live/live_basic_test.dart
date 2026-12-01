import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

import 'live_env.dart';

/// VERIFIED_REAL_HTTP: the Flutter HTTP stack talking to the real FastAPI.
void main() {
  final env = LiveEnv.tryLoad();
  final skip = env == null ? LiveEnv.skipReason : null;

  late LiveClient a;
  late OwlSonic2Api api;

  setUpAll(() async {
    if (env == null) return;
    a = env.newClient();
    await a.createAccountAndLogin('flutter-a');
    api = OwlSonic2Api(a.client);
  });

  test('the Flutter auth repository signs in against the real backend', () {
    expect(a.session.isSignedIn, isTrue);
  }, skip: skip);

  test(
    'GET /v1/capabilities: every 2.0 feature on, sync-ext.v1 advertised',
    () async {
      final caps = await api.capabilities();
      expect(caps.sharedPlayback, isTrue);
      expect(caps.sharedIngestion, isTrue);
      expect(caps.unifiedLibrary, isTrue);
      expect(caps.home, isTrue);
      expect(caps.waveCandidates, isTrue);
      expect(caps.syncCapabilities, contains('sync-ext.v1'));
      expect(caps.limits!.maxUploadBytes, greaterThan(0));
      expect(caps.consentVersionRequired, isNotNull);
    },
    skip: skip,
  );

  test(
    'a request without a token is refused with the typed envelope',
    () async {
      final anonymous = env!.newClient();
      await expectLater(
        OwlSonic2Api(anonymous.client).capabilities(),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.isUnauthorized,
            'unauthorized',
            isTrue,
          ),
        ),
      );
    },
    skip: skip,
  );

  test(
    'sharing is OFF by default; opt-in needs the current consent version',
    () async {
      final before = await api.sharing();
      expect(before.contributeSharedAudio, isFalse);

      await expectLater(
        api.setSharing(
          contribute: true,
          consentVersion: before.currentConsentVersion + 1,
        ),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'CONSENT_VERSION_MISMATCH',
          ),
        ),
      );

      final on = await api.setSharing(
        contribute: true,
        consentVersion: before.currentConsentVersion,
      );
      expect(on.contributeSharedAudio, isTrue);
      expect(on.acceptedConsentVersion, before.currentConsentVersion);

      final off = await api.setSharing(
        contribute: false,
        consentVersion: before.currentConsentVersion,
      );
      expect(off.contributeSharedAudio, isFalse);
    },
    skip: skip,
  );

  test(
    'an unknown asset id resolves as NOT_FOUND (same answer as a private id)',
    () async {
      final r = await api.resolveAsset('018f2c3a-0000-7000-8000-00000000dead');
      expect(r, const ResolveNotFound(NotFoundReason.noAsset));
      final p = await api.resolve(
        provider: 'fixture',
        providerTrackId: 'nobody',
      );
      expect(p, const ResolveNotFound(NotFoundReason.noAsset));
    },
    skip: skip,
  );
}
