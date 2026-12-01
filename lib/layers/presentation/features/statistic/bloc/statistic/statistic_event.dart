part of 'statistic_bloc.dart';

sealed class StatisticEvent extends Equatable {
  const StatisticEvent();

  @override
  List<Object?> get props => const [];
}

class LoadStatisticEvent extends StatisticEvent {
  final StatsPeriod period;
  final bool silent;
  const LoadStatisticEvent(this.period, {this.silent = false});

  @override
  List<Object?> get props => [period, silent];
}

class ChangePeriodEvent extends StatisticEvent {
  final StatsPeriod period;
  const ChangePeriodEvent(this.period);

  @override
  List<Object?> get props => [period];
}

class _StatisticStreamErrored extends StatisticEvent {
  final Object error;
  final StackTrace stackTrace;
  const _StatisticStreamErrored(this.error, this.stackTrace);

  @override
  List<Object?> get props => [error, stackTrace];
}
