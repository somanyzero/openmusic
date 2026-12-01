import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';

sealed class HomeFeedState extends Equatable {
  const HomeFeedState();
  @override
  List<Object?> get props => const [];
}

/// Not loaded (signed out, or nothing asked yet).
final class HomeFeedIdle extends HomeFeedState {
  const HomeFeedIdle();
}

final class HomeFeedLoading extends HomeFeedState {
  const HomeFeedLoading();
}

/// The server has Home off: the app shows only what it has locally. No
/// placeholder feed is invented.
final class HomeFeedUnavailable extends HomeFeedState {
  const HomeFeedUnavailable();
}

final class HomeFeedFailed extends HomeFeedState {
  const HomeFeedFailed({required this.retryable});
  final bool retryable;
  @override
  List<Object?> get props => [retryable];
}

final class HomeFeedLoaded extends HomeFeedState {
  const HomeFeedLoaded(this.feed, {this.loadingMore = const {}});

  /// Sections exactly as the server sent them; `empty` and `degraded` are
  /// shown as such.
  final HomeFeed feed;
  final Set<HomeSectionId> loadingMore;

  HomeSection? section(HomeSectionId id) {
    for (final s in feed.sections) {
      if (s.id == id) return s;
    }
    return null;
  }

  @override
  List<Object?> get props => [feed, loadingMore];
}

/// Real Home sections from `GET /v1/home` (continue listening, recent
/// library, new shared music, and the sections the server fills - today
/// `recommended` and `popular` are honestly empty). It is bound to the signed-in
/// account: an answer for another account is never shown.
class HomeFeedCubit extends Cubit<HomeFeedState> {
  HomeFeedCubit({
    required OwlSonic2ClientPort api,
    required AccountScope scope,
    required bool Function() isEnabled,
  }) : _api = api,
       _scope = scope,
       _isEnabled = isEnabled,
       super(const HomeFeedIdle()) {
    _scopeListener = (_, _) {
      if (!isClosed) emit(const HomeFeedIdle());
    };
    scope.addListener(_scopeListener);
  }

  final OwlSonic2ClientPort _api;
  final AccountScope _scope;
  final bool Function() _isEnabled;
  late final void Function(String?, String?) _scopeListener;

  @override
  Future<void> close() {
    _scope.removeListener(_scopeListener);
    return super.close();
  }

  Future<void> load({String? region}) async {
    final work = _scope.begin();
    if (work == null) return emit(const HomeFeedIdle());
    if (!_isEnabled()) return emit(const HomeFeedUnavailable());
    emit(const HomeFeedLoading());
    try {
      final feed = await work.guard(() => _api.home(region: region));
      if (feed == null || isClosed || !work.isCurrent) return;
      emit(HomeFeedLoaded(feed));
    } on Object catch (error) {
      if (isClosed || !work.isCurrent) return;
      emit(HomeFeedFailed(retryable: _retryable(error)));
    }
  }

  /// The next page of a paginated Home section (`recent_library`, `shared_new`,
  /// `recommended`, `popular`, or platform charts). Items already shown are not repeated.
  Future<void> loadMore(HomeSectionId id) async {
    final current = state;
    if (current is! HomeFeedLoaded) return;
    final section = current.section(id);
    final cursor = section?.nextCursor;
    final wire = _wire(id);
    if (section == null ||
        cursor == null ||
        wire == null ||
        current.loadingMore.contains(id)) {
      return;
    }
    final work = _scope.begin();
    if (work == null) return;
    emit(
      HomeFeedLoaded(current.feed, loadingMore: {...current.loadingMore, id}),
    );
    try {
      final page = await work.guard(
        () => _api.homeSection(
          wire,
          cursor: cursor,
          region: section.chart?.region,
        ),
      );
      if (page == null || isClosed || !work.isCurrent) return;
      final latest = state;
      if (latest is! HomeFeedLoaded) return;
      final latestSection = latest.section(id);
      if (latestSection == null) return;
      final shown = {
        for (final i in latestSection.items) '${i.kind.name}:${i.id}',
      };
      final merged = HomeSection(
        id: id,
        status: latestSection.status,
        items: [
          ...latestSection.items,
          for (final i in page.items)
            if (!shown.contains('${i.kind.name}:${i.id}')) i,
        ],
        nextCursor: page.nextCursor,
        chart: page.chart ?? latestSection.chart,
      );
      emit(
        HomeFeedLoaded(
          HomeFeed(latest.feed.generatedAt, [
            for (final s in latest.feed.sections) s.id == id ? merged : s,
          ], latest.feed.waveModes),
          loadingMore: latest.loadingMore.difference({id}),
        ),
      );
    } on Object {
      final latest = state;
      if (!isClosed && latest is HomeFeedLoaded) {
        emit(
          HomeFeedLoaded(
            latest.feed,
            loadingMore: latest.loadingMore.difference({id}),
          ),
        );
      }
    }
  }

  static String? _wire(HomeSectionId id) => switch (id) {
    HomeSectionId.continueListening => 'continue_listening',
    HomeSectionId.recentLibrary => 'recent_library',
    HomeSectionId.sharedNew => 'shared_new',
    HomeSectionId.recommended => 'recommended',
    HomeSectionId.popular => 'popular',
    HomeSectionId.youtubeTop => 'youtube_top',
    HomeSectionId.spotifyTop => 'spotify_top',
    HomeSectionId.soundcloudTop => 'soundcloud_top',
    HomeSectionId.unknown => null,
  };

  static bool _retryable(Object error) =>
      error is OwlSonicApiException && (error.retryable || error.isNetwork);
}

/// Whether a Home item can be played right now without extra steps. Library
/// Tracks play through the existing library path (the UI looks them up by
/// id); a shared asset carries no provider identity in this contract, so it
/// is NOT offered as playable here.
bool homeItemPlayableFromLibrary(HomeItem item) =>
    item.kind == HomeRefKind.track &&
    item.availability == HomeAvailability.cloudMember;
