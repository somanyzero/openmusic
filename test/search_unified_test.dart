import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/playback/availability_lookup.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/presentation/features/search/bloc/search/search_bloc.dart';
import 'package:owlsonic/layers/presentation/shared/playback/preview_quick_actions.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/ux_harness.dart';

TrackPreview _p(String id, SourceType source, {String title = 'Song'}) =>
    TrackPreview(
      id: id,
      title: title,
      artist: 'Artist',
      source: source,
      originalUrl: 'https://x.test/$id',
      urlFile: '',
    );

void main() {
  useTestLocalization();

  test(
    'the same provider song listed twice appears once; same title on another source stays',
    () {
      final out = dedupePreviews([
        _p('a', SourceType.youtube),
        _p('b', SourceType.youtube),
        _p('a', SourceType.youtube, title: 'Song (again)'),
        _p('a', SourceType.soundcloud),
      ]);
      expect(out.map((p) => '${p.source.name}:${p.id}'), [
        'youtube:a',
        'youtube:b',
        'soundcloud:a',
      ]);
      expect(out.first.title, 'Song', reason: 'first position and data win');
    },
  );

  group('AvailabilityLookup', () {
    late FakeCloud cloud;
    late AccountScope scope;
    late AvailabilityLookup lookup;
    var enabled = true;
    const route = 'POST /v1/playback/availability';

    setUp(() async {
      enabled = true;
      cloud = FakeCloud(initialTokens: tokens());
      await cloud.session.restore();
      scope = AccountScope()..change('acc-a');
      lookup = AvailabilityLookup(
        api: OwlSonic2Api(cloud.client),
        scope: scope,
        isEnabled: () => enabled,
        batchDelay: const Duration(milliseconds: 10),
      );
      cloud.backend.on(route, (r) {
        final items = (r.json['items'] as List).cast<Map>();
        return FakeReply(200, {
          'items': [
            for (final i in items)
              {
                'provider': i['provider'],
                'provider_track_id': i['provider_track_id'],
                'available': i['provider_track_id'] == 'yes',
              },
          ],
        });
      });
    });

    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 80));

    test(
      'visible songs are asked in ONE batch, each once; only positives are kept',
      () async {
        lookup
          ..request('youtube', 'yes')
          ..request('youtube', 'no')
          ..request('youtube', 'yes');
        await settle();
        lookup.request('youtube', 'no');
        await settle();
        expect(cloud.backend.to(route), hasLength(1));
        expect(
          (cloud.backend.to(route).single.json['items'] as List),
          hasLength(2),
        );
        expect(lookup.available.value, {'youtube:yes'});
      },
    );

    test('feature off or signed out: nothing is asked', () async {
      enabled = false;
      lookup.request('youtube', 'yes');
      await settle();
      expect(cloud.backend.requests, isEmpty);
      enabled = true;
      scope.change(null);
      lookup.request('youtube', 'yes');
      await settle();
      expect(cloud.backend.requests, isEmpty);
    });

    test(
      'a failing server is silent and not hammered; account switch forgets everything',
      () async {
        cloud.backend.on(
          route,
          (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
        );
        lookup.request('youtube', 'yes');
        await settle();
        lookup.request('youtube', 'yes');
        await settle();
        expect(lookup.available.value, isEmpty);
        expect(cloud.backend.to(route), hasLength(1));

        cloud.backend.on(
          route,
          (_) => const FakeReply(200, {
            'items': [
              {
                'provider': 'youtube',
                'provider_track_id': 'yes',
                'available': true,
              },
            ],
          }),
        );
        scope.change('acc-b');
        lookup.request('youtube', 'yes');
        await settle();
        expect(lookup.available.value, {'youtube:yes'});
        scope.change('acc-c');
        expect(lookup.available.value, isEmpty);
      },
    );
  });

  group('result rows', () {
    late FakeCloud cloud;
    late AccountScope scope;
    late AvailabilityLookup lookup;

    setUp(() async {
      cloud = FakeCloud(initialTokens: tokens());
      await cloud.session.restore();
      scope = AccountScope()..change('acc-a');
      lookup = AvailabilityLookup(
        api: OwlSonic2Api(cloud.client),
        scope: scope,
        isEnabled: () => true,
        batchDelay: const Duration(milliseconds: 10),
      );
    });

    Future<void> pump(
      WidgetTester tester,
      TrackPreview p, {
      Locale locale = const Locale('en'),
    }) => pumpApp(
      tester,
      theme: ThemeData(),
      locale: locale,
      home: Scaffold(
        body: PreviewSourceLine(preview: p, lookup: lookup),
      ),
    );

    testWidgets(
      'the source is labelled; "On OwlSonic" appears only after a positive answer',
      (tester) async {
        await pump(tester, _p('yes', SourceType.soundcloud));
        expect(find.text('SoundCloud'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('preview-on-owlsonic-yes')),
          findsNothing,
        );
        lookup.available.value = {'soundcloud:yes'};
        await tester.pump();
        expect(find.text('On OwlSonic'), findsOneWidget);
      },
    );

    testWidgets('a local file has no source line', (tester) async {
      await pump(tester, _p('l', SourceType.localFile));
      expect(find.byKey(const ValueKey('preview-source-l')), findsNothing);
    });

    testWidgets('Russian', (tester) async {
      lookup.available.value = {'youtube:yes'};
      await pump(
        tester,
        _p('yes', SourceType.youtube),
        locale: const Locale('ru'),
      );
      await tester.pump();
      expect(find.text('Есть в OwlSonic'), findsOneWidget);
    });
  });
}
