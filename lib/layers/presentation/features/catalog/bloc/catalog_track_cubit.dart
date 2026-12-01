import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';

class CatalogTrackState extends Equatable {
  const CatalogTrackState({this.track, this.loading = false, this.failure});

  final CatalogTrack? track;
  final bool loading;
  final CatalogFailureKind? failure;

  @override
  List<Object?> get props => [track, loading, failure];
}

/// Catalog track details. Read-only: opening a result never imports it,
/// uploads anything or touches the library. [seed] (the search row) is shown
/// immediately while the full record loads.
class CatalogTrackCubit extends Cubit<CatalogTrackState> {
  CatalogTrackCubit({
    required CatalogRepository repository,
    required this.id,
    CatalogTrack? seed,
  }) : _repository = repository,
       super(CatalogTrackState(track: seed, loading: true));

  final CatalogRepository _repository;
  final String id;
  int _requestGeneration = 0;

  Future<void> load() async {
    if (isClosed) return;
    final generation = ++_requestGeneration;
    emit(CatalogTrackState(track: state.track, loading: true));
    try {
      final track = await _repository.track(id);
      if (generation != _requestGeneration || isClosed) return;
      emit(CatalogTrackState(track: track));
    } on CatalogException catch (error) {
      if (generation != _requestGeneration || isClosed) return;
      // An unknown id must not keep showing the stale search row.
      emit(
        CatalogTrackState(
          track: error.kind == CatalogFailureKind.trackNotFound
              ? null
              : state.track,
          failure: error.kind,
        ),
      );
    } catch (_) {
      if (generation != _requestGeneration || isClosed) return;
      emit(
        CatalogTrackState(
          track: state.track,
          failure: CatalogFailureKind.server,
        ),
      );
    }
  }

  @override
  Future<void> close() {
    _requestGeneration++;
    return super.close();
  }
}
