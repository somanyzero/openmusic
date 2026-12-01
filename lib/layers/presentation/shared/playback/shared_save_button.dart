import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/cloud/shared_save_service.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';

/// Save to Library for a shared asset. Three honest states: not saved (Save),
/// saved (checked, disabled), and "can't be saved yet" when the server cannot
/// derive a trusted identity - the song still plays.
class SharedSaveButton extends StatelessWidget {
  const SharedSaveButton({super.key, required this.assetId, this.service});

  final String assetId;

  /// Injected in tests; the app's service otherwise.
  final SharedSaveService? service;

  @override
  Widget build(BuildContext context) {
    final svc =
        service ??
        (getIt.isRegistered<SharedSaveService>()
            ? getIt<SharedSaveService>()
            : null);
    if (svc == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([svc.saved, svc.notSaveable, svc.epoch]),
      builder: (context, _) {
        if (!svc.isAvailable) return const SizedBox.shrink();
        final isSaved = svc.saved.value.contains(assetId);
        final blocked = svc.notSaveable.value.contains(assetId);
        final label = isSaved
            ? LocaleKeysV2.saveSavedState
            : blocked
            ? LocaleKeysV2.saveNotSaveableState
            : LocaleKeysV2.homeSaveToLibrary;
        return IconButton(
          key: ValueKey('shared-save-$assetId'),
          tooltip: context.tr(label),
          onPressed: isSaved || blocked ? null : () => _save(context, svc),
          icon: Icon(
            isSaved
                ? Icons.bookmark_added_rounded
                : blocked
                ? Icons.bookmark_remove_outlined
                : Icons.bookmark_add_outlined,
            size: 20,
          ),
        );
      },
    );
  }

  Future<void> _save(BuildContext context, SharedSaveService svc) async {
    final outcome = await svc.save(assetId);
    if (!context.mounted) return;
    final key = switch (outcome) {
      SharedSaveOutcome.saved => LocaleKeysV2.homeSaved,
      SharedSaveOutcome.notSaveable => LocaleKeysV2.homeSaveNeedsIdentity,
      SharedSaveOutcome.featureOff => LocaleKeysV2.libraryFeatureOff,
      SharedSaveOutcome.limitReached => LocaleKeysV2.saveLimitReached,
      SharedSaveOutcome.failed => LocaleKeysV2.libraryActionFailed,
    };
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(context.tr(key))));
  }
}
