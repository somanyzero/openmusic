import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/domain/entities/statistic.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/presentation/features/history/bloc/history/history_bloc.dart';
import 'package:owlsonic/layers/presentation/features/history/ui/history_screen.dart';
import 'package:owlsonic/layers/presentation/features/statistic/bloc/statistic/statistic_bloc.dart';

import 'support/ux_harness.dart';

class _History implements HistoryBloc {
  @override
  HistoryState get state => const HistoryLoaded(tracks: []);
  @override
  Stream<HistoryState> get stream => const Stream.empty();
  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Statistics implements StatisticBloc {
  final events = <StatisticEvent>[];
  @override
  StatisticState get state => const StatisticsLoaded(
    Statistic(
      totalTracks: 7,
      totalTime: Duration(minutes: 94),
      uniqueArtists: 3,
      bySource: {SourceType.youtube: 4, SourceType.soundcloud: 3},
      period: StatsPeriod.twoWeeks,
    ),
  );
  @override
  Stream<StatisticState> get stream => const Stream.empty();
  @override
  void add(StatisticEvent event) => events.add(event);
  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  useTestLocalization();
  testWidgets(
    'History shows measured values and changing period requests a new aggregate',
    (tester) async {
      final statistics = _Statistics();
      await pumpApp(
        tester,
        providers: [
          BlocProvider<HistoryBloc>.value(value: _History()),
          BlocProvider<StatisticBloc>.value(value: statistics),
        ],
        home: const HistoryScreen(),
      );
      expect(
        find.text('7 tracks · 3 artists · 94 minutes listened'),
        findsOneWidget,
      );
      expect(find.text('YouTube: 4'), findsOneWidget);
      expect(find.text('SoundCloud: 3'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('statistics-period')));
      await tester.pump();
      await tester.tap(find.text('30 days').last);
      await tester.pump();
      expect(
        statistics.events.single,
        isA<ChangePeriodEvent>().having(
          (event) => event.period,
          'period',
          StatsPeriod.month,
        ),
      );
    },
  );
}
