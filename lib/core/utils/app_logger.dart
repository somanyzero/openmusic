import 'dart:developer' as dev;
import 'dart:async';

import 'package:owlsonic/core/telemetry/app_diagnostics_log.dart';
import 'package:owlsonic/core/telemetry/crash_reporter.dart';

class AppLogger {
  static CrashReporter _reporter = const NoopCrashReporter();

  static void configure(CrashReporter reporter) => _reporter = reporter;

  static Future<void> log(String message) => warning(message);

  static Future<void> debug(String message, {String? operation}) =>
      _write(message, level: AppLogLevel.debug, operation: operation);

  static Future<void> info(
    String message, {
    String? operation,
    int? durationMs,
    Map<String, Object?>? fields,
  }) => _write(
    message,
    level: AppLogLevel.info,
    operation: operation,
    durationMs: durationMs,
    fields: fields,
  );

  /// Records a structured metric/lifecycle event (e.g. `playback.ready`,
  /// `wave.started`, `sync.completed`) into local diagnostics.
  static void event(
    String operation, {
    String message = '',
    AppLogLevel level = AppLogLevel.info,
    int? durationMs,
    Map<String, Object?>? fields,
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppDiagnosticsLog.instance.record(
      level: level,
      operation: operation,
      message: message.isEmpty ? operation : message,
      durationMs: durationMs,
      fields: fields,
      error: error,
      stackTrace: stackTrace,
    );
    if (level.index >= AppLogLevel.warning.index) {
      unawaited(
        _reporter
            .addBreadcrumb(operation: operation, level: level)
            .catchError((Object _) {}),
      );
    }
  }

  static Future<void> warning(
    String message, {
    String? operation,
    int? durationMs,
    Map<String, Object?>? fields,
    Object? error,
    StackTrace? stackTrace,
  }) => _write(
    message,
    level: AppLogLevel.warning,
    operation: operation,
    durationMs: durationMs,
    fields: fields,
    error: error,
    stackTrace: stackTrace,
  );

  static Future<void> captureException(
    Object error,
    StackTrace stackTrace, {
    required String operation,
    String? message,
    String? occurrenceId,
    Map<String, Object?>? fields,
    bool fatal = false,
  }) async {
    dev.log(operation, name: 'AppLogger', level: fatal ? 1200 : 1000);
    AppDiagnosticsLog.instance.record(
      level: fatal ? AppLogLevel.fatal : AppLogLevel.error,
      operation: operation,
      message: message ?? error.toString(),
      fields: {
        ...?fields,
        'occurrence_id': ?occurrenceId,
      },
      error: error,
      stackTrace: stackTrace,
    );
    unawaited(
      _reporter
          .captureException(
            error,
            stackTrace,
            operation: operation,
            occurrenceId: occurrenceId,
            fatal: fatal,
          )
          .catchError((Object _) {}),
    );
  }

  static Future<void> _write(
    String message, {
    required AppLogLevel level,
    String? operation,
    int? durationMs,
    Map<String, Object?>? fields,
    Object? error,
    StackTrace? stackTrace,
  }) async {
    final op = operation ?? 'application.${level.name}';
    dev.log(op, name: 'AppLogger', level: _developerLevel(level));
    if (level != AppLogLevel.debug) {
      AppDiagnosticsLog.instance.record(
        level: level,
        operation: op,
        message: message,
        durationMs: durationMs,
        fields: fields,
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (level.index >= AppLogLevel.warning.index) {
      unawaited(
        _reporter
            .addBreadcrumb(operation: op, level: level)
            .catchError((Object _) {}),
      );
    }
  }

  static int _developerLevel(AppLogLevel level) => switch (level) {
    AppLogLevel.debug => 500,
    AppLogLevel.info => 800,
    AppLogLevel.warning => 900,
    AppLogLevel.error => 1000,
    AppLogLevel.fatal => 1200,
  };
}
