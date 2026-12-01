import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

enum SharingChange { done, needsReconsent, failed }

/// The account-wide shared-audio choice (`/v1/me/sharing`): one versioned,
/// revocable decision, off until the user turns it on. There is no per-song
/// confirmation anywhere. State belongs to the signed-in account and is
/// dropped on any account change.
class SharingService {
  SharingService({
    required OwlSonic2Api api,
    required AccountScope scope,
    bool Function()? autoPublish,
    this.onOptedIn,
    this.onWithdrawn,
  }) : _api = api,
       _scope = scope,
       _autoPublish = autoPublish {
    scope.addListener((_, _) => state.value = null);
  }

  final OwlSonic2Api _api;
  final AccountScope _scope;
  final bool Function()? _autoPublish;

  /// Runs after contribution was switched on so parked jobs resume immediately.
  final Future<void> Function()? onOptedIn;

  /// Runs after contribution was switched off: pending contributions must
  /// stop. Existing shared audio stays shared (the server says so).
  final Future<void> Function()? onWithdrawn;

  /// Null while unknown (signed out, not loaded, or the last load failed).
  final state = ValueNotifier<SharingState?>(null);

  /// True when the server auto-publishes verified tracks without a per-user
  /// `/v1/me/sharing` toggle.
  bool get isAutoPublish => _autoPublish?.call() ?? false;

  /// Contribution is allowed when the server auto-publishes or confirms opt-in.
  bool get isOn => isAutoPublish || (state.value?.contributeSharedAudio ?? false);

  Future<SharingState?> refresh() async {
    if (isAutoPublish) return null;
    final work = _scope.begin();
    if (work == null) return null;
    try {
      final loaded = await work.guard(_api.sharing);
      if (loaded != null) state.value = loaded;
      return loaded;
    } on OwlSonicApiException {
      return state.value;
    }
  }

  /// Opt in. The consent version sent is the one the server currently
  /// requires, which the user was shown; a mismatch (the text changed
  /// meanwhile) asks for consent again instead of guessing.
  Future<SharingChange> optIn({required int shownConsentVersion}) async {
    final work = _scope.begin();
    if (work == null) return SharingChange.failed;
    try {
      final next = await work.guard(
        () => _api.setSharing(
          contribute: true,
          consentVersion: shownConsentVersion,
        ),
      );
      if (next == null) return SharingChange.failed;
      state.value = next;
      unawaited(onOptedIn?.call());
      return SharingChange.done;
    } on OwlSonicApiException catch (error) {
      if (error.code == 'CONSENT_VERSION_MISMATCH') {
        await refresh();
        return SharingChange.needsReconsent;
      }
      return SharingChange.failed;
    }
  }

  /// Withdrawal always works on the server and stops pending contributions
  /// here, even if the answer is lost.
  Future<SharingChange> withdraw() async {
    final work = _scope.begin();
    if (work == null) return SharingChange.failed;
    final version = state.value?.currentConsentVersion ?? 1;
    try {
      final next = await work.guard(
        () => _api.setSharing(contribute: false, consentVersion: version),
      );
      if (next == null) return SharingChange.failed;
      state.value = next;
      return SharingChange.done;
    } on OwlSonicApiException {
      return SharingChange.failed;
    } finally {
      if (work.isCurrent) {
        unawaited(onWithdrawn?.call());
      }
    }
  }
}
