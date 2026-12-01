import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/cloud/import_storage_preference.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/presentation/features/cloud_status/cloud_status_cubit.dart';

/// Lets a signed-in user choose whether link imports stay in their Cloud
/// library (freeing local disk space once uploaded) or also keep permanent
/// offline copies on this device.
class ImportStorageSelector extends StatelessWidget {
  const ImportStorageSelector({super.key});

  @override
  Widget build(BuildContext context) {
    if (!getIt.isRegistered<ImportStoragePreference>()) {
      return const SizedBox.shrink();
    }
    final signedIn = context.watch<CloudStatusCubit?>()?.state.signedIn ?? false;
    if (!signedIn) return const SizedBox.shrink();

    final pref = getIt<ImportStoragePreference>();
    return ValueListenableBuilder<bool>(
      valueListenable: pref.keepLocalCopy,
      builder: (context, keepLocal, _) => Container(
        key: const ValueKey('import-storage-selector'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              context.tr('import.storageModeLabel').toUpperCase(),
              style: AppText.label.copyWith(color: AppColors.textSub),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<bool>(
                segments: [
                  ButtonSegment<bool>(
                    value: false,
                    icon: const Icon(Icons.cloud_outlined, size: 16),
                    label: Text(
                      context.tr('import.storageCloud'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment<bool>(
                    value: true,
                    icon: const Icon(Icons.download_done_rounded, size: 16),
                    label: Text(
                      context.tr('import.storageLocal'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                selected: {keepLocal},
                showSelectedIcon: false,
                onSelectionChanged: (s) => pref.setKeepLocalCopy(s.single),
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: WidgetStateProperty.resolveWith(
                    (states) => states.contains(WidgetState.selected)
                        ? AppColors.text
                        : AppColors.muted,
                  ),
                  backgroundColor: WidgetStateProperty.resolveWith(
                    (states) => states.contains(WidgetState.selected)
                        ? AppColors.surface2
                        : Colors.transparent,
                  ),
                  side: WidgetStateProperty.all(
                    const BorderSide(color: AppColors.border),
                  ),
                  textStyle: WidgetStateProperty.all(AppText.bodyS),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              context.tr(
                keepLocal
                    ? 'import.storageLocalHint'
                    : 'import.storageCloudHint',
              ),
              style: AppText.bodyXS.copyWith(color: AppColors.textSub),
            ),
          ],
        ),
      ),
    );
  }
}
