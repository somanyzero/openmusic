import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

enum ServerFeature {
  sharedPlayback,
  sharedIngestion,
  unifiedLibrary,
  home,
  waveCandidates,
}

/// What this client knows about the connected server's 2.0 features.
@immutable
class CapabilitiesState {
  const CapabilitiesState(this.capabilities, {required this.known});

  /// Nothing is known (signed out, not fetched yet, or the last fetch for this
  /// account failed): every feature counts as off.
  const CapabilitiesState.unknown()
    : capabilities = const ServerCapabilities.off(),
      known = false;

  final ServerCapabilities capabilities;

  /// True once the server answered for the current account (a `404` is an
  /// answer: all off).
  final bool known;

  bool isEnabled(ServerFeature feature) => switch (feature) {
    ServerFeature.sharedPlayback => capabilities.sharedPlayback,
    ServerFeature.sharedIngestion => capabilities.sharedIngestion,
    ServerFeature.unifiedLibrary => capabilities.unifiedLibrary,
    ServerFeature.home => capabilities.home,
    ServerFeature.waveCandidates => capabilities.waveCandidates,
  };
}

/// Per-session cache of `GET /v1/capabilities`. It is dropped the moment the
/// account changes, re-read after sign-in and on a `404` from a gated route,
/// and never persisted across restarts (a restart asks again). A feature
/// being implemented in the app is not enough: it is used only while the
/// server says it is on.
class ServerCapabilitiesService {
  ServerCapabilitiesService({
    required Future<ServerCapabilities> Function() fetch,
    required AccountScope scope,
    DateTime Function()? now,
    this.minRefreshGap = const Duration(seconds: 30),
  }) : _fetch = fetch,
       _scope = scope,
       _now = now ?? DateTime.now {
    scope.addListener(_onOwnerChanged);
    if (scope.ownerKey != null) unawaited(refresh());
  }

  final Future<ServerCapabilities> Function() _fetch;
  final AccountScope _scope;
  final DateTime Function() _now;

  /// A failing or flapping server is not asked more often than this.
  final Duration minRefreshGap;

  final state = ValueNotifier<CapabilitiesState>(
    const CapabilitiesState.unknown(),
  );
  Future<void>? _running;
  int? _runningGeneration;
  DateTime? _lastAttempt;

  bool isEnabled(ServerFeature feature) => state.value.isEnabled(feature);

  void _onOwnerChanged(String? previous, String? next) {
    state.value = const CapabilitiesState.unknown();
    _lastAttempt = null;
    if (next != null) unawaited(refresh());
  }

  /// Re-reads the capabilities for the current account. Coalesced; with
  /// [force] false a recent attempt is not repeated.
  Future<void> refresh({bool force = true}) {
    final work = _scope.begin();
    if (work == null) return Future.value();
    if (!force) {
      final last = _lastAttempt;
      if (last != null && _now().difference(last) < minRefreshGap) {
        return Future.value();
      }
    }
    // A request in flight for another account must not stand in for this one.
    if (_running != null && _runningGeneration == _scope.generation) {
      return _running!;
    }
    final generation = _scope.generation;
    _runningGeneration = generation;
    late final Future<void> run;
    run = _load(work).whenComplete(() {
      if (identical(_running, run)) _running = null;
    });
    return _running = run;
  }

  /// A gated route answered `404`: the server's flags may have changed.
  Future<void> onGatedRouteNotFound() => refresh(force: false);

  Future<void> _load(AccountWork work) async {
    _lastAttempt = _now();
    try {
      final capabilities = await work.guard(_fetch);
      if (capabilities == null) return; // the account changed meanwhile
      state.value = CapabilitiesState(capabilities, known: true);
    } catch (error) {
      // Offline or a server fault: keep what is known for THIS account, or
      // nothing (= all off) if nothing is. Legacy Cloud behaviour is unaffected.
      if (work.isCurrent) {
        unawaited(
          AppLogger.warning(
            'Capabilities refresh failed',
            operation: 'owlsonic.capabilities',
            error: error.runtimeType.toString(),
          ),
        );
      }
    }
  }
}
