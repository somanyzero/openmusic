import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum NetworkKind { unmetered, cellular, none, unknown }

/// What the device reports right now. A field the platform cannot report is
/// null: the policy then never assumes the favourable value.
@immutable
class DeviceConditions {
  const DeviceConditions({
    required this.network,
    this.charging,
    this.batteryPercent,
    this.lowPowerMode,
    this.playbackActive = false,
  });

  final NetworkKind network;
  final bool? charging;
  final int? batteryPercent;
  final bool? lowPowerMode;

  /// The player is playing right now.
  final bool playbackActive;
}

@immutable
class IngestionPolicySettings {
  const IngestionPolicySettings({
    this.allowCellular = false,
    this.requireCharging = false,
    this.minBatteryPercent = 30,
    this.cellularBytesPerDay = 50 * 1024 * 1024,
    this.pauseWhilePlayingOnCellular = true,
  });

  /// Off by default: contribution never spends mobile data unasked.
  final bool allowCellular;
  final bool requireCharging;

  /// Applied when the device is not known to be charging and the level is
  /// known.
  final int minBatteryPercent;
  final int cellularBytesPerDay;
  final bool pauseWhilePlayingOnCellular;

  IngestionPolicySettings copyWith({
    bool? allowCellular,
    bool? requireCharging,
    int? minBatteryPercent,
    int? cellularBytesPerDay,
    bool? pauseWhilePlayingOnCellular,
  }) => IngestionPolicySettings(
    allowCellular: allowCellular ?? this.allowCellular,
    requireCharging: requireCharging ?? this.requireCharging,
    minBatteryPercent: minBatteryPercent ?? this.minBatteryPercent,
    cellularBytesPerDay: cellularBytesPerDay ?? this.cellularBytesPerDay,
    pauseWhilePlayingOnCellular:
        pauseWhilePlayingOnCellular ?? this.pauseWhilePlayingOnCellular,
  );
}

enum DeferReason {
  offline,
  unknownNetwork,
  cellularNotAllowed,
  cellularBudget,
  needsCharging,
  lowBattery,
  lowPowerMode,
  playingOnCellular,
}

sealed class IngestionDecision {
  const IngestionDecision();
}

final class RunNow extends IngestionDecision {
  const RunNow();
}

/// Not now. [recheckAfter] is a hint; the worker also re-asks on a
/// connectivity change.
final class Defer extends IngestionDecision {
  const Defer(this.reason, this.recheckAfter);
  final DeferReason reason;
  final Duration recheckAfter;
}

/// Decides whether a contribution may run now. Pure: the same inputs give the
/// same answer. It limits when the app tries; it does not promise that the OS
/// keeps an upload alive in the background.
class IngestionPolicy {
  const IngestionPolicy(this.settings);

  final IngestionPolicySettings settings;

  IngestionDecision decide({
    required DeviceConditions conditions,
    required int jobBytes,
    required int cellularBytesUsedToday,
  }) {
    switch (conditions.network) {
      case NetworkKind.none:
        return const Defer(DeferReason.offline, Duration(minutes: 5));
      case NetworkKind.unknown:
        // Cannot tell Wi-Fi from mobile data: treat it as the costly case.
        if (!settings.allowCellular) {
          return const Defer(DeferReason.unknownNetwork, Duration(minutes: 5));
        }
      case NetworkKind.cellular:
        if (!settings.allowCellular) {
          return const Defer(
            DeferReason.cellularNotAllowed,
            Duration(minutes: 10),
          );
        }
      case NetworkKind.unmetered:
        break;
    }
    final metered = conditions.network != NetworkKind.unmetered;
    if (metered) {
      if (cellularBytesUsedToday + jobBytes > settings.cellularBytesPerDay) {
        return const Defer(DeferReason.cellularBudget, Duration(hours: 1));
      }
      if (settings.pauseWhilePlayingOnCellular && conditions.playbackActive) {
        return const Defer(DeferReason.playingOnCellular, Duration(minutes: 2));
      }
    }
    if (settings.requireCharging && conditions.charging != true) {
      return const Defer(DeferReason.needsCharging, Duration(minutes: 15));
    }
    if (conditions.lowPowerMode == true && conditions.charging != true) {
      return const Defer(DeferReason.lowPowerMode, Duration(minutes: 15));
    }
    final level = conditions.batteryPercent;
    if (conditions.charging != true &&
        level != null &&
        level < settings.minBatteryPercent) {
      return const Defer(DeferReason.lowBattery, Duration(minutes: 15));
    }
    return const RunNow();
  }
}

