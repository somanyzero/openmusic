import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

import 'live_env.dart';

/// Ingestion edge cases against the real backend. VERIFIED_REAL_HTTP.
void main() {
  final env = LiveEnv.tryLoad();
  final skip = env == null ? LiveEnv.skipReason : null;
  late LiveClient a;
  late OwlSonic2Api api;
  final tag = DateTime.now().microsecondsSinceEpoch.toString();
  final bytes = Uint8List.fromList(
    List.generate(2048, (i) => (i * 7 + 3) & 0xff),
  );
  final sha = sha256.convert(bytes).toString();
  late String claimId;

  setUpAll(() async {
    if (env == null) return;
    a = env.newClient(installation: 'live-ing-$tag');
    await a.createAccountAndLogin('ing');
    api = OwlSonic2Api(a.client);
    final s = await api.sharing();
    await api.setSharing(
      contribute: true,
      consentVersion: s.currentConsentVersion,
    );
    claimId = 'ing-$tag';
  });

  IngestionClaim claim(String id) =>
      IngestionClaim(provider: 'fixture', providerTrackId: id);

  test(
    '1. create is idempotent by key; a second key conflicts with INGESTION_ALREADY_ACTIVE and names the session',
    () async {
      final first = await api.createIngestion(
        idempotencyKey: 'k1-$tag',
        sourceSha256: sha,
        sizeBytes: bytes.length,
        claim: claim(claimId),
      );
      final replay = await api.createIngestion(
        idempotencyKey: 'k1-$tag',
        sourceSha256: sha,
        sizeBytes: bytes.length,
        claim: claim(claimId),
      );
      expect(replay.id, first.id, reason: 'same key = same session');

      Object? error;
      try {
        await api.createIngestion(
          idempotencyKey: 'k2-$tag',
          sourceSha256: sha,
          sizeBytes: bytes.length,
          claim: claim(claimId),
        );
      } on OwlSonicApiException catch (e) {
        error = e;
      }
      final e = error as OwlSonicApiException;
      expect(e.code, 'INGESTION_ALREADY_ACTIVE');
      final detail = e.details.first as Map;
      expect(
        detail['ingestion_id'],
        first.id,
        reason: 'recovery reads details[0].ingestion_id',
      );

      // After an ambiguous timeout the client reads the session.
      final seen = await api.ingestion(first.id);
      expect(seen.state, IngestionServerState.created);
    },
    skip: skip,
  );

  test(
    '2. a size mismatch on upload is refused, the session survives; cancel is terminal',
    () async {
      final s = (await api.ingestions()).items.firstWhere(
        (x) => x.claim.providerTrackId == claimId,
      );
      await expectLater(
        api.uploadIngestionContent(
          s.id,
          openStream: () => Stream.value(bytes.sublist(0, 100)),
          length: 100,
        ),
        throwsA(isA<OwlSonicApiException>()),
      );
      expect(
        (await api.ingestion(s.id)).state.isTerminal,
        isFalse,
        reason: 'a full-file retry is still possible',
      );

      await api.cancelIngestion(s.id);
      expect((await api.ingestion(s.id)).state, IngestionServerState.cancelled);
      // A cancelled session frees the claim: a new one can start.
      final again = await api.createIngestion(
        idempotencyKey: 'k3-$tag',
        sourceSha256: sha,
        sizeBytes: bytes.length,
        claim: claim(claimId),
      );
      expect(again.id, isNot(s.id));
    },
    skip: skip,
  );

  test(
    '3. wrong content for the declared hash is rejected after processing (never finalized)',
    () async {
      final s = (await api.ingestions(
        state: IngestionServerState.created,
      )).items.first;
      // Right length, not an audio file and not the declared hash.
      final junk = Uint8List.fromList(utf8.encode('x' * bytes.length));
      Object? err;
      IngestionView? after;
      try {
        after = await api.uploadIngestionContent(
          s.id,
          openStream: () => Stream.value(junk),
          length: junk.length,
        );
      } on OwlSonicApiException catch (e) {
        err = e;
      }
      if (err == null) {
        for (var i = 0; i < 30 && !after!.state.isTerminal; i++) {
          await Future<void>.delayed(const Duration(seconds: 1));
          after = await api.ingestion(s.id);
        }
        expect(after!.state, IngestionServerState.rejected);
      } else {
        expect(
          (err as OwlSonicApiException).statusCode,
          inInclusiveRange(400, 422),
        );
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    '4. opting out stops new contributions (consent is account-wide)',
    () async {
      final s = await api.sharing();
      await api.setSharing(
        contribute: false,
        consentVersion: s.currentConsentVersion,
      );
      await expectLater(
        api.createIngestion(
          idempotencyKey: 'k4-$tag',
          sourceSha256: sha,
          sizeBytes: bytes.length,
          claim: claim('other-$tag'),
        ),
        throwsA(
          isA<OwlSonicApiException>().having(
            (e) => e.code,
            'code',
            'SHARING_CONSENT_REQUIRED',
          ),
        ),
      );
    },
    skip: skip,
  );
}
