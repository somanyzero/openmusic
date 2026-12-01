part of 'statistic_bloc.dart';

sealed class StatisticState extends Equatable {
  const StatisticState();

  @override
  List<Object?> get props => const [];
}

final class StatisticInitial extends StatisticState {}

class StatisticsLoading extends StatisticState {
  final StatsPeriod period;
  const StatisticsLoading(this.period);

  @override
  List<Object?> get props => [period];
}

class StatisticsLoaded extends StatisticState {
  final Statistic statistics;
  const StatisticsLoaded(this.statistics);

  @override
  List<Object?> get props => [statistics];
}

class StatisticsError extends StatisticState {
  final UiError error;
  const StatisticsError(this.error);

  @override
  List<Object?> get props => [error];
}
