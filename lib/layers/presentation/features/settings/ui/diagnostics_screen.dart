import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/workspace/account_workspace_controller.dart';
import 'package:owlsonic/core/telemetry/app_diagnostics_log.dart';
import 'package:owlsonic/core/telemetry/crash_reporter.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/snackbars/custom_snack_bar.dart';

/// In-app live diagnostics & structured event log inspector.
class DiagnosticsScreen extends StatefulWidget {
  const DiagnosticsScreen({super.key});

  @override
  State<DiagnosticsScreen> createState() => _DiagnosticsScreenState();
}

class _DiagnosticsScreenState extends State<DiagnosticsScreen> {
  DiagnosticCategory? _selectedCategory;
  bool _errorsOnly = false;
  int? _expandedIndex;

  String? get _activeWorkspaceKey =>
      getIt.isRegistered<AccountWorkspaceController>()
      ? getIt<AccountWorkspaceController>().currentWorkspace.key
      : null;

  Future<void> _copyReport() async {
    final report = AppDiagnosticsLog.instance.exportReport(
      workspaceKey: _activeWorkspaceKey,
    );
    await Clipboard.setData(ClipboardData(text: report));
    if (!mounted) return;
    CustomSnackBar.success(context, context.tr('diagnostics.reportCopied'));
  }

