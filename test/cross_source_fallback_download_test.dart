import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/services/download/download_worker.dart';
import 'package:owlsonic/core/services/track_identity/sha256_track_content_identity_service.dart';
import 'package:owlsonic/core/services/track_source_resolver.dart';
import 'package:owlsonic/layers/data/datasources/remote/soundcloud_track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/spotify_track_source.dart';
import 'package:owlsonic/layers/data/datasources/remote/youtube_track_source.dart';
import 'package:owlsonic/layers/domain/entities/artist.dart';
import 'package:owlsonic/layers/domain/entities/download_track_task.dart';
import 'package:owlsonic/layers/domain/entities/operation_cancellation.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/repositories/download_task_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_download_completion_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_source.dart';
import 'package:owlsonic/layers/domain/usecases/complete_track_download_use_case.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

class _MapHttpAdapter implements HttpClientAdapter {
  _MapHttpAdapter(this.responder);
  final Object Function(RequestOptions options) responder;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final payload = responder(options);
    final body = payload is String ? payload : jsonEncode(payload);
    return ResponseBody.fromString(
      body,
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _FakeYoutubeSource extends Fake implements YoutubeTrackSource {
  _FakeYoutubeSource({this.videos = const []});

  final List<Video> videos;
  final List<String> searchedQueries = [];
  final List<TrackPreview> downloadedPreviews = [];

  @override
  SourceType get sourceType => SourceType.youtube;

  @override
  bool canHandle(String input) =>
      input.contains('youtube.com') || input.contains('youtu.be');

  @override
  Future<List<Video>> search(String query, {int limit = 10}) async {
    searchedQueries.add(query);
    return videos;
  }

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    downloadedPreviews.add(track);
    return 'yt_${track.id}.m4a';
  }
}

Video _video({
  required String id,
  required String title,
  required String author,
  required Duration duration,
}) => Video(
  VideoId(id),
  title,
  author,
  ChannelId('UC1234567890123456789012'),
  DateTime.utc(2016, 8, 20),
  '2016-08-20',
  DateTime.utc(2016, 8, 20),
  '',
  duration,
  ThumbnailSet(id),
  const [],
  const Engagement(1000000, 10000, 0),
  false,
);

class _SingleTaskDownloadRepo extends Fake implements DownloadTaskRepository {
  _SingleTaskDownloadRepo(this._task);

  DownloadTrackTask? _task;
  String? failedCode;

  @override
  Future<DownloadTrackTask?> claimNext({
    required String ownerId,
    Duration leaseDuration = const Duration(minutes: 5),
  }) async {
    final next = _task;
    _task = null;
    return next;
  }

  @override
  Future<bool> renewLease({
    required String trackId,
    required String ownerId,
    Duration leaseDuration = const Duration(minutes: 5),
  }) async => true;

  @override
  Future<bool> markFailed({
    required String trackId,
    required String ownerId,
    required DownloadFailureInfo failure,
  }) async {
    failedCode = failure.code;
    return true;
  }

  @override
  Future<int> requeueFailed({
    required Set<String> codes,
    required DateTime failedBefore,
  }) async => 0;
}

class _RecordingCompletionRepo extends Fake
    implements TrackDownloadCompletionRepository {
  String? completedTrackId;
  String? completedPath;
  MediaLocator? completedMedia;

  @override
  Future<bool> completeClaimed({
    required String trackId,
    required String filePath,
    required String ownerId,
    MediaLocator? media,
  }) async {
    completedTrackId = trackId;
    completedPath = filePath;
    completedMedia = media;
    return true;
  }
}

class _SingleTrackRepo extends Fake implements TrackRepository {
  _SingleTrackRepo(this.track);
  final Track track;

