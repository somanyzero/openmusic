import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/usecases/search_use_case.dart';
import 'package:owlsonic/layers/presentation/shared/models/ui_error.dart';

part 'search_event.dart';
part 'search_state.dart';

class SearchBloc extends Bloc<SearchEvent, SearchState> {
  final SearchUseCase searchUseCase;
  int _requestGeneration = 0;

  SearchBloc({required this.searchUseCase}) : super(const SearchInitial()) {
    on<SearchLocalEvent>(_onSearchLocal);
    on<SearchExternalEvent>(_onSearchExternal);
    on<LoadMoreSearchEvent>(_onLoadMore);
    on<ClearSearchEvent>(_onClearSearch);
  }

  Future<void> _onSearchLocal(
    SearchLocalEvent event,
    Emitter<SearchState> emit,
  ) async {
    final query = event.query.trim();
    if (query.isEmpty) {
      _requestGeneration++;
      emit(const SearchInitial());
      return;
    }

    if (event.offset > 0) {
      final currentState = state;
      if (currentState is! SearchLoaded ||
          !currentState.isLocal ||
          !currentState.hasMore ||
          currentState.loadingMore) {
        return;
      }
      if (currentState.query.isNotEmpty && currentState.query != query) {
        return;
      }
      final generation = ++_requestGeneration;
      emit(currentState.copyWith(loadingMore: true));
      try {
        final result = await searchUseCase.searchLocal(
          query,
          offset: event.offset,
        );
        if (generation != _requestGeneration || isClosed) return;
        final latestState = state;
        final existing =
            latestState is SearchLoaded &&
                latestState.isLocal &&
                latestState.query == query
            ? latestState.tracks
            : currentState.tracks;
        final merged = _dedupeTracks([...existing, ...result.tracks]);
        emit(
          SearchLoaded(
            tracks: merged,
            isLocal: true,
            hasMore: result.hasMore,
            currentOffset: result.offset,
            query: query,
            loadingMore: false,
            nextOffset: result.offset + result.tracks.length,
          ),
        );
      } catch (e, stackTrace) {
        if (generation != _requestGeneration || isClosed) return;
        final latestState = state;
        if (latestState is SearchLoaded && latestState.loadingMore) {
          emit(latestState.copyWith(loadingMore: false));
        } else {
          emit(
            SearchError(
              UiError.fromException(e, stackTrace, operation: 'search.local'),
            ),
          );
        }
      }
      return;
    }

    final generation = ++_requestGeneration;
    emit(const SearchLoading());

    try {
      final result = await searchUseCase.searchLocal(query, offset: 0);
      if (generation != _requestGeneration || isClosed) return;

      emit(
        SearchLoaded(
          tracks: _dedupeTracks(result.tracks),
          isLocal: true,
          hasMore: result.hasMore,
          currentOffset: result.offset,
          query: query,
          loadingMore: false,
          nextOffset: result.offset + result.tracks.length,
        ),
      );
    } catch (e, stackTrace) {
      if (generation != _requestGeneration || isClosed) return;
      emit(
        SearchError(
          UiError.fromException(e, stackTrace, operation: 'search.local'),
        ),
      );
    }
  }

  Future<void> _onSearchExternal(
    SearchExternalEvent event,
    Emitter<SearchState> emit,
  ) async {
    final query = event.query.trim();
    if (query.isEmpty) {
      _requestGeneration++;
      emit(const SearchInitial());
      return;
    }

    if (event.offset > 0) {
      await _loadMoreExternal(
        emit,
        explicitQuery: query,
        explicitOffset: event.offset,
      );
      return;
    }

    final generation = ++_requestGeneration;
    emit(const SearchLoading());

    try {
      final newResults = await searchUseCase.searchExternal(query, offset: 0);
      if (generation != _requestGeneration || isClosed) return;

      final deduped = dedupePreviews(newResults);
      final soundcloudCount = newResults
          .where((p) => p.source.name == 'soundcloud')
          .length;
      final pageStep = soundcloudCount > 0
          ? soundcloudCount
          : newResults.length;

      emit(
        SearchLoaded(
          trackPreviews: deduped,
          isLocal: false,
          hasMore: soundcloudCount >= SearchUseCase.pageSize,
          currentOffset: 0,
          query: query,
          loadingMore: false,
          nextOffset: pageStep,
        ),
      );
    } catch (e, stackTrace) {
      if (generation != _requestGeneration || isClosed) return;
      emit(
        SearchError(
          UiError.fromException(e, stackTrace, operation: 'search.external'),
        ),
      );
    }
  }

  Future<void> _onLoadMore(
    LoadMoreSearchEvent event,
    Emitter<SearchState> emit,
  ) async {
    await _loadMoreExternal(emit);
  }

  Future<void> _loadMoreExternal(
    Emitter<SearchState> emit, {
    String? explicitQuery,
    int? explicitOffset,
  }) async {
    final currentState = state;
    if (currentState is! SearchLoaded ||
        currentState.loadingMore ||
        !currentState.hasMore ||
        currentState.isLocal) {
      return;
    }

    final query = (explicitQuery ?? currentState.query).trim();
    if (query.isEmpty) return;
    if (currentState.query.isNotEmpty && currentState.query != query) {
      return;
    }

    final offset = explicitOffset ?? currentState.nextOffset;
    final generation = ++_requestGeneration;
    emit(currentState.copyWith(query: query, loadingMore: true));

    try {
      final newResults = await searchUseCase.searchExternal(
        query,
        offset: offset,
      );
      if (generation != _requestGeneration || isClosed) return;

      final latestState = state;
      final existing =
          latestState is SearchLoaded &&
              !latestState.isLocal &&
              (latestState.query.isEmpty || latestState.query == query)
          ? latestState.trackPreviews
          : currentState.trackPreviews;
      final merged = dedupePreviews([...existing, ...newResults]);
      final soundcloudCount = newResults
          .where((p) => p.source.name == 'soundcloud')
          .length;
      final pageStep = soundcloudCount > 0
          ? soundcloudCount
          : newResults.length;

      emit(
        SearchLoaded(
          trackPreviews: merged,
          isLocal: false,
          hasMore: soundcloudCount >= SearchUseCase.pageSize,
          currentOffset: offset,
          query: query,
          loadingMore: false,
          nextOffset: offset + pageStep,
        ),
      );
    } catch (e, stackTrace) {
      if (generation != _requestGeneration || isClosed) return;
      final latestState = state;
      if (latestState is SearchLoaded && latestState.loadingMore) {
        emit(latestState.copyWith(loadingMore: false));
      } else {
        emit(
          SearchError(
            UiError.fromException(e, stackTrace, operation: 'search.external'),
          ),
        );
      }
    }
  }

  Future<void> _onClearSearch(
    ClearSearchEvent event,
    Emitter<SearchState> emit,
  ) async {
    _requestGeneration++;
    emit(const SearchInitial());
  }

  static List<Track> _dedupeTracks(List<Track> tracks) {
    final seen = <String>{};
    return [
      for (final track in tracks)
        if (seen.add(track.id)) track,
    ];
  }
}

/// One row per song identity: the same provider song returned twice (paging
/// overlap, a re-listed upload) appears once, in its first position. Songs of
/// different sources with the same title stay separate: they are different
/// recordings.
List<TrackPreview> dedupePreviews(List<TrackPreview> previews) {
  final seen = <String>{};
  return [
    for (final p in previews)
      if (seen.add('${p.source.name}:${p.id}')) p,
  ];
}
