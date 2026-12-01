import 'package:flutter/foundation.dart';
import 'package:owlsonic/core/services/recommendation/wave_mix.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The Wave mode (MY LIBRARY / BALANCED / DISCOVER) chosen on this device.
/// BALANCED until the user picks another. It only changes where Wave draws
/// from; the Wave's own preferences are not touched.
class WaveMixSettings {
  WaveMixSettings({SharedPreferencesAsync? preferences})
    : _preferences = preferences;

  static const key = 'owlsonic.wave.mix_mode';

  SharedPreferencesAsync? _preferences;
  SharedPreferencesAsync get _instance =>
      _preferences ??= SharedPreferencesAsync();

  final mode = ValueNotifier<WaveMixMode>(WaveMixMode.balanced);

  Future<void> load() async {
    final name = await _instance.getString(key);
    mode.value = WaveMixMode.values.firstWhere(
      (m) => m.name == name,
      orElse: () => WaveMixMode.balanced,
    );
  }

  Future<void> set(WaveMixMode next) async {
    mode.value = next;
    await _instance.setString(key, next.name);
  }
}
