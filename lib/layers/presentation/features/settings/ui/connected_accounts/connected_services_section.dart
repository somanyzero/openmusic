import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/connected_accounts/connected_account_sync_service.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/connected_accounts/connected_account_auth_sheet.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/connected_accounts/connected_service_scope_sheet.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

class ConnectedServicesSection extends StatelessWidget {
  const ConnectedServicesSection({super.key, this.service});

  final ConnectedAccountSyncService? service;

  @override
  Widget build(BuildContext context) {
    final resolved =
        service ??
        (getIt.isRegistered<ConnectedAccountSyncService>()
            ? getIt<ConnectedAccountSyncService>()
            : null);
    if (resolved == null) return const SizedBox.shrink();
    return ConnectedServicesView(service: resolved);
  }
}

class ConnectedServicesView extends StatefulWidget {
  const ConnectedServicesView({
    super.key,
    required this.service,
    this.authSheetBuilder,
  });

  final ConnectedAccountSyncService service;
  final Future<StoredServiceCredentials?> Function(
    BuildContext context,
    ConnectedMusicProvider provider,
  )?
  authSheetBuilder;

  @override
  State<ConnectedServicesView> createState() => _ConnectedServicesViewState();
}

class _ConnectedServicesViewState extends State<ConnectedServicesView> {
  ConnectedMusicProvider? _verifyingProvider;

  static Future<void> _recordDiagnostic(
    String stage,
    ConnectedMusicProvider provider,
    Object error,
    StackTrace st,
  ) async {
    var detail = error.toString();
    if (error is DioException) {
      detail =
          'DioException status=${error.response?.statusCode} '
          'uri=${error.requestOptions.uri} '
          'body=${error.response?.data}';
    }
    await AppLogger.warning(
      '[$stage:${provider.apiKey}] $detail',
      operation: 'connected.$stage',
      error: error,
      stackTrace: st,
    );
    try {
      final f = File('${Directory.systemTemp.path}/owlsonic_connected.log');
      await f.writeAsString(
        '[${DateTime.now().toIso8601String()}] [$stage:${provider.apiKey}] $detail\n',
        mode: FileMode.append,
      );
    } catch (_) {}
  }

  Future<void> _connectProvider(ConnectedMusicProvider provider) async {
    final creds = widget.authSheetBuilder != null
        ? await widget.authSheetBuilder!(context, provider)
        : await ConnectedAccountAuthSheet.present(context, provider);
    if (creds == null || !mounted) return;

    setState(() => _verifyingProvider = provider);
    RemoteCatalogOverview overview;
    try {
      overview = await widget.service.previewConnection(creds);
    } catch (e, st) {
      await _recordDiagnostic('previewConnection', provider, e, st);
      if (!mounted) return;
      setState(() => _verifyingProvider = null);
      CustomSnackBar.error(
        context,
        context.tr('connectedServices.connectFailed'),
      );
      return;
    }
    if (!mounted) return;
    setState(() => _verifyingProvider = null);

    final scope = await showDialog<ConnectedSyncScope>(
      context: context,
      builder: (_) => ConnectedServiceScopeSheet(
        overview: overview,
        isInitialConnect: true,
      ),
    );
    if (scope == null || !mounted) return;

    try {
      final outcome = await widget.service.saveConnectionAndSync(
        credentials: creds,
        profile: overview.profile,
        scope: scope,
      );
      if (!mounted) return;
      _showSyncOutcomeToast(outcome);
    } catch (e, st) {
      await _recordDiagnostic('saveConnectionAndSync', provider, e, st);
      if (!mounted) return;
      CustomSnackBar.error(context, context.tr('connectedServices.syncFailed'));
    }
  }

