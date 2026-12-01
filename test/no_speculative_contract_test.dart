import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Every `/v1/...` route the client calls must exist in a pinned backend
/// contract: the legacy `docs/openapi.json` or the 2.0 contract. Calling a
/// route that is only a guess (or a typo) fails here.
void main() {
  if (!File('docs/openapi.json').existsSync() ||
      !File('docs/contract/openapi.2.0.json').existsSync()) {
    test(
      'route contract verification requires local docs/',
      () {},
      skip: 'Internal docs/ OpenAPI contracts are not present in public checkouts',
    );
    return;
  }

  Set<String> pathsOf(String file) =>
      ((jsonDecode(File(file).readAsStringSync()) as Map)['paths'] as Map).keys
          .cast<String>()
          .toSet();

  // Routes added on the live backend outside the older pinned snapshot.
  const catalogOnly = {
    '/v1/search',
    '/v1/catalog/',
    '/v1/lyrics/',
    '/v1/library/claim-provider',
    '/v1/library/claim-batch',
  };

  test('no client code calls a route outside the pinned contracts', () {
    final contract = {
      ...pathsOf('docs/openapi.json'),
      ...pathsOf('docs/contract/openapi.2.0.json'),
    };
    final literal = RegExp("['\"](/v1/[^'\"\$?]*)");
    final offenders = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].trimLeft().startsWith('//')) continue;
        for (final m in literal.allMatches(lines[i])) {
          final route = m.group(1)!;
          final known =
              contract.any((p) => p == route || p.startsWith(route)) ||
              catalogOnly.any(route.startsWith);
          if (!known) offenders.add('${entity.path}:${i + 1} $route');
        }
      }
    }
    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });

  test('the guard recognises an unknown route', () {
    final contract = pathsOf('docs/contract/openapi.2.0.json');
    expect(contract.any((p) => p.startsWith('/v1/made-up')), isFalse);
    expect(contract.contains('/v1/playback/resolve'), isTrue);
  });
}
