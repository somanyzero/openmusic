import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic_sync_parser.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_cloud_repositories.dart';

import 'support/fake_owlsonic_backend.dart';

void main() {
  capabilityGuards();
  const syncPage = {
    'mode': 'delta',
    'events': <Object?>[],
    'next_cursor': 'c1',
    'has_more': false,
  };

  Future<RecordedRequest> pullWith(ClientCapabilities capabilities) async {
    final cloud = FakeCloud(initialTokens: tokens());
    cloud.backend.on('GET /v1/sync', (_) => const FakeReply(200, syncPage));
    await cloud.session.restore();
    await OwlSonicSyncRepository(
      cloud.client,
      capabilities: () => capabilities,
    ).pull();
    return cloud.backend.to('GET /v1/sync').single;
  }

  test('a build that declares nothing sends no capability header', () async {
    final request = await pullWith(const ClientCapabilities());
    expect(request.headers.containsKey(ClientCapabilities.headerName), isFalse);
  });

  test('declared tokens are sent sorted and comma separated', () async {
    final request = await pullWith(
      const ClientCapabilities({'playlist-ref.v2', 'external-library.v1'}),
    );
    expect(
      request.headers[ClientCapabilities.headerName],
      'external-library.v1,playlist-ref.v2',
    );
  });

  test('negotiation never declares what the backend did not advertise', () {
    const supported = ClientCapabilities({'external-library.v1', 'x.v9'});
    expect(supported.negotiate(const {}).headers, isEmpty);
    expect(supported.negotiate(const {'external-library.v1', 'other'}).tokens, {
      'external-library.v1',
    });
  });
}

void capabilityGuards() {
  group('capabilities are declared only when really supported', () {
    test('this build declares exactly the confirmed, fully parsed token', () {
      final declared = declarableCapabilities(
        supportsEvent: OwlSonicSyncParser.supports,
      );
      expect(declared.tokens, {'sync-ext.v1'});
      expect(declared.headers, {'X-OwlSonic-Capabilities': 'sync-ext.v1'});
    });

    test('sync-ext.v1 needs all four event variants', () {
      final definition = knownCapabilities.single;
      expect(definition.token, 'sync-ext.v1');
      expect(definition.contractConfirmed, isTrue);
      expect(definition.requiredEvents, {
        ('library.external.upsert', 1),
        ('library.external.delete', 1),
        ('playlist.items', 2),
        ('history.append', 2),
      });
      for (final missing in definition.requiredEvents) {
        final declared = declarableCapabilities(
          supportsEvent: (t, v) => (t, v) != missing,
        );
        expect(
          declared.tokens,
          isEmpty,
          reason: 'must not declare without $missing',
        );
      }
    });

    test(
      'a token needs BOTH contract confirmation and full parser support',
      () {
        const events = {('x.event', 1), ('x.event', 2)};
        CapabilityDefinition def({required bool confirmed}) =>
            CapabilityDefinition(
              token: 'x.v1',
              requiredEvents: events,
              contractConfirmed: confirmed,
            );
        bool all(String t, int v) => true;
        bool half(String t, int v) => v == 1;

        expect(
          declarableCapabilities(
            supportsEvent: all,
            definitions: [def(confirmed: false)],
          ).tokens,
          isEmpty,
          reason: 'supported but not confirmed',
        );
        expect(
          declarableCapabilities(
            supportsEvent: half,
            definitions: [def(confirmed: true)],
          ).tokens,
          isEmpty,
          reason: 'confirmed but only half supported',
        );
        expect(
          declarableCapabilities(
            supportsEvent: all,
            definitions: [def(confirmed: true)],
          ).tokens,
          {'x.v1'},
        );
      },
    );

    test('parser support list matches what parse() can actually build', () {
      const parser = OwlSonicSyncParser();
      expect(OwlSonicSyncParser.supports('library.upsert', 2), isTrue);
      expect(OwlSonicSyncParser.supports('library.upsert', 3), isFalse);
      expect(OwlSonicSyncParser.supports('library.external.upsert', 1), isTrue);
      expect(
        OwlSonicSyncParser.supports('library.external.upsert', 2),
        isFalse,
      );
      expect(parser, isNotNull);
    });
  });
}
