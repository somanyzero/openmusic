part of 'search_bloc.dart';

sealed class SearchState extends Equatable {
  const SearchState();

  @override
  List<Object> get props => [];
}

final class SearchInitial extends SearchState {
  const SearchInitial();
}

final class SearchLoading extends SearchState {
  const SearchLoading();
}

final class SearchLoaded extends SearchState {
  final List<Track> tracks;
  final List<TrackPreview> trackPreviews;
  final bool isLocal;
  final bool hasMore;
  final int currentOffset;
  final String query;
  final bool loadingMore;
  final int? _nextOffset;

  const SearchLoaded({
    this.tracks = const [],
    this.trackPreviews = const [],
    required this.isLocal,
    this.hasMore = false,
    this.currentOffset = 0,
    this.query = '',
    this.loadingMore = false,
    int? nextOffset,
  }) : _nextOffset = nextOffset;

  int get nextOffset =>
      _nextOffset ??
      (currentOffset + (isLocal ? tracks.length : trackPreviews.length));

  SearchLoaded copyWith({
    List<Track>? tracks,
    List<TrackPreview>? trackPreviews,
    bool? isLocal,
    bool? hasMore,
    int? currentOffset,
    String? query,
    bool? loadingMore,
    int? nextOffset,
  }) {
    final preserveExplicitNextOffset =
        nextOffset == null &&
        tracks == null &&
        trackPreviews == null &&
        currentOffset == null;
    return SearchLoaded(
      tracks: tracks ?? this.tracks,
      trackPreviews: trackPreviews ?? this.trackPreviews,
      isLocal: isLocal ?? this.isLocal,
      hasMore: hasMore ?? this.hasMore,
      currentOffset: currentOffset ?? this.currentOffset,
      query: query ?? this.query,
      loadingMore: loadingMore ?? this.loadingMore,
      nextOffset:
          nextOffset ?? (preserveExplicitNextOffset ? _nextOffset : null),
    );
  }

  @override
  List<Object> get props => [
    tracks,
    trackPreviews,
    isLocal,
    hasMore,
    currentOffset,
    query,
    loadingMore,
    nextOffset,
  ];
}

final class SearchError extends SearchState {
  final UiError error;

  const SearchError(this.error);

  @override
  List<Object> get props => [error];
}
