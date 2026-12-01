import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/telemetry/crash_reporter.dart';
import 'package:owlsonic/core/telemetry/diagnostics_scrubber.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// High-level diagnostic category derived from the event's `operation`.
enum DiagnosticCategory {
  playback,
  wave,
  sync,
  network,
  workspace,
  crash,
  app,
}

/// One structured diagnostic event stored in memory and in the rolling JSONL log.
final class DiagnosticEntry {
  const DiagnosticEntry({
    required this.timestamp,
    required this.level,
    required this.category,
    required this.operation,
    required this.message,
    this.durationMs,
    this.fields,
    this.error,
    this.stackTrace,
  });

  final DateTime timestamp;
  final AppLogLevel level;
  final DiagnosticCategory category;
  final String operation;
  final String message;
  final int? durationMs;
  final Map<String, Object?>? fields;
  final String? error;
  final String? stackTrace;

  bool get isError =>
      level == AppLogLevel.error || level == AppLogLevel.fatal;

  bool get isWarningOrWorse => level.index >= AppLogLevel.warning.index;

  Map<String, Object?> toJson() => <String, Object?>{
    'ts': timestamp.toUtc().toIso8601String(),
    'level': level.name,
    'cat': category.name,
    'op': operation,
    'msg': message,
    if (durationMs != null) 'ms': durationMs,
    if (fields != null && fields!.isNotEmpty) 'fields': fields,
    if (error != null && error!.isNotEmpty) 'err': error,
    if (stackTrace != null && stackTrace!.isNotEmpty) 'stack': stackTrace,
  };

  static DiagnosticEntry? tryFromJson(Map<String, dynamic> json) {
    final tsRaw = json['ts'];
    final opRaw = json['op'];
    final msgRaw = json['msg'];
    if (tsRaw is! String || opRaw is! String || msgRaw is! String) return null;
    final ts = DateTime.tryParse(tsRaw);
    if (ts == null) return null;
    final levelName = json['level'] as String? ?? 'info';
    final level = AppLogLevel.values.firstWhere(
      (l) => l.name == levelName,
      orElse: () => AppLogLevel.info,
    );
    final catName = json['cat'] as String?;
    final category = catName == null
        ? AppDiagnosticsLog.categorize(opRaw, level)
        : DiagnosticCategory.values.firstWhere(
            (c) => c.name == catName,
            orElse: () => AppDiagnosticsLog.categorize(opRaw, level),
          );
    final rawFields = json['fields'];
    return DiagnosticEntry(
      timestamp: ts.toUtc(),
      level: level,
      category: category,
      operation: opRaw,
      message: msgRaw,
      durationMs: (json['ms'] as num?)?.toInt(),
      fields: rawFields is Map
          ? Map<String, Object?>.from(rawFields)
          : null,
      error: json['err'] as String?,
      stackTrace: json['stack'] as String?,
    );
  }
}

final class DiagnosticsSummary {
  const DiagnosticsSummary({
    required this.totalEvents,
    required this.errorCount,
    required this.warningCount,
    required this.playbackStartCount,
    required this.playbackAvgMs,
    required this.playbackP95Ms,
    required this.waveStartCount,
    required this.waveErrorCount,
    required this.waveAvgMs,
    required this.apiCallCount,
    required this.apiErrorCount,
    required this.apiSlowCount,
    required this.syncPassCount,
    required this.syncErrorCount,
  });

  final int totalEvents;
  final int errorCount;
  final int warningCount;
  final int playbackStartCount;
  final int? playbackAvgMs;
  final int? playbackP95Ms;
  final int waveStartCount;
  final int waveErrorCount;
  final int? waveAvgMs;
  final int apiCallCount;
  final int apiErrorCount;
  final int apiSlowCount;
  final int syncPassCount;
  final int syncErrorCount;

  Map<String, Object?> toJson() => <String, Object?>{
    'total_events': totalEvents,
    'errors': errorCount,
    'warnings': warningCount,
    'playback_starts': playbackStartCount,
    if (playbackAvgMs != null) 'playback_avg_ms': playbackAvgMs,
    if (playbackP95Ms != null) 'playback_p95_ms': playbackP95Ms,
    'wave_starts': waveStartCount,
    'wave_errors': waveErrorCount,
    if (waveAvgMs != null) 'wave_avg_ms': waveAvgMs,
    'api_calls': apiCallCount,
    'api_errors': apiErrorCount,
    'api_slow_ge_1000ms': apiSlowCount,
    'sync_passes': syncPassCount,
    'sync_errors': syncErrorCount,
  };
}

