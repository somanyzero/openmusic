import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/domain/entities/lyrics_resolution_state.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/entities/track_lyrics.dart';
import 'package:owlsonic/layers/domain/repositories/track_lyrics_repository.dart';
import 'package:owlsonic/layers/domain/services/synced_lyrics_timeline.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/lyrics/player_lyrics_cubit.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/player/ui/widgets/player_lyrics_view.dart';

import 'support/ux_harness.dart';

class _MemoryTrackLyricsRepository implements TrackLyricsRepository {
  final Map<String, TrackLyrics> _byTrack = {};
  final Map<String, LyricsResolutionState> _resolutionByTrack = {};

  @override
  Future<TrackLyrics?> getForTrack(String trackId) async => _byTrack[trackId];

  @override
  Future<void> save(TrackLyrics lyrics) async {
    _byTrack[lyrics.trackId] = lyrics;
  }

  @override
  Future<LyricsResolutionState?> getResolutionState(String trackId) async =>
      _resolutionByTrack[trackId];

  @override
  Future<void> saveResolutionState(LyricsResolutionState state) async {
    _resolutionByTrack[state.trackId] = state;
  }

  @override
  Future<void> deleteForTrack(String trackId) async {
    _byTrack.remove(trackId);
    _resolutionByTrack.remove(trackId);
  }
}

final _sampleHash = 'a' * 64;

TrackLyrics _lyrics(
  String trackId, {
  String plain = '',
  String? synced,
  bool instrumental = false,
  LyricsSource source = LyricsSource.lrclib,
}) {
  final now = DateTime.utc(2026, 10, 1);
  return TrackLyrics(
    trackId: trackId,
    source: source,
    plainText: plain.isNotEmpty
        ? plain
        : (synced != null ? 'Lyrics' : (instrumental ? '' : 'Lyrics')),
    syncedText: synced,
    contentHash: _sampleHash,
    isInstrumental: instrumental,
    fetchedAt: now,
    updatedAt: now,
  );
}

LyricsResolutionState _resolution(
  String trackId,
  LyricsResolutionStatus status,
) => LyricsResolutionState(
  trackId: trackId,
  status: status,
  updatedAt: DateTime.utc(2026, 10, 1),
);