  Future<void> _editScope(
    ConnectedMusicProvider provider,
    ConnectedSyncScope currentScope,
  ) async {
    setState(() => _verifyingProvider = provider);
    RemoteCatalogOverview overview;
    try {
      overview = await widget.service.fetchOverviewForConnected(provider);
    } catch (e, st) {
      await _recordDiagnostic('fetchOverviewForConnected', provider, e, st);
      if (!mounted) return;
      setState(() => _verifyingProvider = null);
      CustomSnackBar.error(
        context,
        context.tr('connectedServices.authExpired'),
      );
      return;
    }
    if (!mounted) return;
    setState(() => _verifyingProvider = null);

    final updatedScope = await showDialog<ConnectedSyncScope>(
      context: context,
      builder: (_) => ConnectedServiceScopeSheet(
        overview: overview,
        initialScope: currentScope,
        isInitialConnect: false,
      ),
    );
    if (updatedScope == null || !mounted) return;

    try {
      final outcome = await widget.service.updateScopeAndSync(
        provider,
        updatedScope,
      );
      if (!mounted) return;
      _showSyncOutcomeToast(outcome);
    } catch (e, st) {
      await _recordDiagnostic('updateScopeAndSync', provider, e, st);
      if (!mounted) return;
      CustomSnackBar.error(context, context.tr('connectedServices.syncFailed'));
    }
  }

  Future<void> _manualSync(
    ConnectedMusicProvider provider, {
    bool rescanSkipped = false,
  }) async {
    try {
      final outcome = await widget.service.syncProvider(
        provider,
        manual: true,
        rescanSkipped: rescanSkipped,
      );
      if (!mounted) return;
      _showSyncOutcomeToast(outcome);
    } catch (e, st) {
      await _recordDiagnostic('manualSync', provider, e, st);
      if (!mounted) return;
      CustomSnackBar.error(context, context.tr('connectedServices.syncFailed'));
    }
  }