/// Process-wide structured diagnostics ring buffer + rolling JSONL file.
///
/// Works offline and without any external API keys, scrubs secrets/signed URLs
/// via [scrubDiagnostics], and powers both the in-app Diagnostics Inspector and
/// one-click bug report export.
class AppDiagnosticsLog {
  AppDiagnosticsLog({
    this.maxEntries = 500,
    this.maxFileBytes = 2 * 1024 * 1024,
    Future<Directory> Function()? directoryProvider,
  }) : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  static final AppDiagnosticsLog instance = AppDiagnosticsLog();

  static const fileName = 'owlsonic_diagnostics.jsonl';
  static const prevFileName = 'owlsonic_diagnostics.prev.jsonl';

  final int maxEntries;
  final int maxFileBytes;
  final Future<Directory> Function() _directoryProvider;

  final ListQueue<DiagnosticEntry> _entries = ListQueue<DiagnosticEntry>();
  final ValueNotifier<int> version = ValueNotifier<int>(0);

  File? _file;
  Directory? _dir;
  Future<void> _ioSerial = Future.value();
  bool _initialized = false;

  /// Current directory containing the JSONL log file, if initialized.
  String? get logDirectoryPath => _dir?.path;
  String? get logFilePath => _file?.path;

  /// Returns entries newest-first for UI display.
  List<DiagnosticEntry> snapshot({
    DiagnosticCategory? category,
    bool errorsOnly = false,
  }) {
    final list = _entries.where((e) {
      if (errorsOnly && !e.isWarningOrWorse) return false;
      if (category != null && e.category != category) return false;
      return true;
    }).toList(growable: false);
    return list.reversed.toList(growable: false);
  }

