import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/telemetry/app_diagnostics_log.dart';
import 'package:owlsonic/core/telemetry/crash_reporter.dart';

void main() {
  group('AppDiagnosticsLog', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('owl_diag_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('records, scrubs secrets, persists JSONL, and reloads on next launch', () async {
      final log = AppDiagnosticsLog(
        maxEntries: 50,
        directoryProvider: () async => tempDir,
      );
      await log.initialize();

      log.record(
        level: AppLogLevel.info,
        operation: 'playback.ready',
        message: 'Playback ready (cloud) in 320ms',
        durationMs: 320,
        fields: {'source_category': 'cloud'},
      );
      log.record(
        level: AppLogLevel.error,
        operation: 'wave.start_failed',
        message: 'Failed with Bearer secret_token_123 and https://r2.example.com/a?X-Amz-Signature=deadbeef',
        error: StateError('bad wave'),
      );
      await log.flush();

      final summary = log.summarize();
      expect(summary.totalEvents, 2);
      expect(summary.errorCount, 1);
      expect(summary.playbackStartCount, 1);
      expect(summary.playbackAvgMs, 320);
      expect(summary.playbackP95Ms, 320);
      expect(summary.waveErrorCount, 1);

      final report = log.exportReport(
        appVersion: '0.1.0',
        workspaceKey: 'account:abc',
      );
      expect(report, isNot(contains('secret_token_123')));
      expect(report, isNot(contains('deadbeef')));
      final decoded = jsonDecode(report) as Map<String, dynamic>;
      expect((decoded['events'] as List).length, 2);

      // Reload from disk in a fresh instance
      final reloaded = AppDiagnosticsLog(
        maxEntries: 50,
        directoryProvider: () async => tempDir,
      );
      await reloaded.initialize();
      expect(reloaded.snapshot().length, 2);
      expect(reloaded.snapshot(errorsOnly: true).length, 1);
      expect(
        reloaded.snapshot(category: DiagnosticCategory.wave).single.operation,
        'wave.start_failed',
      );
    });

    test('rotates JSONL file when maxFileBytes is exceeded', () async {
      final log = AppDiagnosticsLog(
        maxEntries: 20,
        maxFileBytes: 400,
        directoryProvider: () async => tempDir,
      );
      await log.initialize();

      for (var i = 0; i < 15; i++) {
        log.record(
          level: AppLogLevel.info,
          operation: 'playback.ready',
          message: 'Entry $i with padding to force rotation',
          durationMs: 100 + i * 10,
        );
      }
      await log.flush();

      final prev = File('${tempDir.path}/${AppDiagnosticsLog.prevFileName}');
      expect(await prev.exists(), isTrue);
      expect(log.snapshot().length, 15);
    });
  });
}