void main() {
  useTestLocalization();

  group('SyncedLyricsTimeline', () {
    test(
      'parses centiseconds, milliseconds, multi-stamps, and positive/negative offsets',
      () {
        const raw = '''
[ar:Owl Artist]
[offset:+500]
[00:00.20]Clamped intro
[00:10.50][00:30.00]Chorus line
[00:20.050]Verse line
[00:40]Outro
''';
        final timeline = SyncedLyricsTimeline.tryParse(raw);
        expect(timeline, isNotNull);
        expect(
          timeline!.lines
              .map((l) => (l.timestamp.inMilliseconds, l.text))
              .toList(),
          [
            (0, 'Clamped intro'), // 200ms - 500ms clamped to 0ms
            (10000, 'Chorus line'), // 10500ms - 500ms
            (19550, 'Verse line'), // 20050ms - 500ms
            (29500, 'Chorus line'), // 30000ms - 500ms
            (39500, 'Outro'), // 40000ms - 500ms
          ],
        );

        final delayed = SyncedLyricsTimeline.tryParse(
          '[offset:-500]\n[00:01.00]Delayed',
        );
        expect(delayed!.lines.single.timestamp.inMilliseconds, 1500);

        expect(timeline.activeIndexAt(const Duration(milliseconds: 0)), 0);
        expect(timeline.activeIndexAt(const Duration(milliseconds: 9999)), 0);
        expect(timeline.activeIndexAt(const Duration(milliseconds: 10000)), 1);
        expect(timeline.activeIndexAt(const Duration(milliseconds: 25000)), 2);
        expect(timeline.activeIndexAt(const Duration(minutes: 2)), 4);
      },
    );

    test(
      'returns -1 before the first timestamp and null when no timed text lines exist',
      () {
        final timeline = SyncedLyricsTimeline.tryParse('[00:05.00]First line');
        expect(timeline, isNotNull);
        expect(timeline!.activeIndexAt(const Duration(seconds: 4)), -1);
        expect(timeline.activeIndexAt(const Duration(seconds: 5)), 0);

        expect(
          SyncedLyricsTimeline.tryParse('[ar:Only tags]\n[ti:Song]'),
          isNull,
        );
        expect(
          SyncedLyricsTimeline.tryParse('Plain unsynced text\nLine 2'),
          isNull,
        );
        expect(SyncedLyricsTimeline.tryParse(null), isNull);
      },
    );
  });

  group('PlayerLyricsCubit', () {
    test(
      'loads cached synced lyrics immediately without invoking on-demand resolver',
      () async {
        final repo = _MemoryTrackLyricsRepository();
        await repo.save(
          _lyrics('t1', synced: '[00:01.00]Hello\n[00:04.00]World'),
        );
        var resolverCalls = 0;
        final cubit = PlayerLyricsCubit(
          repository: repo,
          resolveTrack: (trackId) async {
            resolverCalls++;
            return _resolution(trackId, LyricsResolutionStatus.notFound);
          },
        );
        addTearDown(cubit.close);

        await cubit.loadForTrack(localTrack('t1', 'Song'));
        expect(resolverCalls, 0);
        expect(cubit.state.status, PlayerLyricsStatus.ready);
        expect(cubit.state.isSynced, isTrue);
        expect(cubit.state.timeline!.lines.length, 2);
      },
    );

    test(
      'resolves on cache miss and discards stale responses when track changes',
      () async {
        final repo = _MemoryTrackLyricsRepository();
        final slowFirst = Completer<LyricsResolutionState>();
        final cubit = PlayerLyricsCubit(
          repository: repo,
          resolveTrack: (trackId) async {
            if (trackId == 't1') {
              final outcome = await slowFirst.future;
              await repo.save(_lyrics('t1', plain: 'Stale lyrics'));
              return outcome;
            }
            await repo.save(_lyrics('t2', plain: 'Fresh track two'));
            return _resolution(trackId, LyricsResolutionStatus.found);
          },
        );
        addTearDown(cubit.close);

        final firstLoad = cubit.loadForTrack(localTrack('t1', 'First'));
        await Future<void>.delayed(Duration.zero);
        expect(cubit.state.status, PlayerLyricsStatus.loading);

        await cubit.loadForTrack(localTrack('t2', 'Second'));
        expect(cubit.state.trackId, 't2');
        expect(cubit.state.status, PlayerLyricsStatus.ready);
        expect(cubit.state.plainLines, ['Fresh track two']);

        slowFirst.complete(_resolution('t1', LyricsResolutionStatus.found));
        await firstLoad;

        expect(cubit.state.trackId, 't2');
        expect(cubit.state.plainLines, ['Fresh track two']);
      },
    );

    test(
      'distinguishes instrumental, virtual tracks, and retryable failures',
      () async {
        final repo = _MemoryTrackLyricsRepository();
        await repo.save(_lyrics('inst', instrumental: true));
        var shouldFail = true;
        final cubit = PlayerLyricsCubit(
          repository: repo,
          resolveTrack: (trackId) async {
            if (shouldFail) throw StateError('network down');
            await repo.save(_lyrics(trackId, plain: 'Recovered line'));
            return _resolution(trackId, LyricsResolutionStatus.found);
          },
        );
        addTearDown(cubit.close);

        await cubit.loadForTrack(localTrack('inst', 'Inst'));
        expect(cubit.state.status, PlayerLyricsStatus.instrumental);

        final sharedTrack = const SharedPlayable.asset(
          assetId: 'asset-1',
          title: 'Shared Song',
        ).toTrack();
        await cubit.loadForTrack(sharedTrack);
        expect(cubit.state.status, PlayerLyricsStatus.unavailableForSource);

        await cubit.loadForTrack(localTrack('net', 'Net Song'));
        expect(cubit.state.status, PlayerLyricsStatus.failed);

        shouldFail = false;
        await cubit.loadForTrack(
          localTrack('net', 'Net Song'),
          forceRetry: true,
        );
        expect(cubit.state.status, PlayerLyricsStatus.ready);
        expect(cubit.state.plainLines, ['Recovered line']);
      },
    );
  });

  group('PlayerLyricsPane widget', () {
    testWidgets(
      'tapping a synced lyric line seeks playback to that timestamp',
      (tester) async {
        final repo = _MemoryTrackLyricsRepository();
        final track = localTrack('t1', 'Timed Song');
        await repo.save(
          _lyrics(
            't1',
            synced: '[00:02.00]Opening verse\n[00:12.50]Target chorus',
            source: LyricsSource.embedded,
          ),
        );
        final lyricsCubit = PlayerLyricsCubit(repository: repo);
        addTearDown(lyricsCubit.close);
        await lyricsCubit.loadForTrack(track);

        final playerBloc = RecordingPlayerBloc(
          PlayerState(
            currentTrack: track,
            queue: [track],
            queueItemIds: const ['q0'],
            currentIndex: 0,
            position: const Duration(seconds: 3),
            duration: const Duration(minutes: 3),
          ),
        );
        addTearDown(playerBloc.close);

        await pumpApp(
          tester,
          providers: [BlocProvider<PlayerBloc>.value(value: playerBloc)],
          home: Scaffold(body: PlayerLyricsPane(cubit: lyricsCubit)),
        );
        await tester.pumpAndSettle();

        expect(find.text('Opening verse'), findsOneWidget);
        expect(find.text('Target chorus'), findsOneWidget);
        expect(find.text('Source: Audio file'), findsOneWidget);

        await tester.tap(find.text('Target chorus'));
        await tester.pump();

        final seek = playerBloc.events.single as PlayerSeeked;
        expect(seek.position, const Duration(milliseconds: 12500));
      },
    );
  });
}
