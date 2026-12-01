import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';

enum CatalogSearchStatus { idle, loading, loaded, failed }

class CatalogSearchState extends Equatable {
  const CatalogSearchState({
    this.query = '',
    this.type = CatalogSearchType.track,
    this.status = CatalogSearchStatus.idle,
    this.items = const [],
    this.nextCursor,
    this.hasMore = false,
    this.loadingMore = false,
    this.loadMoreFailed = false,
    this.providerStatus = const [],
    this.failure,
  });

  final String query;
  final CatalogSearchType type;
  final CatalogSearchStatus status;
  final List<CatalogItem> items;
  final String? nextCursor;
  final bool hasMore;
  final bool loadingMore;
  final bool loadMoreFailed;
  final List<CatalogProviderStatus> providerStatus;
  final CatalogFailureKind? failure;

  List<CatalogProviderStatus> get degradedProviders =>
      providerStatus.where((p) => p.isDegraded).toList(growable: false);

  CatalogSearchState copyWith({
    String? query,
    CatalogSearchType? type,
    CatalogSearchStatus? status,
    List<CatalogItem>? items,
    String? nextCursor,
    bool clearCursor = false,
    bool? hasMore,
    bool? loadingMore,
    bool? loadMoreFailed,
    List<CatalogProviderStatus>? providerStatus,
    CatalogFailureKind? failure,
    bool clearFailure = false,
  }) => CatalogSearchState(
    query: query ?? this.query,
    type: type ?? this.type,
    status: status ?? this.status,
    items: items ?? this.items,
    nextCursor: clearCursor ? null : nextCursor ?? this.nextCursor,
    hasMore: hasMore ?? this.hasMore,
    loadingMore: loadingMore ?? this.loadingMore,
    loadMoreFailed: loadMoreFailed ?? this.loadMoreFailed,
    providerStatus: providerStatus ?? this.providerStatus,
    failure: clearFailure ? null : failure ?? this.failure,
  );

  @override
  List<Object?> get props => [
    query,
    type,
    status,
    items,
    nextCursor,
    hasMore,
    loadingMore,
    loadMoreFailed,
    providerStatus,
    failure,
  ];
}

/// Global catalog search. Owns the query so it survives navigating to a
/// result and back. Every request carries a sequence number; a response that
/// is no longer the latest is dropped, never shown.
class CatalogSearchCubit extends Cubit<CatalogSearchState> {
  CatalogSearchCubit({
    required CatalogRepository repository,
    this.debounce = const Duration(milliseconds: 350),
    this.pageSize = 20,
  }) : _repository = repository,
       super(const CatalogSearchState());

  /// Backend bounds for `q` (`min_length=2`, `max_length=200`).
  static const minQueryLength = 2;
  static const maxQueryLength = 200;

  final CatalogRepository _repository;
  final Duration debounce;
  final int pageSize;

  Timer? _timer;
  int _generation = 0;

  /// Called on every keystroke; the request is issued after [debounce].
  void queryChanged(String raw) {
    if (isClosed) return;
    var query = raw.trim();
    if (query.length > maxQueryLength) {
      query = query.substring(0, maxQueryLength);
    }
    if (query == state.query && state.status != CatalogSearchStatus.idle) {
      return;
    }
    _timer?.cancel();
    if (query.length < minQueryLength) {
      // The backend rejects shorter queries (422); do not send them.
      _generation++;
      emit(CatalogSearchState(type: state.type));
      return;
    }
    // Anything in flight belongs to an older query.
    _generation++;
    emit(state.copyWith(query: query, loadingMore: false));
    _timer = Timer(debounce, () {
      if (!isClosed) unawaited(_runSearch(query));
    });
  }

  void typeChanged(CatalogSearchType type) {
    if (isClosed || type == state.type) return;
    _timer?.cancel();
    _generation++;
    final currentQuery = state.query;
    emit(
      CatalogSearchState(
        query: currentQuery,
        type: type,
        status: CatalogSearchStatus.idle,
      ),
    );
    if (currentQuery.length >= minQueryLength) {
      unawaited(_runSearch(currentQuery));
    }
  }

  void retry() {
    if (isClosed || state.query.isEmpty) return;
    _timer?.cancel();
    unawaited(_runSearch(state.query));
  }

  Future<void> _runSearch(String query) async {
    if (isClosed) return;
    final generation = ++_generation;
    final searchType = state.type;
    emit(
      state.copyWith(
        query: query,
        status: CatalogSearchStatus.loading,
        items: const [],
        clearCursor: true,
        hasMore: false,
        loadingMore: false,
        loadMoreFailed: false,
        providerStatus: const [],
        clearFailure: true,
      ),
    );
    try {
      final page = await _repository.search(
        query: query,
        type: searchType,
        limit: pageSize,
      );
      if (generation != _generation || isClosed) return;
      emit(
        state.copyWith(
          status: CatalogSearchStatus.loaded,
          items: page.items,
          nextCursor: page.nextCursor,
          clearCursor: page.nextCursor == null,
          hasMore: page.hasMore,
          providerStatus: page.providerStatus,
        ),
      );
    } on CatalogException catch (error) {
      if (generation != _generation || isClosed) return;
      emit(
        state.copyWith(status: CatalogSearchStatus.failed, failure: error.kind),
      );
    } catch (_) {
      if (generation != _generation || isClosed) return;
      emit(
        state.copyWith(
          status: CatalogSearchStatus.failed,
          failure: CatalogFailureKind.server,
        ),
      );
    }
  }

  Future<void> loadMore() async {
    if (isClosed) return;
    final cursor = state.nextCursor;
    // A new query is pending: the cursor belongs to the previous one.
    if (_timer?.isActive ?? false) return;
    if (state.status != CatalogSearchStatus.loaded ||
        !state.hasMore ||
        cursor == null ||
        state.loadingMore) {
      return;
    }
    final query = state.query;
    final searchType = state.type;
    final generation = ++_generation;
    emit(state.copyWith(loadingMore: true, loadMoreFailed: false));
    try {
      final page = await _repository.search(
        query: query,
        type: searchType,
        limit: pageSize,
        cursor: cursor,
      );
      if (generation != _generation || isClosed) return;
      final known = {for (final item in state.items) item.id};
      emit(
        state.copyWith(
          items: [
            ...state.items,
            for (final item in page.items)
              if (known.add(item.id)) item,
          ],
          nextCursor: page.nextCursor,
          clearCursor: page.nextCursor == null,
          hasMore: page.hasMore,
          loadingMore: false,
          // Later pages report `skipped`; keep the first page's outcome.
        ),
      );
    } on CatalogException catch (error) {
      if (generation != _generation || isClosed) return;
      if (error.kind == CatalogFailureKind.invalidCursor) {
        // The cursor no longer matches: start the same search over.
        unawaited(_runSearch(query));
        return;
      }
      emit(state.copyWith(loadingMore: false, loadMoreFailed: true));
    } catch (_) {
      if (generation != _generation || isClosed) return;
      emit(state.copyWith(loadingMore: false, loadMoreFailed: true));
    }
  }

  @override
  Future<void> close() {
    _timer?.cancel();
    _generation++;
    return super.close();
  }
}
