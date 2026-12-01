import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/presentation/features/account/bloc/cloud_session_cubit.dart';
import 'package:owlsonic/layers/presentation/features/cloud_status/cloud_status_cubit.dart';
import 'package:owlsonic/layers/presentation/features/history/bloc/history/history_bloc.dart';
import 'package:owlsonic/layers/presentation/features/home/ui/home_screen.dart';
import 'package:owlsonic/layers/presentation/features/player/bloc/player/player_bloc.dart';
import 'package:owlsonic/layers/presentation/features/playlist/bloc/playlist/playlist_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';
import 'package:owlsonic/layers/presentation/features/wave/bloc/wave_readiness_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/music_analysis_status/music_analysis_status_cubit.dart';

import 'support/ux_harness.dart';

void main() {
  useTestLocalization();

  Future<List<String>> pumpHome(
    WidgetTester tester, {
    List<Track> tracks = const [],
  }) async {
    final visited = <String>[];
    final cloud = await CloudStatusRig.create(signedIn: false);
    addTearDown(cloud.dispose);
    final readiness = WaveReadinessCubit(repository: FakeMoodRepository([]));
    addTearDown(readiness.close);
    await readiness.initialize();
    await pumpApp(
      tester,
      router: GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const HomeScreen()),
          for (final name in [
            AppRouterNames.catalog,
            AppRouterNames.search,
            AppRouterNames.account,
          ])
            GoRoute(
              path: '/$name',
              name: name,
              builder: (_, _) {
                visited.add(name);
                return Scaffold(appBar: AppBar(), body: Text('page:$name'));
              },
            ),
        ],
      ),
      providers: [
        BlocProvider<TrackBloc>.value(value: FakeTrackBloc(tracks)),
        BlocProvider<HistoryBloc>.value(value: FakeHistoryBloc()),
        BlocProvider<PlaylistBloc>.value(value: FakePlaylistBloc()),
        BlocProvider<PlayerBloc>.value(value: RecordingPlayerBloc()),
        BlocProvider<MusicAnalysisStatusCubit>.value(
          value: FakeAnalysisCubit(),
        ),
        BlocProvider<CloudSessionCubit>.value(
          value: FakeSessionCubit(signedIn: false),
        ),
        BlocProvider<CloudStatusCubit>.value(value: cloud.cubit),
        BlocProvider<WaveReadinessCubit>.value(value: readiness),
      ],
    );
    return visited;
  }

  testWidgets('empty Home offers Explore music, which opens the catalog', (
    tester,
  ) async {
    final visited = await pumpHome(tester);
    expect(find.text('Explore music'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-explore-music')));
    await tester.pumpAndSettle();
    expect(visited, [AppRouterNames.catalog]);
  });

  testWidgets('Home with a library keeps its sections and the entry', (
    tester,
  ) async {
    final visited = await pumpHome(
      tester,
      tracks: [localTrack('a', 'First song', addedAt: DateTime(2026, 1, 2))],
    );
    expect(find.byKey(const ValueKey('home-explore-music')), findsOneWidget);
    expect(find.byKey(const ValueKey('home-library-hero')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-search-button')));
    await tester.pumpAndSettle();
    expect(visited, [AppRouterNames.search]);
  });
}
