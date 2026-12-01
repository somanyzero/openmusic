import 'dart:async';
import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/statistic.dart';
import 'package:owlsonic/layers/domain/usecases/get_statistic_use_case.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';

part 'statistic_event.dart';
part 'statistic_state.dart';

class StatisticBloc extends Bloc<StatisticEvent, StatisticState> {
  final GetStatisticsUseCase getStatistics;
  StreamSubscription<void>? _statisticChangesSubscription;
  int _loadGeneration = 0;

  StatisticBloc({
    required this.getStatistics,
    required Stream<void> statisticChangesStream,
  }) : super(StatisticInitial()) {
    _statisticChangesSubscription = statisticChangesStream
        .skip(1)
        .listen(
          (_) {
            if (isClosed) return;
            final period = switch (state) {
              StatisticsLoading(:final period) => period,
              StatisticsLoaded(:final statistics) => statistics.period,
              _ => StatsPeriod.twoWeeks,
            };
            add(LoadStatisticEvent(period, silent: true));
          },
          onError: (error, stackTrace) {
            AppLogger.warning(
              '[StatisticBloc] Stream error: $error, stackTrace: $stackTrace',
              operation: 'statistics.watch',
            );
            if (!isClosed) add(_StatisticStreamErrored(error, stackTrace));
          },
        );
    on<LoadStatisticEvent>(_onLoad);
    on<ChangePeriodEvent>(_onChangePeriod);
    on<_StatisticStreamErrored>((e, emit) {
      emit(
        StatisticsError(
          UiError.fromException(
            e.error,
            e.stackTrace,
            operation: 'statistics.watch',
          ),
        ),
      );
    });
  }

  @override
  Future<void> close() async {
    await _statisticChangesSubscription?.cancel();
    return super.close();
  }

  Future<void> _onLoad(
    LoadStatisticEvent e,
    Emitter<StatisticState> emit,
  ) async {
    final generation = ++_loadGeneration;
    final current = state;
    final keepVisible =
        e.silent &&
        current is StatisticsLoaded &&
        current.statistics.period == e.period;
    if (!keepVisible) {
      emit(StatisticsLoading(e.period));
    }
    try {
      final stats = await getStatistics.execute(e.period);
      if (generation != _loadGeneration) return;
      emit(StatisticsLoaded(stats));
    } catch (err, stackTrace) {
      if (generation != _loadGeneration) return;
      if (keepVisible) {
        unawaited(
          AppLogger.warning(
            '[StatisticBloc] Silent refresh failed: $err',
            operation: 'statistics.refresh',
            error: err,
            stackTrace: stackTrace,
          ),
        );
        return;
      }
      emit(
        StatisticsError(
          UiError.fromException(err, stackTrace, operation: 'statistics.load'),
        ),
      );
    }
  }

  Future<void> _onChangePeriod(
    ChangePeriodEvent e,
    Emitter<StatisticState> emit,
  ) => _onLoad(LoadStatisticEvent(e.period), emit);
}