  @override
  Future<Track?> getTrackById(String id) async => id == track.id ? track : null;
}

class _FailingSoundcloudWithFallback extends Fake
    implements SoundcloudTrackSource {
  _FailingSoundcloudWithFallback({required this.fallback});
  final TrackPreview fallback;

  @override
  SourceType get sourceType => SourceType.soundcloud;

  @override
  bool canHandle(String input) => input.contains('soundcloud.com');

  @override
  Future<ResolvedTrackInput> resolve(String input) async =>
      ResolvedTrackInput.single(
        TrackPreview(
          id: 'sc-1',
          title: 'Pink + White',
          artist: 'Frank Ocean',
          source: SourceType.soundcloud,
          originalUrl: input,
          urlFile: '',
        ),
      );

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    throw const UnsupportedMediaFailure('SoundCloud encrypted HLS');
  }

  @override
  Future<TrackPreview?> findFallback(Track track) async => fallback;
}

class _FailingYoutubeSource extends Fake
    implements YoutubeTrackSource, DirectDownloadSource {
  @override
  SourceType get sourceType => SourceType.youtube;

  @override
  bool canHandle(String input) =>
      input.contains('youtube.com') || input.contains('youtu.be');

  @override
  TrackPreview? previewForDownload(
    String originalUrl, {
    String? title,
    String? artist,
  }) => TrackPreview(
    id: 'dQw4w9WgXcQ',
    title: title ?? 'Track',
    artist: artist ?? 'Artist',
    source: SourceType.youtube,
    originalUrl: originalUrl,
    urlFile: '',
  );

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    throw const YouTubeFailure(botCheck: true);
  }
}

class _OkSoundcloudSource extends Fake implements SoundcloudTrackSource {
  final List<TrackPreview> downloaded = [];

  @override
  SourceType get sourceType => SourceType.soundcloud;

  @override
  bool canHandle(String input) => input.contains('soundcloud.com');

  @override
  Future<String> download(
    TrackPreview track, {
    OperationCancellation? cancellation,
  }) async {
    downloaded.add(track);
    return 'sc_${track.id}.mp3';
  }
}

