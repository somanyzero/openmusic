import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';

void main() {
  test('nobody confirmed: no work can begin', () {
    expect(AccountScope().begin(), isNull);
  });

  test('work is current until the owner changes, then fenced', () {
    final scope = AccountScope()..change('a');
    final work = scope.begin()!;
    expect(work.isCurrent, isTrue);

    scope.change('b');
    expect(work.isCurrent, isFalse);
    expect(scope.begin()!.isCurrent, isTrue);
  });

  test('same owner again (token refresh) does not fence work', () {
    final scope = AccountScope()..change('a');
    final work = scope.begin()!;
    scope.change('a');
    expect(work.isCurrent, isTrue);
  });

  test('A -> signed out -> A is a NEW generation: old work stays dead', () {
    final scope = AccountScope()..change('a');
    final old = scope.begin()!;
    scope
      ..change(null)
      ..change('a');
    expect(old.isCurrent, isFalse);
  });

  test('guard drops a result that arrives after the owner changed', () async {
    final scope = AccountScope()..change('a');
    final work = scope.begin()!;
    final slow = Completer<int>();
    final result = work.guard(() => slow.future);
    scope.change('b');
    slow.complete(7);
    expect(await result, isNull);
  });

  test('guard skips the action entirely when already stale', () async {
    final scope = AccountScope()..change('a');
    final work = scope.begin()!;
    scope.change(null);
    var ran = false;
    expect(
      await work.guard(() async {
        ran = true;
        return 1;
      }),
      isNull,
    );
    expect(ran, isFalse);
  });

  test('listeners hear previous and next owner', () {
    final events = <(String?, String?)>[];
    final scope = AccountScope()
      ..addListener((p, n) => events.add((p, n)))
      ..change('a')
      ..change('a')
      ..change('b')
      ..change(null);
    expect(scope.generation, 3);
    expect(events, [(null, 'a'), ('a', 'b'), ('b', null)]);
  });

  test('resolver bound to the scope never serves A\'s stream to B', () async {
    var calls = 0;
    final resolver = SharedSourceResolver(
      gateway: _Gateway(() {
        calls++;
        return SharedStream(
          uri: Uri.parse('https://s3.test/a?sig=1'),
          expiresAt: DateTime.now().add(const Duration(minutes: 10)),
        );
      }),
    );
    final scope = AccountScope()
      ..addListener((_, next) => resolver.setOwner(next));
    const ref = ProviderRef('youtube', 'x');

    scope.change('a');
    expect(await resolver.choose(ref), isA<UseShared>());
    scope.change('b');
    expect(await resolver.choose(ref), isA<UseShared>());
    expect(calls, 2, reason: 'B asked the backend itself');

    scope.change(null);
    expect(
      ((await resolver.choose(ref)) as UseProvider).reason,
      FallbackReason.disabled,
    );
    expect(calls, 2);
  });
}

class _Gateway implements SharedAvailabilityGateway {
  _Gateway(this._make);
  final SharedStream Function() _make;
  @override
  Future<SharedStream?> resolve(ProviderRef ref) async => _make();
}
