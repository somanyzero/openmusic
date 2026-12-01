import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/audio_player/ranged_provider_audio_source.dart';
import 'package:owlsonic/core/services/playback/search_preview_launcher.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';

class _Tracks implements TrackRepository {
  Track? existing;
  @override
  Future<Track?> getTrackById(String id) async => existing;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Shared implements SharedPlaybackLauncher {
  SharedLaunch answer = const SharedUnavailable(
    SharedUnavailableReason.notAvailable,
  );
  final asked = <SharedPlayable>[];
  @override
  Future<SharedLaunch> prepare(
    SharedPlayable playable, {
    Duration? within,
  }) async {
    asked.add(playable);
    return answer;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Provider implements ProviderStreamResolver {
  ProviderStreamHandle? answer;
  final asked = <String>[];
  @override
  Future<ProviderStreamHandle?> acquire(String id) async {
    asked.add(id);
    return answer;
  }
}

void main() {
  late AppDatabase db;
  late SharedPlayableSnapshotStore snapshots;
  late _Tracks tracks;
  late _Shared shared;
  late _Provider youtube;
  late SearchPreviewLauncher launcher;

  const preview = TrackPreview(
    id: 'spotify-id',
    title: 'Song',
    artist: 'Artist',
    source: SourceType.spotify,
    originalUrl: 'https://open.spotify.com/track/spotify-id',
    urlFile: '',
    media: MediaLocator(
      type: SourceType.youtube,
      id: 'video-id',
      url: 'https://youtu.be/video-id',
    ),
  );

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    snapshots = SharedPlayableSnapshotStore(db);
    tracks = _Tracks();
    shared = _Shared();
    youtube = _Provider();
    launcher = SearchPreviewLauncher(
      tracks: tracks,
      shared: shared,
      snapshots: snapshots,
      appDir: '/tmp',
      fileExists: (_) async => true,
      providerStreams: {'youtube': youtube},
    );
  });

  test('an existing local copy wins without resolving either stream', () async {
    tracks.existing = preview.toTrack('song.mp3');
    final result = await launcher.prepare(preview);
    expect(result.track?.id, preview.id);
    expect(result.source, 'local');
    expect(shared.asked, isEmpty);
    expect(youtube.asked, isEmpty);
  });

  test(
    'a missing local file falls through to a verified shared stream',
    () async {
      tracks.existing = preview.toTrack('missing.mp3');
      launcher = SearchPreviewLauncher(
        tracks: tracks,
        shared: shared,
        snapshots: snapshots,
        providerStreams: {'youtube': youtube},
        appDir: '/tmp',
        fileExists: (_) async => false,
      );
      shared.answer = SharedReady(
        const SharedPlayable(
          provider: 'spotify',
          providerTrackId: 'spotify-id',
          title: 'Song',
        ).toTrack(),
      );
      final result = await launcher.prepare(preview);
      expect(result.source, 'OwlSonic');
      expect(shared.asked.single.provider, 'spotify');
      expect(youtube.asked, isEmpty);
    },
  );

  test('verified OwlSonic audio wins over the matched upload', () async {
    shared.answer = SharedReady(
      const SharedPlayable(
        provider: 'spotify',
        providerTrackId: 'spotify-id',
        title: 'Song',
      ).toTrack(),
    );
    final result = await launcher.prepare(preview);
    expect(result.track?.id, 'provider:spotify:spotify-id');
    expect(result.source, 'OwlSonic');
    expect(youtube.asked, isEmpty);
  });

  test(
    'Spotify fallback streams matched YouTube identity and persists display data',
    () async {
      youtube.answer = ProviderStreamHandle(
        url: Uri.parse('https://audio.test/stream'),
        totalBytes: 100,
        mimeType: 'audio/mp4',
      );
      final result = await launcher.prepare(preview);
      expect(shared.asked.single.provider, 'spotify');
      expect(youtube.asked, ['video-id']);
      expect(result.track?.id, 'direct:youtube:video-id');
      expect(result.source, 'youtube');
      final saved = await snapshots.loadMany(['direct:youtube:video-id']);
      expect(saved['direct:youtube:video-id']?.title, 'Song');
      expect(saved['direct:youtube:video-id']?.artists, ['Artist']);
      expect(isVirtualPlayableId(result.track!.id), isTrue);
    },
  );

  test('unsupported provider stream leaves playback unavailable', () async {
    final result = await launcher.prepare(preview);
    expect(result.track, isNull);
    expect(youtube.asked, ['video-id']);
    expect(await snapshots.loadMany(['direct:youtube:video-id']), isEmpty);
  });
}