/// Settings kept on the device, shared by all accounts (it is a device
/// resource, not account data).
class IngestionPolicyStore {
  IngestionPolicyStore({SharedPreferencesAsync? preferences})
    : _preferences = preferences;

  static const cellularKey = 'owlsonic.ingestion.allow_cellular';
  static const chargingKey = 'owlsonic.ingestion.require_charging';
  static const batteryKey = 'owlsonic.ingestion.min_battery';
  static const budgetKey = 'owlsonic.ingestion.cellular_bytes_per_day';
  static const playingKey = 'owlsonic.ingestion.pause_playing_cellular';

  SharedPreferencesAsync? _preferences;
  SharedPreferencesAsync get _instance =>
      _preferences ??= SharedPreferencesAsync();

  Future<IngestionPolicySettings> load() async {
    const d = IngestionPolicySettings();
    return IngestionPolicySettings(
      allowCellular: await _instance.getBool(cellularKey) ?? d.allowCellular,
      requireCharging:
          await _instance.getBool(chargingKey) ?? d.requireCharging,
      minBatteryPercent:
          (await _instance.getInt(batteryKey) ?? d.minBatteryPercent).clamp(
            0,
            100,
          ),
      cellularBytesPerDay:
          (await _instance.getInt(budgetKey) ?? d.cellularBytesPerDay).clamp(
            0,
            1 << 40,
          ),
      pauseWhilePlayingOnCellular:
          await _instance.getBool(playingKey) ?? d.pauseWhilePlayingOnCellular,
    );
  }

  Future<void> save(IngestionPolicySettings s) async {
    await _instance.setBool(cellularKey, s.allowCellular);
    await _instance.setBool(chargingKey, s.requireCharging);
    await _instance.setInt(batteryKey, s.minBatteryPercent);
    await _instance.setInt(budgetKey, s.cellularBytesPerDay);
    await _instance.setBool(playingKey, s.pauseWhilePlayingOnCellular);
  }
}

/// Today's mobile-data use of contributions, per device and local day. Reset
/// when the day changes.
class CellularUsageLedger {
  CellularUsageLedger({
    SharedPreferencesAsync? preferences,
    DateTime Function()? now,
  }) : _preferences = preferences,
       _now = now ?? DateTime.now;

  static const dayKey = 'owlsonic.ingestion.cellular_day';
  static const bytesKey = 'owlsonic.ingestion.cellular_bytes';

  SharedPreferencesAsync? _preferences;
  SharedPreferencesAsync get _instance =>
      _preferences ??= SharedPreferencesAsync();
  final DateTime Function() _now;

  String get _today {
    final n = _now();
    return '${n.year}-${n.month}-${n.day}';
  }

  Future<int> usedToday() async => await _instance.getString(dayKey) == _today
      ? await _instance.getInt(bytesKey) ?? 0
      : 0;

  Future<void> add(int bytes) async {
    final used = await usedToday();
    await _instance.setString(dayKey, _today);
    await _instance.setInt(bytesKey, used + bytes);
  }
}

/// Maps `connectivity_plus` results; any doubt is `unknown`, never
/// `unmetered`.
NetworkKind networkKindOf(List<ConnectivityResult> results) {
  if (results.isEmpty || results.every((r) => r == ConnectivityResult.none)) {
    return NetworkKind.none;
  }
  final active = results.where((r) => r != ConnectivityResult.none).toList();
  if (active.contains(ConnectivityResult.mobile)) return NetworkKind.cellular;
  if (active.every(
    (r) => r == ConnectivityResult.wifi || r == ConnectivityResult.ethernet,
  )) {
    return NetworkKind.unmetered;
  }
  // VPN, bluetooth, other: the underlying link is not visible.
  return NetworkKind.unknown;
}

/// The settings in force, loaded once at start and updated by the settings UI.
class IngestionPolicyController {
  IngestionPolicyController(this._store);

  final IngestionPolicyStore _store;
  final current = ValueNotifier<IngestionPolicySettings>(
    const IngestionPolicySettings(),
  );

  Future<void> load() async => current.value = await _store.load();

  Future<void> update(IngestionPolicySettings next) async {
    current.value = next;
    await _store.save(next);
  }
}
