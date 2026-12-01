import 'package:owlsonic/core/services/ingestion/publication_status_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/server_capabilities_service.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_service.dart';
import 'package:owlsonic/core/services/ingestion/sharing_service.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/core/utils/locale_keys_v2.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/track/track_bloc.dart';

/// The account-level "contribute to OwlSonic Streaming" choice and the status
/// of the files sent because of it. One decision per account, off until the
/// user turns it on; there is no per-file prompt anywhere.
class SharingSettingsSection extends StatelessWidget {
  const SharingSettingsSection({super.key});

  @override
  Widget build(BuildContext context) => !getIt.isRegistered<SharingService>()
      ? const SizedBox.shrink()
      : SharingSettingsView(
          sharing: getIt<SharingService>(),
          watchJobs: getIt<AudioIngestionService>().watchFor,
          scope: getIt<AccountScope>(),
          capabilities: getIt<ServerCapabilitiesService>().state,
          onCancel: getIt<AudioIngestionService>().cancel,
          publication: getIt<PublicationStatusService>(),
          canRetry: getIt<AudioIngestionService>().canRetry,
          onRetry: (id) async {
            await getIt<AudioIngestionService>().retry(id);
          },
        );
}

class SharingSettingsView extends StatefulWidget {
  const SharingSettingsView({
    super.key,
    required this.sharing,
    required this.watchJobs,
    required this.scope,
    required this.capabilities,
    required this.onCancel,
    this.publication,
    this.canRetry,
    this.onRetry,
  });

  /// Publication status of the contributions (server side); optional so the
  /// view also works without it.
  final PublicationStatusService? publication;
  final bool Function(AudioIngestionJob job)? canRetry;
  final Future<void> Function(String jobId)? onRetry;

  final SharingService sharing;
  final Stream<List<AudioIngestionJob>> Function(String ownerKey) watchJobs;
  final AccountScope scope;
  final ValueListenable<CapabilitiesState> capabilities;
  final Future<void> Function(String jobId) onCancel;

  @override
  State<SharingSettingsView> createState() => _SharingSettingsViewState();
}

class _SharingSettingsViewState extends State<SharingSettingsView> {
  bool _busy = false;
  bool _reconsent = false;
  bool _failed = false;
  bool _justTurnedOff = false;