  Future<void> _confirmDisconnect(ConnectedMusicProvider provider) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: AppRadius.cardBR),
        title: Text(
          context.tr('connectedServices.disconnectTitle'),
          style: AppText.display3,
        ),
        content: Text(
          context.tr('connectedServices.disconnectConfirm'),
          style: AppText.bodyM,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(context.tr('common.cancel'), style: AppText.bodyM),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              context.tr('connectedServices.disconnectBtn'),
              style: AppText.bodyM.copyWith(color: Colors.redAccent),
            ),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await widget.service.disconnect(provider);
    if (!mounted) return;
    CustomSnackBar.info(
      context,
      context.tr('connectedServices.disconnectedToast'),
    );
  }

  void _showSyncOutcomeToast(ConnectedSyncOutcome outcome) {
    if (outcome.addedTracks > 0) {
      CustomSnackBar.success(
        context,
        context.tr(
          'connectedServices.syncAddedToast',
          namedArgs: {'count': '${outcome.addedTracks}'},
        ),
      );
    } else {
      CustomSnackBar.info(
        context,
        context.tr('connectedServices.syncUpToDateToast'),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<
      Map<ConnectedMusicProvider, ConnectedServiceViewState>
    >(
      valueListenable: widget.service.states,
      builder: (context, map, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              context.tr('connectedServices.sectionSubtitle'),
              style: AppText.bodyS.copyWith(color: AppColors.textSub),
            ),
            const SizedBox(height: 12),
            for (final (idx, provider)
                in ConnectedMusicProvider.values.indexed) ...[
              if (idx > 0) const SizedBox(height: 10),
              _ProviderConnectionCard(
                state:
                    map[provider] ??
                    ConnectedServiceViewState(provider: provider),
                verifying: _verifyingProvider == provider,
                onConnect: () => _connectProvider(provider),
                onSyncNow: () => _manualSync(provider),
                onRescanSkipped: () =>
                    _manualSync(provider, rescanSkipped: true),
                onEditScope: (scope) => _editScope(provider, scope),
                onToggleAutoSync: (enabled) =>
                    widget.service.setAutoSyncEnabled(provider, enabled),
                onTogglePauseHydration: (paused) =>
                    widget.service.setHydrationPaused(paused),
                onRetryHydration: () =>
                    widget.service.retryFailedHydration(provider),
                onDisconnect: () => _confirmDisconnect(provider),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _ProviderConnectionCard extends StatelessWidget {
  const _ProviderConnectionCard({
    required this.state,
    required this.verifying,
    required this.onConnect,
    required this.onSyncNow,
    required this.onRescanSkipped,
    required this.onEditScope,
    required this.onToggleAutoSync,
    required this.onTogglePauseHydration,
    required this.onRetryHydration,
    required this.onDisconnect,
  });

  final ConnectedServiceViewState state;
  final bool verifying;
  final VoidCallback onConnect;
  final VoidCallback onSyncNow;
  final VoidCallback onRescanSkipped;
  final void Function(ConnectedSyncScope scope) onEditScope;
  final void Function(bool enabled) onToggleAutoSync;
  final void Function(bool paused) onTogglePauseHydration;
  final VoidCallback onRetryHydration;
  final VoidCallback onDisconnect;

  @override
  Widget build(BuildContext context) {
    final brand = _ProviderBrand.of(state.provider, context);
    final profile = state.profile;
    final busy = verifying || state.syncing;

    if (profile == null) {
      return Container(
        key: ValueKey('connected-card-${state.provider.apiKey}'),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: AppRadius.cardBR,
          border: Border.all(color: AppColors.border),
        ),
        child: Row(
          children: [
            _BrandIconBadge(brand: brand),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    brand.title,
                    style: connOutfitStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    brand.disconnectedHint,
                    style: AppText.bodyS.copyWith(color: AppColors.textSub),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton(
              key: ValueKey('connect-btn-${state.provider.apiKey}'),
              onPressed: busy ? null : onConnect,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.text,
                side: const BorderSide(color: AppColors.borderAct),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
              ),
              child: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(
                      context.tr('connectedServices.connectBtn'),
                      style: connFigtreeStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
            ),
          ],
        ),
      );
    }

    final scopeSummary = _buildScopeSummary(context, state.scope);
    final hydration = state.hydration;

    return Container(
      key: ValueKey('connected-card-${state.provider.apiKey}'),
      padding: const EdgeInsets.all(AppSpacing.l),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppRadius.cardBR,
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _ProfileOrBrandAvatar(profile: profile, brand: brand),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            brand.title,
                            overflow: TextOverflow.ellipsis,
                            style: connOutfitStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: AppColors.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: brand.accent.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Text(
                            profile.displayName,
                            style: connFigtreeStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: brand.accent,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      scopeSummary,
                      style: AppText.bodyS.copyWith(color: AppColors.textSub),
                    ),
                  ],
                ),
              ),
              PopupMenuButton<String>(
                icon: const Icon(
                  Icons.more_horiz_rounded,
                  color: AppColors.textSub,
                ),
                color: AppColors.surface2,
                onSelected: (action) {
                  switch (action) {
                    case 'scope':
                      onEditScope(state.scope);
                    case 'rescan':
                      onRescanSkipped();
                    case 'disconnect':
                      onDisconnect();
                  }
                },
                itemBuilder: (ctx) => [
                  PopupMenuItem(
                    value: 'scope',
                    child: Text(context.tr('connectedServices.editSourcesBtn')),
                  ),
                  PopupMenuItem(
                    value: 'rescan',
                    child: Text(context.tr('connectedServices.rescanMissing')),
                  ),
                  PopupMenuItem(
                    value: 'disconnect',
                    child: Text(
                      context.tr('connectedServices.disconnectBtn'),
                      style: const TextStyle(color: Colors.redAccent),
                    ),
                  ),
                ],
              ),
            ],
          ),

          const SizedBox(height: 12),
          const Divider(height: 1, color: AppColors.border),
          const SizedBox(height: 10),

          // Auto-sync Toggle Row
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.tr('connectedServices.autoSyncToggle'),
                      style: connFigtreeStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: AppColors.text,
                      ),
                    ),
                    Text(
                      state.lastSyncedAt != null
                          ? context.tr(
                              'connectedServices.lastSyncedAt',
                              namedArgs: {
                                'time': _formatSyncTime(
                                  context,
                                  state.lastSyncedAt!,
                                ),
                              },
                            )
                          : context.tr('connectedServices.autoSyncSubtitle'),
                      style: AppText.bodyS.copyWith(color: AppColors.textSub),
                    ),
                  ],
                ),
              ),
              Switch.adaptive(
                key: ValueKey('autosync-switch-${state.provider.apiKey}'),
                value: state.scope.autoSyncEnabled,
                onChanged: onToggleAutoSync,
              ),
            ],
          ),

          const SizedBox(height: 12),

          // Manual Sync Button + Edit Checkboxes Button
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: ValueKey('sync-now-btn-${state.provider.apiKey}'),
                onPressed: busy ? null : onSyncNow,
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.surface2,
                  foregroundColor: AppColors.text,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: const BorderSide(color: AppColors.borderAct),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                ),
                icon: busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync_rounded, size: 17),
                label: Text(
                  context.tr('connectedServices.syncNowBtn'),
                  style: connFigtreeStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              OutlinedButton.icon(
                key: ValueKey('edit-scope-btn-${state.provider.apiKey}'),
                onPressed: busy ? null : () => onEditScope(state.scope),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.textSub,
                  side: const BorderSide(color: AppColors.border),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
                icon: const Icon(Icons.checklist_rounded, size: 17),
                label: Text(
                  context.tr('connectedServices.editSourcesBtn'),
                  style: connFigtreeStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),

          // Background Cloud Hydration Status (0 MB local)
          if (hydration.hasPendingWork || hydration.failedCount > 0) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: AppColors.bg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppColors.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.cloud_upload_outlined,
                        size: 16,
                        color: AppColors.textSub,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          hydration.paused
                              ? context.tr('connectedServices.hydrationPaused')
                              : _hydrationLabel(context, hydration),
                          style: AppText.bodyS.copyWith(color: AppColors.text),
                        ),
                      ),
                      if (hydration.hasPendingWork)
                        TextButton(
                          onPressed: () =>
                              onTogglePauseHydration(!hydration.paused),
                          style: TextButton.styleFrom(
                            minimumSize: Size.zero,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: Text(
                            hydration.paused
                                ? context.tr('connectedServices.resumeBtn')
                                : context.tr('connectedServices.pauseBtn'),
                            style: AppText.bodyS.copyWith(
                              color: AppColors.text,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      if (hydration.failedCount > 0)
                        TextButton(
                          onPressed: onRetryHydration,
                          style: TextButton.styleFrom(
                            minimumSize: Size.zero,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: Text(
                            context.tr('connectedServices.retryFailedBtn'),
                            style: AppText.bodyS.copyWith(
                              color: AppColors.text,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (hydration.hasPendingWork) ...[
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: hydration.fraction,
                        minHeight: 4,
                        backgroundColor: AppColors.surface2,
                        valueColor: AlwaysStoppedAnimation<Color>(brand.accent),
                      ),
                    ),
                    if (hydration.activeTitle != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        hydration.activeTitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.bodyS.copyWith(
                          color: AppColors.textSub,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _hydrationLabel(BuildContext context, HydrationProgress hydration) {
    final base = context.tr(
      'connectedServices.hydrationProgress',
      namedArgs: {
        'done': '${hydration.completedCount}',
        'total': '${hydration.totalTracked}',
      },
    );
    final eta = hydration.estimatedRemaining;
    if (eta == null || hydration.queuedCount <= 0) return base;
    final totalSec = eta.inSeconds;
    final String etaText;
    if (totalSec < 60) {
      etaText = context.tr(
        'connectedServices.hydrationEtaSeconds',
        namedArgs: {'sec': '${totalSec < 1 ? 1 : totalSec}'},
      );
    } else if (totalSec < 3600) {
      final mins = (totalSec / 60).ceil();
      etaText = context.tr(
        'connectedServices.hydrationEtaMinutes',
        namedArgs: {'min': '$mins'},
      );
    } else {
      final hours = totalSec ~/ 3600;
      final mins = ((totalSec % 3600) / 60).ceil();
      etaText = context.tr(
        'connectedServices.hydrationEtaHours',
        namedArgs: {'hours': '$hours', 'min': '$mins'},
      );
    }
    return '$base · $etaText';
  }

  String _buildScopeSummary(BuildContext context, ConnectedSyncScope scope) {
    final parts = <String>[];
    if (scope.syncLikes) {
      parts.add(context.tr('connectedServices.likedTracks'));
    }
    if (scope.selectedPlaylists.isNotEmpty) {
      parts.add(
        context.tr(
          'connectedServices.playlistsSelectedCount',
          namedArgs: {'count': '${scope.selectedPlaylists.length}'},
        ),
      );
    }
    if (parts.isEmpty) {
      return context.tr('connectedServices.nothingSelected');
    }
    return parts.join(' · ');
  }

  String _formatSyncTime(BuildContext context, DateTime dt) {
    final diff = DateTime.now().difference(dt);
    if (diff.inMinutes < 1) return context.tr('connectedServices.justNow');
    if (diff.inMinutes < 60) {
      return '${diff.inMinutes} ${context.tr('connectedServices.minAgo')}';
    }
    return DateFormat('HH:mm, dd MMM').format(dt);
  }
}

/// Compact discovery card placed in `ImportMusicScreen` / `DesktopImportWorkspace`
/// so users looking to import their library immediately find Connected Services.
class ConnectedServicesImportBanner extends StatelessWidget {
  const ConnectedServicesImportBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => context.pushNamed(AppRouterNames.settings),
      borderRadius: AppRadius.cardBR,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: AppRadius.cardBR,
          border: Border.all(color: AppColors.border),
        ),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: AppColors.surface2,
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(
                Icons.sync_alt_rounded,
                color: AppColors.text,
                size: 20,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    context.tr('connectedServices.importBannerTitle'),
                    style: connOutfitStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    context.tr('connectedServices.importBannerSubtitle'),
                    style: AppText.bodyS.copyWith(color: AppColors.textSub),
                  ),
                ],
              ),
            ),
            const Icon(
              Icons.chevron_right_rounded,
              color: AppColors.textSub,
              size: 22,
            ),
          ],
        ),
      ),
    );
  }
}

