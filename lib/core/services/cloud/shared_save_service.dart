import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/repositories/external_library_repository.dart';

enum SharedSaveOutcome {
  /// Saved now, or it already was (the server answers both the same way).
  saved,

  /// 404 `SHARED_ASSET_NOT_FOUND`: playable, perhaps, but the server cannot
  /// derive a trusted identity for it (unknown, not ready, revoked or
  /// unverified - indistinguishable). Nothing is created locally.
  notSaveable,

  /// The unified Library is off for this server or nobody is signed in.
  featureOff,

  /// The account reached its Library limit (409 `LIBRARY_LIMIT_EXCEEDED`).
  limitReached,

  /// Offline or a server fault: retry later.
  failed,
}

/// "Save to Library" for a shared asset (Home / Wave item): one server call,
/// no audio, no provider identity from the client. Remembers what was saved in
/// this session so the UI shows the right state; the memory belongs to the
/// signed-in account and is dropped on any account change.
class SharedSaveService {
  SharedSaveService({
    required ExternalLibraryRepository library,
    required AccountScope scope,
  }) : _library = library,
       _scope = scope {
    scope.addListener((_, _) {
      saved.value = const {};
      notSaveable.value = const {};
      epoch.value++;
    });
  }

  final ExternalLibraryRepository _library;
  final AccountScope _scope;

  /// Bumps on every account change so widgets re-check [isAvailable].
  final epoch = ValueNotifier<int>(0);

  /// Asset ids saved by this account in this session.
  final saved = ValueNotifier<Set<String>>(const {});

  /// Asset ids the server said it cannot save, so the UI stops offering it.
  final notSaveable = ValueNotifier<Set<String>>(const {});

  bool get isAvailable => _library.isAvailable && _scope.ownerKey != null;

  Future<SharedSaveOutcome> save(String assetId) async {
    final work = _scope.begin();
    if (work == null || !_library.isAvailable) {
      return SharedSaveOutcome.featureOff;
    }
    try {
      await _library.saveSharedAsset(assetId);
      if (work.isCurrent) saved.value = {...saved.value, assetId};
      return SharedSaveOutcome.saved;
    } on ValidationFailure {
      return SharedSaveOutcome.featureOff;
    } on OwlSonicApiException catch (error) {
      if (error.statusCode == 404 && error.code == 'SHARED_ASSET_NOT_FOUND') {
        if (work.isCurrent) notSaveable.value = {...notSaveable.value, assetId};
        return SharedSaveOutcome.notSaveable;
      }
      if (error.statusCode == 404) return SharedSaveOutcome.featureOff;
      if (error.code == 'LIBRARY_LIMIT_EXCEEDED') {
        return SharedSaveOutcome.limitReached;
      }
      return SharedSaveOutcome.failed;
    }
  }
}