  void _onScopeChanged(String? previous, String? next) {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _reconsent = false;
      _failed = false;
      _justTurnedOff = false;
    });
    if (next != null) {
      if (!widget.capabilities.value.capabilities.sharingAutoPublish) {
        widget.sharing.refresh();
      }
      widget.publication?.refresh();
    }
  }

  @override
  void initState() {
    super.initState();
    widget.scope.addListener(_onScopeChanged);
    if (!widget.capabilities.value.capabilities.sharingAutoPublish) {
      widget.sharing.refresh();
    }
    // One read when the screen opens (throttled); no polling.
    widget.publication?.refresh();
  }

  @override
  void didUpdateWidget(covariant SharingSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scope != widget.scope) {
      oldWidget.scope.removeListener(_onScopeChanged);
      widget.scope.addListener(_onScopeChanged);
    }
  }

  @override
  void dispose() {
    widget.scope.removeListener(_onScopeChanged);
    super.dispose();
  }

  Future<void> _toggle(bool on) async {
    final state = widget.sharing.state.value;
    if (state == null || _busy) return;
    setState(() {
      _busy = true;
      _failed = false;
      _justTurnedOff = false;
    });
    var change = SharingChange.failed;
    if (on) {
      // The text on this screen is the text of `currentConsentVersion`; the
      // user confirms exactly that version once, for the whole account.
      final confirmed = await _confirm(context);
      if (confirmed == true) {
        change = await widget.sharing.optIn(
          shownConsentVersion: state.currentConsentVersion,
        );
      } else {
        change = SharingChange.done; // dismissed: nothing to report
      }
    } else {
      change = await widget.sharing.withdraw();
      _justTurnedOff = change == SharingChange.done;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _reconsent = change == SharingChange.needsReconsent;
      _failed = change == SharingChange.failed;
    });
  }

  static Future<bool?> _confirm(BuildContext context) => showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: AppColors.surface,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.cardBR),
      title: Text(
        ctx.tr(LocaleKeysV2.sharingConfirmTitle),
        style: AppText.bodyL,
      ),
      content: Text(
        ctx.tr(LocaleKeysV2.sharingDescription),
        style: AppText.bodyM,
      ),
      actions: [
        TextButton(
          key: const ValueKey('sharing-confirm-cancel'),
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(ctx.tr('common.cancel'), style: AppText.bodyM),
        ),
        TextButton(
          key: const ValueKey('sharing-confirm-ok'),
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(ctx.tr(LocaleKeysV2.sharingConfirmAction)),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<CapabilitiesState>(
        valueListenable: widget.capabilities,
        builder: (context, caps, _) {
          // The server has contribution off, auto-publishes verified tracks
          // without a per-user toggle, or nobody is signed in.
          if (widget.scope.ownerKey == null ||
              !caps.isEnabled(ServerFeature.sharedIngestion) ||
              caps.capabilities.sharingAutoPublish) {
            return const SizedBox.shrink();
          }
          return ValueListenableBuilder<SharingState?>(
            valueListenable: widget.sharing.state,
            builder: (context, state, _) => Column(
              key: const ValueKey('sharing-section'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.screenH,
                    20,
                    AppSpacing.screenH,
                    8,
                  ),
                  child: Text(
                    context.tr(LocaleKeysV2.sharingSectionTitle).toUpperCase(),
                    style: AppText.label,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.screenH,
                  ),
                  child: Container(
                    decoration: BoxDecoration(
                      color: AppColors.surface,
                      borderRadius: AppRadius.cardBR,
                      border: Border.all(color: AppColors.border),
                    ),
                    padding: const EdgeInsets.all(AppSpacing.xl),
                    child: _body(context, state),
                  ),
                ),
              ],
            ),
          );
        },
      );

  Widget _body(BuildContext context, SharingState? state) {
    final on = state?.contributeSharedAudio ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                context.tr(LocaleKeysV2.sharingTitle),
                style: AppText.bodyL,
              ),
            ),
            Switch.adaptive(
              key: const ValueKey('sharing-switch'),
              value: on,
              onChanged: state == null || _busy ? null : _toggle,
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          context.tr(LocaleKeysV2.sharingDescription),
          style: AppText.bodyM.copyWith(fontSize: 12),
        ),
        const SizedBox(height: 8),
        Text(
          key: const ValueKey('sharing-status'),
          context.tr(
            state == null
                ? LocaleKeysV2.sharingUnavailable
                : on
                ? LocaleKeysV2.sharingOn
                : LocaleKeysV2.sharingOff,
          ),
          style: AppText.bodyM.copyWith(fontSize: 12, color: AppColors.textSub),
        ),
        if (_reconsent || (state?.reconsentRequired ?? false))
          _note(
            context,
            LocaleKeysV2.sharingReconsent,
            key: 'sharing-reconsent',
          ),
        if (_failed)
          _note(context, LocaleKeysV2.sharingFailed, key: 'sharing-failed'),
        if (_justTurnedOff)
          _note(context, LocaleKeysV2.sharingOffNote, key: 'sharing-off-note'),
        const SizedBox(height: 12),
        const Divider(height: 1, thickness: 1, color: AppColors.border),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Text(
                context.tr(LocaleKeysV2.sharingContributions),
                style: AppText.label,
              ),
            ),
            if (widget.publication case final publication?)
              ValueListenableBuilder<bool>(
                valueListenable: publication.refreshing,
                builder: (context, refreshing, _) => IconButton(
                  key: const ValueKey('contributions-refresh'),
                  tooltip: context.tr(LocaleKeysV2.publicationRefresh),
                  onPressed: refreshing
                      ? null
                      : () => publication.refresh(force: true),
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
              ),
          ],
        ),
        if (widget.publication case final publication?)
          ValueListenableBuilder<bool>(
            valueListenable: publication.failed,
            builder: (context, failed, _) => failed
                ? _note(
                    context,
                    LocaleKeysV2.publicationRefreshFailed,
                    key: 'contributions-refresh-failed',
                  )
                : const SizedBox.shrink(),
          ),
        const SizedBox(height: 8),
        ContributionList(
          watchJobs: widget.watchJobs,
          scope: widget.scope,
          onCancel: widget.onCancel,
          statuses: widget.publication?.statuses,
          canRetry: widget.canRetry,
          onRetry: widget.onRetry,
        ),
      ],
    );
  }

  Widget _note(BuildContext context, String text, {required String key}) =>
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          context.tr(text),
          key: ValueKey(key),
          style: AppText.bodyM.copyWith(fontSize: 12),
        ),
      );
}

/// What happened to the files sent because of the choice above. A file that
/// is `done` has only been handed over: it is never called available here, the
/// server decides that after verification.
class ContributionList extends StatelessWidget {
  const ContributionList({
    super.key,
    required this.watchJobs,
    required this.scope,
    required this.onCancel,
    this.statuses,
    this.canRetry,
    this.onRetry,
  });

  final Stream<List<AudioIngestionJob>> Function(String ownerKey) watchJobs;
  final AccountScope scope;
  final Future<void> Function(String jobId) onCancel;

  /// Publication status by server session id (null: not known here).
  final ValueListenable<Map<String, PublicationStatus>>? statuses;
  final bool Function(AudioIngestionJob job)? canRetry;
  final Future<void> Function(String jobId)? onRetry;

