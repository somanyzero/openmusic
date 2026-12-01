import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:owlsonic/core/network/owlsonic/auth_token_store.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';

enum AuthStatus { unknown, signedOut, signedIn }

typedef TokenRefresher = Future<AuthTokens> Function(String refreshToken);

/// Owns the OwlSonic credentials and serialises refreshes.
///
/// Invariants:
/// - at most one `/v1/auth/refresh` request is in flight;
/// - a rejected refresh (revoked/expired) signs the user out;
/// - a refresh that fails for network or server reasons keeps the session, so
///   offline users and server outages never sign anyone out;
/// - every sign-in and sign-out starts a new [epoch]. A refresh, request or
///   background job started under one epoch never writes credentials or
///   account data into another (e.g. after account A signs out and B signs
///   in while A's refresh is still in flight).
class AuthSession {
  AuthSession({
    required AuthTokenStore store,
    DateTime Function()? now,
    this.refreshFailureCooldown = const Duration(seconds: 5),
  }) : _store = store,
       _now = now ?? (() => DateTime.now().toUtc());

  final AuthTokenStore _store;
  final DateTime Function() _now;
  final Duration refreshFailureCooldown;
  final _changes = StreamController<AuthStatus>.broadcast();

  TokenRefresher? _refresher;
  AuthTokens? _tokens;
  AuthStatus _status = AuthStatus.unknown;
  Future<String?>? _inflightRefresh;
  int? _inflightEpoch;
  Future<void>? _restore;
  int _epoch = 0;
  DateTime? _refreshCooldownUntil;
  OwlSonicApiException? _refreshCooldownError;
  int? _refreshCooldownEpoch;

  static final _zoneKey = Object();

  AuthStatus get status => _status;

  /// Identity of the current sign-in. Changes on every sign-in and sign-out,
  /// never on a token refresh of the same session.
  int get epoch => _epoch;

  /// A one-way fingerprint of the stored credentials, null when signed out. It
  /// differs between sign-ins, so something recorded for one session can be
  /// told apart from another's after a restart; it moves on a token rotation.
  String? get fingerprint {
    final refresh = _tokens?.refreshToken;
    return refresh == null
        ? null
        : sha256.convert(utf8.encode(refresh)).toString();
  }

  /// True while [epoch] is still the signed-in session.
  bool isCurrent(int epoch) => _epoch == epoch && isSignedIn;

  /// Runs [body] bound to [epoch]: every OwlSonic request it makes fails with
  /// [OwlSonicApiException.sessionChanged] once that session has ended, so a
  /// job started for one account never runs with another account's token.
  Future<T> bind<T>(int epoch, Future<T> Function() body) =>
      runZoned(body, zoneValues: {_zoneKey: epoch});

  /// Epoch the current zone was bound to with [bind], if any.
  int? get boundEpoch => Zone.current[_zoneKey] as int?;
  Stream<AuthStatus> get changes => _changes.stream;
  bool get isSignedIn => _status == AuthStatus.signedIn;

  void bindRefresher(TokenRefresher refresher) => _refresher = refresher;

  Future<void> restore() {
    final existing = _restore;
    if (existing != null) return existing;
    late final Future<void> run;
    run = _doRestore(() {
      if (identical(_restore, run)) _restore = null;
    });
    _restore = run;
    return run;
  }

  Future<void> _doRestore(void Function() resetMemoized) async {
    final epoch = _epoch;
    AuthTokens? tokens;
    try {
      tokens = await _store.read();
    } on AuthTokenStoreReadException {
      // Transient keychain read failure (e.g. locked iOS background wake):
      // keep status unknown so nothing purges local cloud rows, and allow the
      // next restore() call to try again.
      resetMemoized();
      return;
    } catch (_) {
      try {
        await _store.clear();
      } catch (_) {}
      tokens = null;
    }
    if (tokens != null && tokens.refreshExpired(_now())) {
      try {
        await _store.clear();
      } catch (_) {}
      tokens = null;
    }
    // A sign-in or sign-out while reading the store wins over the stale read.
    if (_epoch != epoch) return;
    _tokens = tokens;
    _emit(tokens == null ? AuthStatus.signedOut : AuthStatus.signedIn);
  }

  void _clearRefreshCooldown() {
    _refreshCooldownUntil = null;
    _refreshCooldownError = null;
    _refreshCooldownEpoch = null;
  }

  /// A new sign-in (login, registration, verification): starts a new epoch.
  Future<void> signIn(AuthTokens tokens) async {
    final epoch = ++_epoch;
    _clearRefreshCooldown();
    _tokens = tokens;
    _restore = Future.value();
    try {
      await _persist();
    } catch (_) {
      if (_epoch == epoch && identical(_tokens, tokens)) {
        _tokens = null;
      }
      rethrow;
    }
    if (_epoch == epoch) {
      _emit(AuthStatus.signedIn);
    }
  }

