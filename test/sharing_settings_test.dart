import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/server_capabilities_service.dart';
import 'package:owlsonic/core/services/ingestion/publication_status_service.dart';
import 'package:owlsonic/core/services/ingestion/sharing_service.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/sharing_settings_section.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/ux_harness.dart';

Map<String, Object?> _sharing({
  bool on = false,
  int version = 1,
  int? accepted,
  bool reconsent = false,
}) => {
  'accepted_consent_version': accepted,
  'contribute_shared_audio': on,
  'current_consent_version': version,
  'reconsent_required': reconsent,
};

void main() {
  useTestLocalization();
  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);
  late FakeCloud cloud;
  final jobsByOwner = <String, List<AudioIngestionJob>>{};
  late AccountScope scope;
  late SharingService sharing;
  late ValueNotifier<CapabilitiesState> caps;
  final cancelled = <String>[];
  var withdrawn = 0;

  CapabilitiesState capsOn({bool autoPublish = false}) => CapabilitiesState(
    ServerCapabilities(
      sharedPlayback: true,
      sharedIngestion: true,
      unifiedLibrary: true,
      home: true,
      waveCandidates: true,
      syncCapabilities: const {},
      limits: null,
      consentVersionRequired: 1,
      serverTime: null,
      sharingAutoPublish: autoPublish,
    ),
    known: true,
  );

  setUp(() async {
    cancelled.clear();
    withdrawn = 0;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    jobsByOwner.clear();
    scope = AccountScope()..change('acc-a');
    sharing = SharingService(
      api: OwlSonic2Api(cloud.client),
      scope: scope,
      onWithdrawn: () async => withdrawn++,
    );
    caps = ValueNotifier(capsOn());
    cloud.backend.on('GET /v1/me/sharing', (_) => FakeReply(200, _sharing()));
  });

  PublicationStatusService? publication;
  final retried = <String>[];
  var retryable = <String>{};

  Future<void> pump(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
  }) async {
    await tester.runAsync(sharing.refresh);
    await pumpApp(
      tester,
      locale: locale,
      providers: [
        BlocProvider<TrackBloc>.value(value: FakeTrackBloc(const [])),
      ],
      home: Scaffold(
        body: SingleChildScrollView(
          child: SharingSettingsView(
            sharing: sharing,
            watchJobs: (owner) => Stream.value(jobsByOwner[owner] ?? const []),
            scope: scope,
            capabilities: caps,
            onCancel: (id) async => cancelled.add(id),
            publication: publication,
            canRetry: (job) => retryable.contains(job.id),
            onRetry: (id) async => retried.add(id),
          ),
        ),
      ),
    );
  }

  testWidgets(
    'off by default, with the account-level text and no per-file prompt',
    (tester) async {
      await pump(tester);
      expect(
        tester
            .widget<Switch>(find.byKey(const ValueKey('sharing-switch')))
            .value,
        isFalse,
      );
      expect(
        find.textContaining(
          'Previously uploaded private files are not published',
        ),
        findsOneWidget,
      );
      expect(find.text('Contributing is off'), findsOneWidget);
      expect(find.byKey(const ValueKey('contributions-empty')), findsOneWidget);
    },
  );

  testWidgets(
    'turning on asks once, then sends the consent version that was shown',
    (tester) async {
      cloud.backend.on(
        'GET /v1/me/sharing',
        (_) => FakeReply(200, _sharing(version: 3)),
      );
      cloud.backend.on(
        'PUT /v1/me/sharing',
        (_) => FakeReply(200, _sharing(on: true, version: 3, accepted: 3)),
      );
      await pump(tester);
      await tester.tap(find.byKey(const ValueKey('sharing-switch')));
      await tester.pumpAndSettle();
      expect(find.text('Contribute to OwlSonic Streaming?'), findsOneWidget);
      expect(
        cloud.backend.to('PUT /v1/me/sharing'),
        isEmpty,
        reason: 'nothing before the user confirms',
      );

      await tester.tap(find.byKey(const ValueKey('sharing-confirm-ok')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      final body = cloud.backend.to('PUT /v1/me/sharing').single.json;
      expect(body['contribute_shared_audio'], isTrue);
      expect(body['consent_version'], 3);
      expect(find.text('Contributing is on'), findsOneWidget);
    },
  );

  testWidgets('declining the dialog changes nothing', (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('sharing-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sharing-confirm-cancel')));
    await tester.pumpAndSettle();
    expect(cloud.backend.to('PUT /v1/me/sharing'), isEmpty);
    expect(find.text('Contributing is off'), findsOneWidget);
  });

  testWidgets('a consent-version mismatch asks the user to confirm again', (
    tester,
  ) async {
    cloud.backend.on(
      'PUT /v1/me/sharing',
      (_) => FakeReply.error(409, 'CONSENT_VERSION_MISMATCH'),
    );
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('sharing-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sharing-confirm-ok')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 400)),
    );
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byKey(const ValueKey('sharing-reconsent')), findsOneWidget);
    expect(find.text('Contributing is on'), findsNothing);
  });

  testWidgets('turning off stops pending work and does not claim removal', (
    tester,
  ) async {
    cloud.backend.on(
      'GET /v1/me/sharing',
      (_) => FakeReply(200, _sharing(on: true, accepted: 1)),
    );
    cloud.backend.on(
      'PUT /v1/me/sharing',
      (_) => FakeReply(200, _sharing(accepted: 1)),
    );
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('sharing-switch')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    expect(
      cloud.backend
          .to('PUT /v1/me/sharing')
          .single
          .json['contribute_shared_audio'],
      isFalse,
    );
    expect(withdrawn, 1);
    expect(find.textContaining('may remain available'), findsWidgets);
    expect(find.textContaining('removed'), findsNothing);
  });

  testWidgets(
    'the section is not offered when the server has contribution off or signed out',
    (tester) async {
      caps.value = const CapabilitiesState.unknown();
      await pump(tester);
      expect(find.byKey(const ValueKey('sharing-section')), findsNothing);

      caps.value = capsOn();
      await tester.pump();
      expect(find.byKey(const ValueKey('sharing-section')), findsOneWidget);
      scope.change(null);
      caps.value = const CapabilitiesState.unknown();
      await tester.pump();
      expect(find.byKey(const ValueKey('sharing-section')), findsNothing);
    },
  );

  testWidgets(
    'server auto-publish keeps sharing on, skips /v1/me/sharing, and hides the manual card',
    (tester) async {
      caps.value = capsOn(autoPublish: true);
      sharing = SharingService(
        api: OwlSonic2Api(cloud.client),
        scope: scope,
        autoPublish: () => caps.value.capabilities.sharingAutoPublish,
      );
      await pump(tester);
      expect(sharing.isOn, isTrue);
      expect(cloud.backend.to('GET /v1/me/sharing'), isEmpty);
      expect(find.byKey(const ValueKey('sharing-section')), findsNothing);
    },
  );

  AudioIngestionJob job(
    String id,
    AudioIngestionState state, {
    String owner = 'acc-a',
    String? error,
    int attempts = 0,
    String? session,
  }) => AudioIngestionJob(
    serverSessionId: session,
    id: id,
    ownerKey: owner,
    trackId: 'track-$id',
    filePath: '$id.mp3',
    state: state,
    idempotencyKey: 'k-$id',
    attempts: attempts,
    createdAt: DateTime(2026, 10, 24),
    updatedAt: DateTime(2026, 10, 24),
    lastErrorCode: error,
  );

  testWidgets(
    'contribution states are honest: sent is not available, failures say why',
    (tester) async {
      jobsByOwner['acc-a'] = [
        job('sent', AudioIngestionState.done),
        job('big', AudioIngestionState.failed, error: 'AUDIO_TOO_LARGE'),
        job('active', AudioIngestionState.hashing),
        job('retry', AudioIngestionState.queued, attempts: 2),
        job('consent', AudioIngestionState.waitingForConsent),
      ];
      jobsByOwner['acc-b'] = [
        job('other', AudioIngestionState.uploading, owner: 'acc-b'),
      ];
      await pump(tester);

      expect(find.byKey(const ValueKey('contribution-sent')), findsOneWidget);
      expect(find.textContaining('only after verification'), findsOneWidget);
      expect(
        find.textContaining('Not accepted · The file is too large'),
        findsOneWidget,
      );
      expect(find.text('Preparing'), findsOneWidget);
      expect(find.text('Will try again automatically'), findsOneWidget);
      expect(find.text('Waiting for your choice above'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('contribution-other')),
        findsNothing,
        reason: 'another account',
      );

      await tester.tap(
        find.byKey(const ValueKey('contribution-cancel-active')),
      );
      expect(cancelled, ['active']);
      expect(
        find.byKey(const ValueKey('contribution-cancel-sent')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('contribution-cancel-big')),
        findsNothing,
      );
    },
  );

  testWidgets('Russian copy', (tester) async {
    await pump(tester, locale: const Locale('ru'));
    expect(find.text('Помогать развивать OwlSonic Streaming'), findsOneWidget);
    expect(
      find.textContaining('Ранее загруженные личные файлы не публикуются'),
      findsOneWidget,
    );
  });

  Future<void> settleRequests(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  group('publication status', () {
    setUp(() {
      retried.clear();
      retryable = {};
      publication = PublicationStatusService(
        api: OwlSonic2Api(cloud.client),
        scope: scope,
      );
      cloud.backend.on(
        'GET /v1/audio-ingestions',
        (_) => const FakeReply(200, {'items': [], 'next_cursor': null}),
      );
    });

    testWidgets(
      'each status has its own exact words; "sent" is never "available"',
      (tester) async {
        jobsByOwner['acc-a'] = [
          job('w', AudioIngestionState.done, session: 's-w'),
          job('v', AudioIngestionState.done, session: 's-v'),
          job('t', AudioIngestionState.done, session: 's-t'),
          job('r', AudioIngestionState.done, session: 's-r'),
          job('x', AudioIngestionState.done, session: 's-x'),
          job('u', AudioIngestionState.done, session: 's-u'),
        ];
        publication!.statuses.value = {
          's-w': PublicationStatus.awaitingVerification,
          's-v': PublicationStatus.verifiedSharedReady,
          's-t': PublicationStatus.temporarilyUnavailable,
          's-r': PublicationStatus.rejected,
          's-x': PublicationStatus.revoked,
        };
        await pump(tester);
        expect(
          find.textContaining(
            "waiting for verification. Others can't play it yet",
          ),
          findsOneWidget,
        );
        expect(
          find.text('Published · other users can play it'),
          findsOneWidget,
        );
        expect(find.textContaining('Temporarily unavailable'), findsOneWidget);
        expect(find.textContaining('rejected in review'), findsOneWidget);
        expect(find.text('No longer published'), findsOneWidget);
        // Status not read yet: only what is certain.
        expect(find.textContaining('only after verification'), findsOneWidget);
      },
    );

    testWidgets(
      'statuses are read once on open (no polling) and again only on request',
      (tester) async {
        jobsByOwner['acc-a'] = [
          job('w', AudioIngestionState.done, session: 's-w'),
        ];
        await pump(tester);
        await settleRequests(tester);
        expect(cloud.backend.to('GET /v1/audio-ingestions'), hasLength(1));
        await settleRequests(tester);
        expect(cloud.backend.to('GET /v1/audio-ingestions'), hasLength(1));

        await tester.tap(find.byKey(const ValueKey('contributions-refresh')));
        await settleRequests(tester);
        expect(cloud.backend.to('GET /v1/audio-ingestions'), hasLength(2));
      },
    );

    testWidgets('a failed refresh says so and keeps what was shown', (
      tester,
    ) async {
      jobsByOwner['acc-a'] = [
        job('v', AudioIngestionState.done, session: 's-v'),
      ];
      publication!.statuses.value = {
        's-v': PublicationStatus.verifiedSharedReady,
      };
      cloud.backend.on(
        'GET /v1/audio-ingestions',
        (_) => FakeReply.error(503, 'SERVICE_UNAVAILABLE', retryable: true),
      );
      await pump(tester);
      await settleRequests(tester);
      expect(
        find.byKey(const ValueKey('contributions-refresh-failed')),
        findsOneWidget,
      );
      expect(find.text('Published · other users can play it'), findsOneWidget);
    });

    testWidgets('retry appears only where the queue can retry, and calls it', (
      tester,
    ) async {
      jobsByOwner['acc-a'] = [
        job('f1', AudioIngestionState.failed, error: 'SERVICE_GONE'),
        job('f2', AudioIngestionState.failed, error: 'AUDIO_TOO_LARGE'),
      ];
      retryable = {'f1'};
      await pump(tester);
      expect(
        find.byKey(const ValueKey('contribution-retry-f1')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('contribution-retry-f2')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('contribution-retry-f1')));
      expect(retried, ['f1']);
    });

    testWidgets('Russian status words', (tester) async {
      jobsByOwner['acc-a'] = [
        job('v', AudioIngestionState.done, session: 's-v'),
      ];
      publication!.statuses.value = {'s-v': PublicationStatus.revoked};
      await pump(tester, locale: const Locale('ru'));
      expect(find.text('Больше не опубликовано'), findsOneWidget);
    });
  });
}
