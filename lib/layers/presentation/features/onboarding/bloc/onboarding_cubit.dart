import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/layers/presentation/features/onboarding/onboarding_store.dart';

class OnboardingState extends Equatable {
  final bool isReady;
  final bool isCompleted;

  const OnboardingState({required this.isReady, required this.isCompleted});

  @override
  List<Object?> get props => [isReady, isCompleted];
}

class OnboardingCubit extends Cubit<OnboardingState> {
  OnboardingCubit(this._store)
    : super(const OnboardingState(isReady: false, isCompleted: false));

  final OnboardingStore _store;

  Future<void> initialize() async {
    try {
      final completed = await _store.load();
      if (!isClosed) {
        emit(OnboardingState(isReady: true, isCompleted: completed));
      }
    } catch (_) {
      if (!isClosed) {
        emit(const OnboardingState(isReady: true, isCompleted: false));
      }
    }
  }

  Future<void> completeOnboarding() async {
    try {
      await _store.save(true);
    } catch (_) {}
    if (!isClosed) {
      emit(const OnboardingState(isReady: true, isCompleted: true));
    }
  }
}