  Future<void> signOut() async {
    final epoch = ++_epoch;
    _clearRefreshCooldown();
    _tokens = null;
    _restore = Future.value();
    try {
      await _persist();
    } catch (_) {
      // Even if platform secure storage fails to clear (e.g. locked keychain),
      // the in-memory session must end so local cloud state is purged.
    } finally {
      if (_epoch == epoch) {
        _emit(AuthStatus.signedOut);
      }
    }
  }

  /// Writes the in-memory credentials. Re-checks after the write so a store
  /// write that raced with a newer sign-in/out cannot leave stale tokens.
  Future<void> _persist() async {
    for (var i = 0; i < 3; i++) {
      final tokens = _tokens;
      if (tokens == null) {
        await _store.clear();
      } else {
        await _store.write(tokens);
      }
      if (identical(tokens, _tokens)) return;
    }
  }

  /// Access token for an outgoing request, refreshed first when it is about to
  /// expire. Returns null when signed out.
  Future<String?> accessToken() async {
    await restore();
    final tokens = _tokens;
    if (tokens == null) return null;
    final now = _now();
    if (!tokens.accessExpiresSoon(now)) return tokens.accessToken;
    if (_refreshCooldownEpoch == _epoch &&
        _refreshCooldownUntil != null &&
        _refreshCooldownError != null &&
        now.isBefore(_refreshCooldownUntil!)) {
      throw _refreshCooldownError!;
    }
    return _refreshOnce();
  }

  /// Called after a 401 for [rejectedToken]. Concurrent callers share one
  /// refresh. Returns the token to retry with, or null when signed out.
  ///
  /// With [epoch], returns null when that session has ended meanwhile: a
  /// request of a previous session is never retried with a newer token.
  Future<String?> refreshAfterUnauthorized(
    String? rejectedToken, {
    int? epoch,
  }) async {
    await restore();
    if (epoch != null && epoch != _epoch) return null;
    final current = _tokens;
    if (current == null) return null;
    if (rejectedToken != null && current.accessToken != rejectedToken) {
      return current.accessToken;
    }
    return _refreshOnce();
  }

  /// One shared refresh per session: a caller of a newer session never joins
  /// (and never receives the result of) a refresh started for an older one.
  Future<String?> _refreshOnce() {
    final inflight = _inflightRefresh;
    if (inflight != null && _inflightEpoch == _epoch) return inflight;
    final epoch = _epoch;
    final future = _doRefresh(epoch);
    _inflightRefresh = future;
    _inflightEpoch = epoch;
    return future.whenComplete(() {
      if (identical(_inflightRefresh, future)) {
        _inflightRefresh = null;
        _inflightEpoch = null;
      }
    });
  }

  Future<String?> _doRefresh(int epoch) async {
    final tokens = _tokens;
    final refresher = _refresher;
    if (tokens == null) return null;
    if (refresher == null) {
      throw StateError('AuthSession has no refresher bound');
    }
    if (tokens.refreshExpired(_now())) {
      await signOut();
      return null;
    }
    try {
      final next = await refresher(tokens.refreshToken);
      // A sign-out or another sign-in during the refresh wins: the result
      // belongs to a session that no longer exists.
      if (_epoch != epoch || _tokens == null) return null;
      _clearRefreshCooldown();
      _tokens = next;
      await _persist();
      if (_epoch != epoch) return null;
      _emit(AuthStatus.signedIn);
      return next.accessToken;
    } on OwlSonicApiException catch (error) {
      if (_isTransient(error)) {
        if (_epoch == epoch) {
          final retryAfter = error.retryAfter;
          final wait = retryAfter != null && retryAfter > Duration.zero
              ? retryAfter
              : refreshFailureCooldown;
          _refreshCooldownEpoch = epoch;
          _refreshCooldownError = error;
          _refreshCooldownUntil = _now().add(wait);
        }
        rethrow;
      }
      // Only the session whose refresh token was rejected ends.
      if (_epoch == epoch) await signOut();
      return null;
    }
  }

  /// Only an explicit rejection of the refresh token (401, or 422 for a
  /// malformed one) ends the session. Network trouble, server faults and
  /// undecodable responses keep it.
  static bool _isTransient(OwlSonicApiException error) =>
      !error.isUnauthorized && error.statusCode != 422;

  void _emit(AuthStatus status) {
    _status = status;
    if (!_changes.isClosed) _changes.add(status);
  }

  Future<void> dispose() => _changes.close();
}
