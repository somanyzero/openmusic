import 'dart:async';

import 'package:equatable/equatable.dart';

/// Who a stored Wave belongs to. Either the account whose id `/v1/me`
/// confirmed, or the signed-out device ([local]); never "anyone".
class WaveOwner extends Equatable {
  const WaveOwner._(this.key);

  /// A Wave made while nobody was signed in.
  static const local = WaveOwner._('local');

  factory WaveOwner.account(String accountId) {
    if (accountId.isEmpty) throw ArgumentError.value(accountId, 'accountId');
    return WaveOwner._('account:$accountId');
  }

  /// What is stored in `owner_key`.
  final String key;

  @override
  List<Object?> get props => [key];
}

/// Which account context a Wave belongs to.
///
/// [owner] is who may read and write Waves right now; null means the signed-in
/// account is not verified (yet), so no Wave is readable or writable.
/// [generation] changes whenever that context ends (sign-out, another
/// account, a purge of the account's data). Anything that captured an older
/// generation - a recommendation in flight, a queued session write - must
/// drop its Wave instead of applying it. The check is made where the result
/// is applied, never only before the await that produced it.
class WaveScope {
  /// A scope whose owner is known from the start (the signed-out device).
  WaveScope({WaveOwner? owner = WaveOwner.local}) : _owner = owner {
    _settled.complete();
  }

  /// A scope that waits for [bind]: what the signed-in account is is only
  /// known once the persisted session has been read.
  WaveScope.pending() : _owner = null;

  final _changes = StreamController<int>.broadcast(sync: true);
  final _settled = Completer<void>();
  WaveOwner? _owner;
  int _generation = 0;

  int get generation => _generation;
  WaveOwner? get owner => _owner;

  /// Completes once the first owner (possibly none) was bound.
  Future<void> get settled => _settled.future;

  /// Emits the new generation, synchronously, on every context change.
  Stream<int> get changes => _changes.stream;

  /// Ends the current context. Safe to call repeatedly.
  void invalidate() {
    _generation++;
    if (!_changes.isClosed) _changes.add(_generation);
  }

  /// Makes [owner] the one that may use Waves. The first binding only settles
  /// the scope; any later one ends the context before it takes effect, and
  /// binding the owner that is already in force is a no-op.
  void bind(WaveOwner? owner) {
    if (_settled.isCompleted && owner == _owner) return;
    switchTo(owner);
  }

  /// Like [bind], but ends the context even if the owner stays the same.
  void switchTo(WaveOwner? owner) {
    _owner = owner;
    if (_settled.isCompleted) {
      invalidate();
    } else {
      _settled.complete();
    }
  }
}
