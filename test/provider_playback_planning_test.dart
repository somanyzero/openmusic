import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/playback/provider_playback_planning.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

Track track({
  required SourceType type,
  String? identity,
  String url = 'https://example.test/x',
  MediaLocator? media,
}) => Track(
  id: 'local-id',
  contentIdentity: identity,
  title: 't',
  artists: const [],
  duration: const Duration(minutes: 3),
  source: Source(type: type, originalUrl: url, media: media),
  addedAt: DateTime.utc(2026),
);

class _Gateway implements SharedAvailabilityGateway {
  _Gateway(this.answer);
  SharedStream? answer;
  final asked = <ProviderRef>[];
  @override
  Future<SharedStream?> resolve(ProviderRef ref) async {
    asked.add(ref);
    return answer;
  }
}

void main() {
  group('providerRefOf', () {
    test('uses the track\'s own provider identity', () {
      expect(
        providerRefOf(track(type: SourceType.youtube, identity: 'youtube:abc')),
        const ProviderRef('youtube', 'abc'),
      );
      expect(
        providerRefOf(
          track(type: SourceType.soundcloud, identity: 'soundcloud:77'),
        ),
        const ProviderRef('soundcloud', '77'),
      );
    });

    test(
      'a Spotify song matched to YouTube is NOT looked up as that upload',
      () {
        final spotifyViaYoutube = track(
          type: SourceType.spotify,
          identity: 'youtube:matched',
          url: 'https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC',
          media: const MediaLocator(
            type: SourceType.youtube,
            id: 'matched',
            url: 'https://youtu.be/matched',
          ),
        );
        expect(
          providerRefOf(spotifyViaYoutube),
          const ProviderRef('spotify', '4uLU6hMCjMI75M1A2tKUQC'),
        );
      },
    );

    test('Spotify without a readable id has no identity, never a guess', () {
      expect(
        providerRefOf(
          track(
            type: SourceType.spotify,
            identity: 'youtube:matched',
            url: 'x',
          ),
        ),
        isNull,
      );
    });

    test('spotify: URI form is read', () {
      expect(
        providerRefOf(
          track(type: SourceType.spotify, url: 'spotify:track:abc123'),
        ),
        const ProviderRef('spotify', 'abc123'),
      );
    });

    test('a youtube track whose identity names another provider has none', () {
      expect(
        providerRefOf(
          track(type: SourceType.youtube, identity: 'soundcloud:1'),
        ),
        isNull,
      );
      expect(providerRefOf(track(type: SourceType.youtube)), isNull);
      expect(
        providerRefOf(track(type: SourceType.youtube, identity: 'youtube:')),
        isNull,
      );
    });

    test('local and cloud tracks have no provider identity', () {
      expect(
        providerRefOf(
          track(type: SourceType.localFile, identity: 'local:sha256:a'),
        ),
        isNull,
      );
      expect(
        providerRefOf(track(type: SourceType.owlsonic, identity: 'owlsonic:x')),
        isNull,
      );
    });
  });

  group('PlaybackPlanner', () {
    late _Gateway gateway;
    late SharedSourceResolver shared;
    var hasFile = false;

    PlaybackPlanner planner() =>
        PlaybackPlanner(shared: shared, hasLocalFile: (_) async => hasFile);

    setUp(() {
      hasFile = false;
      gateway = _Gateway(null);
      shared = SharedSourceResolver(gateway: gateway)..setOwner('acc');
    });

    final yt = track(type: SourceType.youtube, identity: 'youtube:abc');

    test('a local file wins and the backend is not asked', () async {
      hasFile = true;
      expect(await planner().plan(yt), isA<LocalFilePlan>());
      expect(gateway.asked, isEmpty);
    });

    test('a verified shared stream is preferred over the provider', () async {
      gateway.answer = SharedStream(
        uri: Uri.parse('https://s3.test/a'),
        expiresAt: DateTime.now().add(const Duration(minutes: 10)),
      );
      expect(await planner().plan(yt), isA<SharedStreamPlan>());
    });

    test(
      'without a shared asset YouTube streams directly when supported',
      () async {
        final plan = await planner().plan(yt);
        expect(plan, isA<ProviderStreamPlan>());
        expect((plan as ProviderStreamPlan).provider, SourceType.youtube);
      },
    );

    test(
      'YouTube and SoundCloud stream before download; Spotify stays download-first',
      () {
        expect(
          providerCapabilities[SourceType.youtube]!.streamsBeforeDownload,
          isTrue,
        );
        expect(
          providerCapabilities[SourceType.soundcloud]!.streamsBeforeDownload,
          isTrue,
        );
        expect(
          providerCapabilities[SourceType.spotify]!.streamsBeforeDownload,
          isFalse,
        );
      },
    );

    test('a provider that learns to stream needs no planner change', () async {
      final streaming = PlaybackPlanner(
        shared: shared,
        hasLocalFile: (_) async => false,
        capabilities: const {
          SourceType.youtube: ProviderCapabilities(
            canSearch: true,
            canDownload: true,
            streamsBeforeDownload: true,
          ),
        },
      );
      expect(await streaming.plan(yt), isA<ProviderStreamPlan>());
    });

    test('a track with no way to get audio is unavailable', () async {
      final plan = await planner().plan(
        track(type: SourceType.localFile, identity: 'local:sha256:a'),
      );
      expect(plan, isA<UnavailablePlan>());
    });

    test('backend trouble falls back, it never blocks the plan', () async {
      final failing = SharedSourceResolver(
        gateway: _FailingGateway(),
        budget: const Duration(milliseconds: 50),
      )..setOwner('acc');
      final plan = await PlaybackPlanner(
        shared: failing,
        hasLocalFile: (_) async => false,
      ).plan(yt);
      expect(plan, isA<ProviderStreamPlan>());
    });
  });

  group('PlayableRef', () {
    test('kinds are distinct identities even with the same id', () {
      expect(const TrackRef('1') == const ExternalItemRef('1'), isFalse);
      expect(const TrackRef('1'), const TrackRef('1'));
    });

    test('storage keys round trip; ids may contain colons', () {
      for (final ref in const <PlayableRef>[
        TrackRef('t'),
        ExternalItemRef('e'),
        SharedAssetRef('s'),
        CatalogRecordingRef('c:with:colons'),
      ]) {
        expect(PlayableRef.parse(ref.storageKey), ref);
      }
    });

    test('unknown kinds and empty ids are skipped, not guessed', () {
      expect(PlayableRef.parse('future:1'), isNull);
      expect(PlayableRef.parse('track:'), isNull);
      expect(PlayableRef.parse(':1'), isNull);
      expect(PlayableRef.parse('track'), isNull);
    });

    test('only tracks and shared assets carry audio by themselves', () {
      expect(const TrackRef('1').hasAudioByItself, isTrue);
      expect(const SharedAssetRef('1').hasAudioByItself, isTrue);
      expect(const ExternalItemRef('1').hasAudioByItself, isFalse);
      expect(const CatalogRecordingRef('1').hasAudioByItself, isFalse);
    });
  });
}

class _FailingGateway implements SharedAvailabilityGateway {
  @override
  Future<SharedStream?> resolve(ProviderRef ref) async =>
      throw const SharedResolveException(SharedResolveFailureKind.server);
}
