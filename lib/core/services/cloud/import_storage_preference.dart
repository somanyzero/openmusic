import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Controls whether link imports keep a permanent offline audio file on this
/// device after being uploaded to the user's OwlSonic Cloud library.
///
/// When `false` (Cloud library mode), the app-managed downloaded file is
/// removed once the cloud upload succeeds and the track streams from OwlSonic
/// Cloud — keeping local disk usage near zero during large imports.
class ImportStoragePreference {
  ImportStoragePreference(this._prefs)
    : keepLocalCopy = ValueNotifier<bool>(_prefs.getBool(_prefKey) ?? false);

  static const _prefKey = 'import.keep_local_copy';

  final SharedPreferences _prefs;

  /// `false` = Cloud library (free local space after upload).
  /// `true`  = Keep offline copy on this device (and sync to cloud).
  final ValueNotifier<bool> keepLocalCopy;

  Future<void> setKeepLocalCopy(bool value) async {
    if (keepLocalCopy.value == value) return;
    keepLocalCopy.value = value;
    await _prefs.setBool(_prefKey, value);
  }

  void dispose() => keepLocalCopy.dispose();
}