void main() {
  group('SoundCloud Go+ / geo-blocked YouTube fallback', () {
    test(
      'resolves Go+ track (e.g. Frank Ocean) via YouTube using full_duration and keeps SoundCloud metadata',
      () async {
        final goPlusTrack = <String, dynamic>{
          'id': 278493021,
          'kind': 'track',
          'title': 'Pink + White',
          'permalink_url': 'https://soundcloud.com/frank-ocean/pink-white',
          'policy': 'SNIP',
          'access': 'preview',
          'streamable': true,
          'duration': 30000, // 30s Go+ preview!
          'full_duration': 184000, // real 3:04 track duration
          'artwork_url': 'https://i1.sndcdn.com/artworks-abc-large.jpg',
          'release_date': '2016-08-20T00:00:00Z',
          'user': {'id': 999, 'username': 'Blonded'},
          'publisher_metadata': {
            'artist': 'Frank Ocean',
            'album_title': 'Blonde',
          },
          'media': {
            'transcodings': [
              {
                'url':
                    'https://api-v2.soundcloud.com/media/soundcloud:tracks:278493021/preview/progressive',
                'snipped': true,
                'format': {
                  'protocol': 'progressive',
                  'mime_type': 'audio/mpeg',
                },
              },
            ],
          },
        };

        final dio = Dio()
          ..httpClientAdapter = _MapHttpAdapter((opts) {
            if (opts.path.contains('/resolve') ||
                opts.path.contains('/tracks/278493021')) {
              return goPlusTrack;
            }
            return 'client_id:"test-client-id"';
          });

        final ytVideo = _video(
          id: 'uzS3WG6__G4',
          title: 'Pink + White',
          author: 'Frank Ocean - Topic',
          duration: const Duration(seconds: 185),
        );
        final youtube = _FakeYoutubeSource(videos: [ytVideo]);
        final sc = SoundcloudTrackSource(
          dio: dio,
          youtube: youtube,
          fallbackSearchSpacing: Duration.zero,
        );

        final resolved = await sc.resolve(
          'https://soundcloud.com/frank-ocean/pink-white',
        );

        expect(resolved.tracks, hasLength(1));
        final preview = resolved.firstTrack;
        expect(preview.source, SourceType.soundcloud);
        expect(preview.title, 'Pink + White');
        expect(preview.artist, 'Frank Ocean');
        expect(preview.album, 'Blonde');
        expect(preview.duration, const Duration(milliseconds: 184000));
        expect(preview.media, isNotNull);
        expect(preview.media!.type, SourceType.youtube);
        expect(preview.media!.id, 'uzS3WG6__G4');

        // Content identity uses the matched YouTube upload, never claiming
        // SoundCloud's own Go+ recording id for shared contribution.
        const identity = Sha256TrackContentIdentityService();
        expect(await identity.createFor(preview), 'youtube:uzS3WG6__G4');

        // Downloading delegates to YouTube seamlessly.
        final path = await sc.download(preview);
        expect(path, 'yt_uzS3WG6__G4.m4a');
        expect(youtube.downloadedPreviews.single.title, 'Pink + White');
      },
    );

    test(
      'resolves mixed SoundCloud playlist preserving order for free and Go+ tracks',
      () async {
        final freeTrack = <String, dynamic>{
          'id': 101,
          'kind': 'track',
          'title': 'Free Beat',
          'permalink_url': 'https://soundcloud.com/indie/free-beat',
          'policy': 'ALLOW',
          'streamable': true,
          'duration': 120000,
          'user': {'id': 10, 'username': 'Indie'},
          'media': {
            'transcodings': [
              {
                'url':
                    'https://api-v2.soundcloud.com/media/soundcloud:tracks:101/stream/progressive',
                'snipped': false,
                'format': {
                  'protocol': 'progressive',
                  'mime_type': 'audio/mpeg',
                },
              },
            ],
          },
        };
        final blockedTrack = <String, dynamic>{
          'id': 202,
          'kind': 'track',
          'title': 'Nights',
          'permalink_url': 'https://soundcloud.com/frank-ocean/nights',
          'policy': 'BLOCK',
          'access': 'blocked',
          'streamable': false,
          'duration': 307000,
          'full_duration': 307000,
          'user': {'id': 999, 'username': 'Frank Ocean'},
          'media': {'transcodings': const []},
        };

        final dio = Dio()
          ..httpClientAdapter = _MapHttpAdapter((opts) {
            if (opts.path.contains('/resolve')) {
              return {
                'id': 555,
                'kind': 'playlist',
                'title': 'Late Night Drive',
                'tracks': [freeTrack, blockedTrack],
              };
            }
            return 'client_id:"test-client-id"';
          });

        final youtube = _FakeYoutubeSource(
          videos: [
            _video(
              id: 'r4l9bFqgMaQ',
              title: 'Nights',
              author: 'Frank Ocean - Topic',
              duration: const Duration(seconds: 307),
            ),
          ],
        );
        final sc = SoundcloudTrackSource(
          dio: dio,
          youtube: youtube,
          fallbackSearchSpacing: Duration.zero,
        );

        final resolved = await sc.resolve(
          'https://soundcloud.com/user/sets/late-night-drive',
        );

        expect(resolved.issues, isEmpty);
        expect(resolved.tracks.map((t) => t.title).toList(), [
          'Free Beat',
          'Nights',
        ]);
        expect(resolved.tracks[0].media, isNull);
        expect(resolved.tracks[1].media?.type, SourceType.youtube);
        expect(resolved.tracks[1].media?.id, 'r4l9bFqgMaQ');
      },
    );
  });

  group('DownloadWorker bidirectional cross-source fallback', () {
    test(
      'falls back SoundCloud -> YouTube when SoundCloud download fails',
      () async {
        final track = Track(
          id: 'sc-1',
          title: 'Pink + White',
          artists: const [Artist(id: 'a1', name: 'Frank Ocean')],
          duration: const Duration(seconds: 184),
          source: const Source(
            type: SourceType.soundcloud,
            originalUrl: 'https://soundcloud.com/frank-ocean/pink-white',
            isAvailable: true,
          ),
          addedAt: DateTime.utc(2026),
        );
        const ytFallback = TrackPreview(
          id: 'uzS3WG6__G4',
          title: 'Pink + White',
          artist: 'Frank Ocean',
          source: SourceType.youtube,
          originalUrl: 'https://www.youtube.com/watch?v=uzS3WG6__G4',
          urlFile: '',
        );
        final fakeYt = _FakeYoutubeSource();
        final fakeSc = _FailingSoundcloudWithFallback(fallback: ytFallback);
        final repo = _SingleTaskDownloadRepo(
          DownloadTrackTask(
            trackId: 'sc-1',
            originalUrl: 'https://soundcloud.com/frank-ocean/pink-white',
            status: DownloadStatus.queued,
            createdAt: DateTime.utc(2026),
          ),
        );
        final completion = _RecordingCompletionRepo();
        final worker = DownloadWorker(
          downloadRepository: repo,
          trackResolver: TrackSourceResolver([fakeSc, fakeYt]),
          completeDownload: CompleteTrackDownloadUseCase(completion),
          trackRepository: _SingleTrackRepo(track),
        );

        final running = worker.startProcessing();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await worker.stop();
        await running;

        expect(repo.failedCode, isNull);
        expect(completion.completedTrackId, 'sc-1');
        expect(completion.completedPath, 'yt_uzS3WG6__G4.m4a');
        expect(completion.completedMedia?.type, SourceType.youtube);
        expect(completion.completedMedia?.id, 'uzS3WG6__G4');
      },
    );

    test(
      'falls back direct YouTube -> SoundCloud when YouTube hits bot check',
      () async {
        final track = Track(
          id: 'dQw4w9WgXcQ',
          title: 'Self Control',
          artists: const [Artist(id: 'a1', name: 'Frank Ocean')],
          duration: const Duration(seconds: 249),
          source: const Source(
            type: SourceType.youtube,
            originalUrl: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
            isAvailable: true,
          ),
          addedAt: DateTime.utc(2026),
        );
        final okSc = _OkSoundcloudSource();
        final failingYt = _FailingYoutubeSource();
        final spotifyFallback = SpotifyTrackSource(
          youtube: failingYt,
          soundcloud: okSc,
          soundcloudSearch: (_) async => [
            const TrackPreview(
              id: 'sc-999',
              title: 'Self Control',
              artist: 'Frank Ocean',
              duration: Duration(seconds: 250),
              source: SourceType.soundcloud,
              originalUrl: 'https://soundcloud.com/reupload/self-control',
              urlFile: '',
            ),
          ],
        );
        final repo = _SingleTaskDownloadRepo(
          DownloadTrackTask(
            trackId: 'dQw4w9WgXcQ',
            originalUrl: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
            status: DownloadStatus.queued,
            createdAt: DateTime.utc(2026),
          ),
        );
        final completion = _RecordingCompletionRepo();
        final worker = DownloadWorker(
          downloadRepository: repo,
          trackResolver: TrackSourceResolver([
            failingYt,
            okSc,
            spotifyFallback,
          ]),
          completeDownload: CompleteTrackDownloadUseCase(completion),
          trackRepository: _SingleTrackRepo(track),
        );

        final running = worker.startProcessing();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await worker.stop();
        await running;

        expect(repo.failedCode, isNull);
        expect(completion.completedTrackId, 'dQw4w9WgXcQ');
        expect(completion.completedPath, 'sc_sc-999.mp3');
        expect(completion.completedMedia?.type, SourceType.soundcloud);
        expect(completion.completedMedia?.id, 'sc-999');
      },
    );
  });
}
