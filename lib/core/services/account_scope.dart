/// Who the account-bound work of this process belongs to. Playback lookups,
/// caches and background contribution run under a handle taken from here; the
/// moment the owner changes (sign-out, another account, a new sign-in that is
/// not confirmed yet) every older handle stops being current, so late
/// callbacks and uploads started for account A can never act for account B.
class AccountScope {
  String? _ownerKey;
  int _generation = 0;
  final _listeners = <void Function(String? previous, String? next)>[];

  /// The confirmed account, or null while signed out / not yet confirmed.
  String? get ownerKey => _ownerKey;
  int get generation => _generation;

  /// Called after every real owner change.
  void addListener(void Function(String? previous, String? next) listener) =>
      _listeners.add(listener);

  void removeListener(void Function(String? previous, String? next) listener) =>
      _listeners.remove(listener);

  /// Sets the owner. Same owner: nothing happens (a token refresh must not
  /// cancel work).
  void change(String? ownerKey) {
    if (ownerKey == _ownerKey) return;
    final previous = _ownerKey;
    _ownerKey = ownerKey;
    _generation++;
    for (final listener in List.of(_listeners)) {
      listener(previous, ownerKey);
    }
  }

  /// Starts work for the current owner; null when nobody is confirmed.
  AccountWork? begin() {
    final owner = _ownerKey;
    return owner == null ? null : AccountWork._(this, owner, _generation);
  }
}

/// One unit of account-bound work (a lookup, an upload attempt).
class AccountWork {
  AccountWork._(this._scope, this.ownerKey, this._generation);

  final AccountScope _scope;
  final String ownerKey;
  final int _generation;

  /// False once the owner changed since this work began.
  bool get isCurrent =>
      _scope._generation == _generation && _scope._ownerKey == ownerKey;

  /// Runs [action] only while still current; returns null (and skips it)
  /// otherwise. Use it around every callback that touches shared state or the
  /// network with the account's credentials.
  Future<T?> guard<T>(Future<T> Function() action) async {
    if (!isCurrent) return null;
    final result = await action();
    return isCurrent ? result : null;
  }
}