class _ProviderBrand {
  const _ProviderBrand({
    required this.title,
    required this.shortMark,
    required this.accent,
    required this.disconnectedHint,
  });

  final String title;
  final String shortMark;
  final Color accent;
  final String disconnectedHint;

  static _ProviderBrand of(
    ConnectedMusicProvider provider,
    BuildContext context,
  ) => switch (provider) {
    ConnectedMusicProvider.spotify => _ProviderBrand(
      title: 'Spotify',
      shortMark: 'SP',
      accent: const Color(0xFF1ED760),
      disconnectedHint: context.tr('connectedServices.spotifyHint'),
    ),
    ConnectedMusicProvider.yandexMusic => _ProviderBrand(
      title: context.tr('connectedServices.yandexTitle'),
      shortMark: 'ЯМ',
      accent: const Color(0xFFFFCC00),
      disconnectedHint: context.tr('connectedServices.yandexHint'),
    ),
    ConnectedMusicProvider.soundcloud => _ProviderBrand(
      title: 'SoundCloud',
      shortMark: 'SC',
      accent: const Color(0xFFFF5500),
      disconnectedHint: context.tr('connectedServices.soundcloudHint'),
    ),
  };
}

class _BrandIconBadge extends StatelessWidget {
  const _BrandIconBadge({required this.brand});

  final _ProviderBrand brand;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: brand.accent.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: brand.accent.withValues(alpha: 0.35)),
      ),
      child: Text(
        brand.shortMark,
        style: connOutfitStyle(
          fontSize: 13,
          fontWeight: FontWeight.w800,
          color: brand.accent,
        ),
      ),
    );
  }
}

class _ProfileOrBrandAvatar extends StatelessWidget {
  const _ProfileOrBrandAvatar({required this.profile, required this.brand});

  final ConnectedAccountProfile profile;
  final _ProviderBrand brand;

  @override
  Widget build(BuildContext context) {
    if (profile.avatarUrl != null && profile.avatarUrl!.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: CachedNetworkImage(
          imageUrl: profile.avatarUrl!,
          width: 40,
          height: 40,
          fit: BoxFit.cover,
          errorWidget: (_, _, _) => _BrandIconBadge(brand: brand),
        ),
      );
    }
    return _BrandIconBadge(brand: brand);
  }
}