  static final ValueNotifier<Map<String, PublicationStatus>> _emptyStatuses =
      ValueNotifier<Map<String, PublicationStatus>>(const {});

  @override
  Widget build(BuildContext context) {
    final owner = scope.ownerKey;
    if (owner == null) return const SizedBox.shrink();
    final trackState = context.watch<TrackBloc>().state;
    final tracks = trackState is TrackLoaded
        ? trackState.tracks
        : const <Track>[];
    return StreamBuilder<List<AudioIngestionJob>>(
      stream: watchJobs(owner),
      builder: (context, snapshot) {
        final list = snapshot.data ?? const <AudioIngestionJob>[];
        if (list.isEmpty) {
          return Text(
            context.tr(LocaleKeysV2.sharingNoContributions),
            key: const ValueKey('contributions-empty'),
            style: AppText.bodyM.copyWith(fontSize: 12),
          );
        }
        return ValueListenableBuilder<Map<String, PublicationStatus>>(
          valueListenable: statuses ?? _emptyStatuses,
          builder: (context, published, _) => Column(
            key: const ValueKey('contributions-list'),
            children: [
              for (final job in list.take(20))
                _JobRow(
                  job: job,
                  title: tracks
                      .where((t) => t.id == job.trackId)
                      .firstOrNull
                      ?.title,
                  publication: job.serverSessionId == null
                      ? null
                      : published[job.serverSessionId],
                  onCancel: () => onCancel(job.id),
                  onRetry: canRetry?.call(job) == true && onRetry != null
                      ? () => onRetry!(job.id)
                      : null,
                ),
            ],
          ),
        );
      },
    );
  }
}

class _JobRow extends StatelessWidget {
  const _JobRow({
    required this.job,
    required this.title,
    required this.onCancel,
    this.publication,
    this.onRetry,
  });

  final AudioIngestionJob job;
  final String? title;
  final VoidCallback onCancel;
  final PublicationStatus? publication;
  final VoidCallback? onRetry;

  bool get _active => switch (job.state) {
    AudioIngestionState.queued ||
    AudioIngestionState.hashing ||
    AudioIngestionState.uploading ||
    AudioIngestionState.finalizing ||
    AudioIngestionState.waitingForConsent => true,
    _ => false,
  };

  String _label() => switch (job.state) {
    AudioIngestionState.queued
        when job.attempts > 0 || job.nextAttemptAt != null =>
      LocaleKeysV2.sharingStateWillRetry,
    AudioIngestionState.queued ||
    AudioIngestionState.hashing => LocaleKeysV2.sharingStatePreparing,
    AudioIngestionState.uploading => LocaleKeysV2.sharingStateSending,
    AudioIngestionState.finalizing => LocaleKeysV2.sharingStateFinishing,
    AudioIngestionState.waitingForConsent =>
      LocaleKeysV2.sharingStateWaitingConsent,
    AudioIngestionState.done => switch (publication) {
      PublicationStatus.awaitingVerification =>
        LocaleKeysV2.publicationAwaiting,
      PublicationStatus.verifiedSharedReady => LocaleKeysV2.publicationVerified,
      PublicationStatus.temporarilyUnavailable =>
        LocaleKeysV2.publicationUnavailable,
      PublicationStatus.rejected => LocaleKeysV2.publicationRejected,
      PublicationStatus.revoked => LocaleKeysV2.publicationRevoked,
      // Not read yet, or not submitted / unknown: only what is certain.
      _ => LocaleKeysV2.sharingStateSent,
    },
    AudioIngestionState.cancelled => LocaleKeysV2.sharingStateCancelled,
    AudioIngestionState.failed => LocaleKeysV2.sharingStateFailed,
  };

  String? _reason() => job.state != AudioIngestionState.failed
      ? null
      : job.lastErrorCode == 'AUDIO_TOO_LARGE'
      ? LocaleKeysV2.sharingFailTooLarge
      : LocaleKeysV2.sharingFailGeneric;

  @override
  Widget build(BuildContext context) {
    final reason = _reason();
    return Padding(
      key: ValueKey('contribution-${job.id}'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title ?? context.tr(LocaleKeysV2.sharingUnknownTrack),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodyL.copyWith(fontSize: 13),
                ),
                Text(
                  [
                    context.tr(_label()),
                    if (reason != null) context.tr(reason),
                  ].join(' · '),
                  style: AppText.bodyM.copyWith(fontSize: 12),
                ),
              ],
            ),
          ),
          if (_active)
            TextButton(
              key: ValueKey('contribution-cancel-${job.id}'),
              onPressed: onCancel,
              child: Text(context.tr(LocaleKeysV2.sharingCancel)),
            ),
          if (onRetry != null)
            TextButton(
              key: ValueKey('contribution-retry-${job.id}'),
              onPressed: onRetry,
              child: Text(context.tr(LocaleKeysV2.publicationRetry)),
            ),
        ],
      ),
    );
  }
}