  Future<void> _clearLogs() async {
    await AppDiagnosticsLog.instance.clear();
    if (!mounted) return;
    setState(() => _expandedIndex = null);
    CustomSnackBar.info(context, context.tr('diagnostics.cleared'));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        title: Text(context.tr('diagnostics.title'), style: AppText.display3),
        actions: [
          TextButton.icon(
            key: const ValueKey('diagnostics-copy-report'),
            onPressed: _copyReport,
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: Text(context.tr('diagnostics.copyReport')),
          ),
          IconButton(
            key: const ValueKey('diagnostics-clear'),
            tooltip: context.tr('diagnostics.clear'),
            onPressed: _clearLogs,
            icon: const Icon(Icons.delete_outline_rounded, size: 20),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: ValueListenableBuilder<int>(
        valueListenable: AppDiagnosticsLog.instance.version,
        builder: (context, _, _) {
          final summary = AppDiagnosticsLog.instance.summarize();
          final entries = AppDiagnosticsLog.instance.snapshot(
            category: _selectedCategory,
            errorsOnly: _errorsOnly,
          );
          return Column(
            children: [
              _SummaryStrip(
                summary: summary,
                workspaceKey: _activeWorkspaceKey,
              ),
              _FilterBar(
                selected: _selectedCategory,
                errorsOnly: _errorsOnly,
                onSelect: (cat, errorsOnly) {
                  setState(() {
                    _selectedCategory = cat;
                    _errorsOnly = errorsOnly;
                    _expandedIndex = null;
                  });
                },
              ),
              const Divider(height: 1, thickness: 1, color: AppColors.border),
              Expanded(
                child: entries.isEmpty
                    ? Center(
                        child: Text(
                          context.tr('diagnostics.empty'),
                          style: AppText.bodyM.copyWith(
                            color: AppColors.textSub,
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        itemCount: entries.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (context, index) {
                          final entry = entries[index];
                          final expanded = _expandedIndex == index;
                          return _DiagnosticRow(
                            entry: entry,
                            expanded: expanded,
                            onTap: () => setState(
                              () => _expandedIndex = expanded ? null : index,
                            ),
                          );
                        },
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _SummaryStrip extends StatelessWidget {
  const _SummaryStrip({required this.summary, required this.workspaceKey});

  final DiagnosticsSummary summary;
  final String? workspaceKey;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      color: AppColors.surface,
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        children: [
          _MetricPill(
            label: context.tr('diagnostics.errors'),
            value: '${summary.errorCount}',
            accent: summary.errorCount > 0 ? AppColors.error : null,
          ),
          _MetricPill(
            label: context.tr('diagnostics.warnings'),
            value: '${summary.warningCount}',
            accent: summary.warningCount > 0 ? Colors.amber : null,
          ),
          _MetricPill(
            label: context.tr('diagnostics.playbackStart'),
            value: summary.playbackAvgMs == null
                ? '—'
                : '${summary.playbackAvgMs}ms (p95 ${summary.playbackP95Ms}ms)',
          ),
          _MetricPill(
            label: context.tr('diagnostics.waveStart'),
            value: summary.waveAvgMs == null
                ? '${summary.waveErrorCount} err'
                : '${summary.waveAvgMs}ms (${summary.waveErrorCount} err)',
          ),
          _MetricPill(
            label: context.tr('diagnostics.apiCalls'),
            value:
                '${summary.apiCallCount} (${summary.apiSlowCount} slow, ${summary.apiErrorCount} err)',
          ),
          if (workspaceKey != null)
            _MetricPill(
              label: context.tr('diagnostics.workspace'),
              value: workspaceKey!,
            ),
        ],
      ),
    );
  }
}

class _MetricPill extends StatelessWidget {
  const _MetricPill({
    required this.label,
    required this.value,
    this.accent,
  });

  final String label;
  final String value;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: AppColors.bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: (accent ?? AppColors.border).withValues(alpha: 0.6),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$label: ',
            style: AppText.bodyXS.copyWith(color: AppColors.textSub),
          ),
          Text(
            value,
            style: AppText.bodyXS.copyWith(
              color: accent ?? AppColors.text,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _FilterBar extends StatelessWidget {
  const _FilterBar({
    required this.selected,
    required this.errorsOnly,
    required this.onSelect,
  });

  final DiagnosticCategory? selected;
  final bool errorsOnly;
  final void Function(DiagnosticCategory? category, bool errorsOnly) onSelect;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          _chip(
            label: context.tr('diagnostics.filterAll'),
            active: selected == null && !errorsOnly,
            onTap: () => onSelect(null, false),
          ),
          const SizedBox(width: 8),
          _chip(
            label: context.tr('diagnostics.filterErrors'),
            active: errorsOnly,
            onTap: () => onSelect(null, true),
          ),
          for (final cat in DiagnosticCategory.values) ...[
            const SizedBox(width: 8),
            _chip(
              label: cat.name,
              active: !errorsOnly && selected == cat,
              onTap: () => onSelect(cat, false),
            ),
          ],
        ],
      ),
    );
  }

  Widget _chip({
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) => ChoiceChip(
    label: Text(label),
    selected: active,
    onSelected: (_) => onTap(),
    visualDensity: VisualDensity.compact,
  );
}

class _DiagnosticRow extends StatelessWidget {
  const _DiagnosticRow({
    required this.entry,
    required this.expanded,
    required this.onTap,
  });

  final DiagnosticEntry entry;
  final bool expanded;
  final VoidCallback onTap;

  Color get _levelColor => switch (entry.level) {
    AppLogLevel.fatal || AppLogLevel.error => AppColors.error,
    AppLogLevel.warning => Colors.amber,
    AppLogLevel.info => AppColors.accent,
    AppLogLevel.debug => AppColors.muted,
  };

  String _formatTime(DateTime dt) {
    final local = dt.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final ss = local.second.toString().padLeft(2, '0');
    final ms = local.millisecond.toString().padLeft(3, '0');
    return '$hh:$mm:$ss.$ms';
  }

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: entry.isError
                ? AppColors.error.withValues(alpha: 0.45)
                : AppColors.border,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: _levelColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  _formatTime(entry.timestamp),
                  style: AppText.bodyXS.copyWith(
                    color: AppColors.muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    entry.operation,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyS.copyWith(
                      color: AppColors.text,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (entry.durationMs != null) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.bg,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '${entry.durationMs}ms',
                      style: AppText.bodyXS.copyWith(
                        color: entry.durationMs! >= 1000
                            ? Colors.amber
                            : AppColors.textSub,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ],
            ),
            if (entry.message.isNotEmpty && entry.message != entry.operation) ...[
              const SizedBox(height: 4),
              Text(
                entry.message,
                maxLines: expanded ? 12 : 2,
                overflow: TextOverflow.ellipsis,
                style: AppText.bodyXS.copyWith(color: AppColors.textSub),
              ),
            ],
            if (expanded) ...[
              if (entry.fields != null && entry.fields!.isNotEmpty) ...[
                const SizedBox(height: 8),
                SelectableText(
                  entry.fields.toString(),
                  style: AppText.bodyXS.copyWith(color: AppColors.textSub),
                ),
              ],
              if (entry.error != null) ...[
                const SizedBox(height: 8),
                SelectableText(
                  entry.error!,
                  style: AppText.bodyXS.copyWith(color: AppColors.error),
                ),
              ],
              if (entry.stackTrace != null) ...[
                const SizedBox(height: 6),
                SelectableText(
                  entry.stackTrace!,
                  style: AppText.bodyXS.copyWith(
                    color: AppColors.muted,
                    fontSize: 10.5,
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
