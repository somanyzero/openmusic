import 'package:shared_preferences/shared_preferences.dart';

abstract interface class TelemetryConsentStore {
  Future<bool> load();
  Future<void> save(bool enabled);
  Future<bool> loadAnalytics();
  Future<void> saveAnalytics(bool enabled);
}

final class SharedPreferencesTelemetryConsentStore
    implements TelemetryConsentStore {
  SharedPreferencesTelemetryConsentStore({SharedPreferencesAsync? preferences})
    : _preferences = preferences;

  static const key = 'telemetry.crash_reporting.enabled';
  static const analyticsKey = 'telemetry.analytics.enabled';

  SharedPreferencesAsync? _preferences;

  SharedPreferencesAsync get _instance =>
      _preferences ??= SharedPreferencesAsync();

  @override
  Future<bool> load() async => await _instance.getBool(key) ?? true;

  @override
  Future<void> save(bool enabled) => _instance.setBool(key, enabled);

  @override
  Future<bool> loadAnalytics() async =>
      await _instance.getBool(analyticsKey) ?? true;

  @override
  Future<void> saveAnalytics(bool enabled) =>
      _instance.setBool(analyticsKey, enabled);
}
