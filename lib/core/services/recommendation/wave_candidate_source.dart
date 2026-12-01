import 'dart:async';

import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

/// The unsaved half of a Wave from `GET /v1/wave/candidates`, kept per account.
///
/// Pages are pulled with the server's opaque cursor (sent back unchanged); a
/// cursor the server rejects restarts from the first page. Everything is
/// dropped when the account changes, and an answer for a previous account is
/// never used.
class WaveCandidateSource {
  WaveCandidateSource({
    required OwlSonic2Api api,
    required AccountScope scope,
    required bool Function() isEnabled,
    this.pageSize = 50,
  }) : _api = api,
       _scope = scope,
       _isEnabled = isEnabled {
    scope.addListener((_, _) => reset());
  }

  final OwlSonic2Api _api;
  final AccountScope _scope;
  final bool Function() _isEnabled;
  final int pageSize;

  final _pool = <ServerWaveCandidate>[];
  final _seen = <String>{};
  String? _cursor;
  bool _exhausted = false;
  Future<void>? _loading;

  /// False while the server has candidates off: Wave then uses the Library
  /// only.
  bool get isAvailable => _isEnabled();

  String? _session;

  /// A new Wave starts from the beginning of the server's list: what an earlier
  /// Wave already handed out is offered again (the pool is per Wave, not per
  /// app run). The same Wave keeps its pool.
  void beginSession(String sessionId) {
    if (sessionId == _session) return;
    reset();
    _session = sessionId;
  }

  void reset() {
    _pool.clear();
    _seen.clear();
    _cursor = null;
    _exhausted = false;
    _loading = null;
  }

  /// Takes up to [count] candidates, loading more pages when the pool is
  /// short. Returns fewer (or none) when the server has no more, is off, or
  /// cannot be reached - Wave carries on with what it has.
  Future<List<ServerWaveCandidate>> take(int count) async {
    if (!isAvailable || _scope.begin() == null) return const [];
    while (_pool.length < count && !_exhausted) {
      await (_loading ??= _loadPage().whenComplete(() => _loading = null));
      if (_pool.length < count && !_exhausted && _loadFailed) break;
    }
    final taken = _pool.take(count).toList();
    _pool.removeRange(0, taken.length);
    return taken;
  }

  bool _loadFailed = false;

  Future<void> _loadPage() async {
    final work = _scope.begin();
    if (work == null) return;
    _loadFailed = false;
    try {
      WavePage? page;
      try {
        page = await work.guard(
          () => _api.waveCandidates(limit: pageSize, cursor: _cursor),
        );
      } on Object catch (error) {
        if (_cursor != null && _isInvalidCursor(error)) {
          _cursor = null;
          page = await work.guard(() => _api.waveCandidates(limit: pageSize));
        } else {
          rethrow;
        }
      }
      if (page == null) return; // the account changed meanwhile
      for (final c in page.items) {
        // An item already handed out or queued in this pass is not offered
        // again.
        if (_seen.add('${c.kind.name}:${c.id}')) _pool.add(c);
      }
      _cursor = page.nextCursor;
      _exhausted = !page.hasMore || page.nextCursor == null;
    } on Object {
      _loadFailed = true;
    }
  }

  static bool _isInvalidCursor(Object error) =>
      error is OwlSonicApiException && error.code == 'INVALID_WAVE_CURSOR';
}