  /// Initializes disk backing and reloads the tail of the previous log file so
  /// errors from a prior session remain visible after restart.
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final dir = await _directoryProvider();
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      _dir = dir;
      final file = File(p.join(dir.path, fileName));
      _file = file;
      if (await file.exists()) {
        final lines = await file.readAsLines();
        final tail = lines.length > maxEntries
            ? lines.sublist(lines.length - maxEntries)
            : lines;
        for (final line in tail) {
          if (line.trim().isEmpty) continue;
          try {
            final decoded = jsonDecode(line);
            if (decoded is Map<String, dynamic>) {
              final entry = DiagnosticEntry.tryFromJson(decoded);
              if (entry != null) {
                _pushMemory(entry);
              }
            }
          } catch (_) {}
        }
        version.value++;
      }
    } catch (_) {
      // Never block app startup if disk logging cannot initialize.
    }
  }

  /// Records one structured entry to memory and appends it asynchronously to
  /// the rolling JSONL file.
  void record({
    required AppLogLevel level,
    required String operation,
    required String message,
    int? durationMs,
    Map<String, Object?>? fields,
    Object? error,
    StackTrace? stackTrace,
  }) {
    final safeOp = _sanitizeOperation(operation);
    final safeMsg = _truncate(scrubDiagnostics(message), 400);
    final safeErr = error == null
        ? null
        : _truncate(scrubDiagnostics(error.toString()), 400);
    final safeStack = stackTrace == null
        ? null
        : _truncateStack(scrubDiagnostics(stackTrace.toString()));
    final safeFields = _scrubFields(fields);
    final entry = DiagnosticEntry(
      timestamp: DateTime.now().toUtc(),
      level: level,
      category: categorize(safeOp, level),
      operation: safeOp,
      message: safeMsg,
      durationMs: durationMs,
      fields: safeFields,
      error: safeErr,
      stackTrace: safeStack,
    );
    _pushMemory(entry);
    version.value++;
    _appendDisk(entry);
  }

  void _pushMemory(DiagnosticEntry entry) {
    _entries.addLast(entry);
    while (_entries.length > maxEntries) {
      _entries.removeFirst();
    }
  }

  void _appendDisk(DiagnosticEntry entry) {
    final file = _file;
    if (file == null) return;
    final line = '${jsonEncode(entry.toJson())}\n';
    _ioSerial = _ioSerial
        .then((_) async {
          try {
            if (await file.exists()) {
              final len = await file.length();
              if (len >= maxFileBytes) {
                final prev = File(p.join(file.parent.path, prevFileName));
                if (await prev.exists()) await prev.delete();
                await file.rename(prev.path);
              }
            }
            await file.writeAsString(
              line,
              mode: FileMode.append,
              flush: false,
            );
          } catch (_) {}
        })
        .catchError((Object _) {});
  }

  Future<void> flush() => _ioSerial;

  Future<void> clear() async {
    _entries.clear();
    version.value++;
    final file = _file;
    if (file == null) return;
    _ioSerial = _ioSerial
        .then((_) async {
          try {
            if (await file.exists()) await file.delete();
            final prev = File(p.join(file.parent.path, prevFileName));
            if (await prev.exists()) await prev.delete();
          } catch (_) {}
        })
        .catchError((Object _) {});
    await _ioSerial;
  }

  DiagnosticsSummary summarize() {
    var errorCount = 0;
    var warningCount = 0;
    final playbackLatencies = <int>[];
    final waveLatencies = <int>[];
    var waveErrorCount = 0;
    var apiCallCount = 0;
    var apiErrorCount = 0;
    var apiSlowCount = 0;
    var syncPassCount = 0;
    var syncErrorCount = 0;

    for (final e in _entries) {
      if (e.isError) {
        errorCount++;
      } else if (e.level == AppLogLevel.warning) {
        warningCount++;
      }

      if (e.operation == 'playback.ready' && e.durationMs != null) {
        playbackLatencies.add(e.durationMs!);
      } else if (e.operation == 'wave.started' && e.durationMs != null) {
        waveLatencies.add(e.durationMs!);
      } else if (e.category == DiagnosticCategory.wave && e.isWarningOrWorse) {
        waveErrorCount++;
      } else if (e.category == DiagnosticCategory.network) {
        apiCallCount++;
        if (e.isWarningOrWorse) apiErrorCount++;
        if ((e.durationMs ?? 0) >= 1000) apiSlowCount++;
      } else if (e.operation == 'sync.completed') {
        syncPassCount++;
      } else if (e.category == DiagnosticCategory.sync && e.isWarningOrWorse) {
        syncErrorCount++;
      }
    }

    return DiagnosticsSummary(
      totalEvents: _entries.length,
      errorCount: errorCount,
      warningCount: warningCount,
      playbackStartCount: playbackLatencies.length,
      playbackAvgMs: _avg(playbackLatencies),
      playbackP95Ms: _p95(playbackLatencies),
      waveStartCount: waveLatencies.length,
      waveErrorCount: waveErrorCount,
      waveAvgMs: _avg(waveLatencies),
      apiCallCount: apiCallCount,
      apiErrorCount: apiErrorCount,
      apiSlowCount: apiSlowCount,
      syncPassCount: syncPassCount,
      syncErrorCount: syncErrorCount,
    );
  }

  /// Builds a scrubbed, shareable JSON diagnostic bundle (summary + recent events).
  String exportReport({
    String? appVersion,
    String? workspaceKey,
    int maxExportEvents = 120,
  }) {
    final recent = snapshot().take(maxExportEvents).toList(growable: false);
    final payload = <String, Object?>{
      'generated_at': DateTime.now().toUtc().toIso8601String(),
      'platform': Platform.operatingSystem,
      'os_version': Platform.operatingSystemVersion,
      'app_version': ?appVersion,
      'workspace': ?workspaceKey,
      'summary': summarize().toJson(),
      'events': [for (final e in recent) e.toJson()],
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  static String _sanitizeOperation(String operation) {
    final trimmed = operation.trim();
    if (trimmed.isEmpty) return 'application.event';
    final cleaned = trimmed.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    return cleaned.length <= 64 ? cleaned : cleaned.substring(0, 64);
  }

  static DiagnosticCategory categorize(String operation, AppLogLevel level) {
    final op = operation.toLowerCase();
    if (level == AppLogLevel.fatal ||
        op.startsWith('flutter.') ||
        op.startsWith('bootstrap.')) {
      return DiagnosticCategory.crash;
    }
    if (op.contains('wave')) return DiagnosticCategory.wave;
    if (op.contains('playback') ||
        op.contains('player') ||
        op.contains('audio_player')) {
      return DiagnosticCategory.playback;
    }
    if (op.contains('sync') || op.contains('hydration')) {
      return DiagnosticCategory.sync;
    }
    if (op.contains('api') || op.contains('http') || op.contains('network')) {
      return DiagnosticCategory.network;
    }
    if (op.contains('workspace') || op.contains('auth')) {
      return DiagnosticCategory.workspace;
    }
    return DiagnosticCategory.app;
  }

  static Map<String, Object?>? _scrubFields(Map<String, Object?>? raw) {
    if (raw == null || raw.isEmpty) return null;
    final out = <String, Object?>{};
    for (final entry in raw.entries) {
      final v = entry.value;
      if (v == null || v is num || v is bool) {
        out[entry.key] = v;
      } else {
        out[entry.key] = _truncate(scrubDiagnostics(v.toString()), 200);
      }
    }
    return out;
  }

  static String _truncate(String value, int maxLen) =>
      value.length <= maxLen ? value : '${value.substring(0, maxLen)}…';

  static String _truncateStack(String stack) {
    final lines = stack.split('\n');
    if (lines.length <= 12) return stack;
    return lines.take(12).join('\n');
  }

  static int? _avg(List<int> values) {
    if (values.isEmpty) return null;
    final sum = values.fold<int>(0, (a, b) => a + b);
    return (sum / values.length).round();
  }

  static int? _p95(List<int> values) {
    if (values.isEmpty) return null;
    final sorted = List<int>.of(values)..sort();
    final idx = ((sorted.length - 1) * 0.95).round();
    return sorted[idx];
  }
}
