import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// "Don't recommend": songs the user does not want in any Wave. It is a
/// device-local, per-account list (with a separate `_device` bucket when
/// signed out / local-only): nothing is sent anywhere and another account on
/// this device never sees it. Entries are queue ids (`shared:<asset>` or a
/// Library track id).
class WaveFeedbackStore {
  WaveFeedbackStore({
    required AccountScope scope,
    SharedPreferencesAsync? preferences,
    Future<void> Function(String assetId, bool blocked)? onSharedFeedback,
  }) : _scope = scope,
       _preferences = preferences,
       _onSharedFeedback = onSharedFeedback {
    scope.addListener((_, _) {
      _revision++;
      blocked.value = const {};
      unawaited(load());
    });
  }

  static const _prefix = 'owlsonic.wave.blocked';
  static const _sharedAssetPrefix = 'shared:#asset:';

  final AccountScope _scope;
  SharedPreferencesAsync? _preferences;
  final Future<void> Function(String assetId, bool blocked)? _onSharedFeedback;
  SharedPreferencesAsync get _instance =>
      _preferences ??= SharedPreferencesAsync();

  /// What is blocked for the active account (or the local device when signed
  /// out).
  final blocked = ValueNotifier<Set<String>>(const {});

  int _revision = 0;

  String get _key => _scope.ownerKey == null
      ? '$_prefix._device'
      : '$_prefix.${_scope.ownerKey}';

  static String? _extractSharedAssetId(String id) {
    if (!id.startsWith(_sharedAssetPrefix)) return null;
    final assetId = id.substring(_sharedAssetPrefix.length);
    return assetId.isEmpty ? null : assetId;
  }

  Future<void> _syncShared(String id, bool isBlockedNow) async {
    final sync = _onSharedFeedback;
    if (sync == null || _scope.ownerKey == null) return;
    final assetId = _extractSharedAssetId(id);
    if (assetId == null) return;
    try {
      await sync(assetId, isBlockedNow);
    } on Object {
      // Offline-first: local feedback already applied; ignore transient errors.
    }
  }

  Future<void> load() async {
    final key = _key;
    final rev = _revision;
    final stored = await _instance.getStringList(key) ?? const <String>[];
    // An answer for a previous account or superseded mutation is dropped.
    if (_revision == rev) blocked.value = Set.unmodifiable(stored);
  }

  bool isBlocked(String id) => blocked.value.contains(id);

  Future<void> block(String id) async {
    final key = _key;
    if (isBlocked(id)) return;
    _revision++;
    final next = {...blocked.value, id};
    blocked.value = Set.unmodifiable(next);
    await _instance.setStringList(key, next.toList());
    unawaited(_syncShared(id, true));
  }

  Future<void> unblock(String id) async {
    final key = _key;
    if (!isBlocked(id)) return;
    _revision++;
    final next = {...blocked.value}..remove(id);
    blocked.value = Set.unmodifiable(next);
    await _instance.setStringList(key, next.toList());
    unawaited(_syncShared(id, false));
  }
}
