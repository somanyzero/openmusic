import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/ingestion/post_download_actions.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

void main() {
  final providerTrack = Track(
    id: 'youtube-video-id',
    contentIdentity: 'youtube:youtube-video-id',
    title: 'Song',
    artists: const [],
    duration: const Duration(minutes: 3),
    source: const Source(
      type: SourceType.youtube,
      originalUrl: 'https://youtu.be/youtube-video-id',
    ),
    addedAt: DateTime.utc(2026),
    filePath: 'song.m4a',
  );

  test(
    'queues the original provider identity before cloud rekeys the track',
    () async {
      Track? localTrack = providerTrack;
      final calls = <String>[];
      final actions = PostDownloadActions(
        loadTrack: (id) async {
          calls.add('load:$id');
          return localTrack;
        },
        contribute: (track) async {
          calls.add('contribute:${track.contentIdentity}');
        },
        uploadToLibrary: (id) async {
          calls.add('upload:$id');
          localTrack = null;
        },
      );

      await actions.run(providerTrack.id);

      expect(calls, [
        'load:youtube-video-id',
        'contribute:youtube:youtube-video-id',
        'upload:youtube-video-id',
      ]);
    },
  );

  test('a missing track still reaches the cloud upload path once', () async {
    final calls = <String>[];
    final actions = PostDownloadActions(
      loadTrack: (id) async => null,
      contribute: (_) async => calls.add('contribute'),
      uploadToLibrary: (id) async => calls.add('upload:$id'),
    );

    await actions.run('missing');

    expect(calls, ['upload:missing']);
  });

  test('a failed contribution does not prevent the personal upload', () async {
    final calls = <String>[];
    final actions = PostDownloadActions(
      loadTrack: (_) async => providerTrack,
      contribute: (_) async => throw StateError('sharing unavailable'),
      uploadToLibrary: (id) async => calls.add('upload:$id'),
    );

    await actions.run(providerTrack.id);

    expect(calls, ['upload:youtube-video-id']);
  });
}
