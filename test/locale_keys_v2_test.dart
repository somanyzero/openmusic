import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// `LocaleKeysV2` is generated from the `owl2` section; this fails when the
/// generated file or one of the two languages is out of step.
void main() {
  Map<String, dynamic> owl(String lang) =>
      (jsonDecode(File('assets/translations/$lang.json').readAsStringSync())
              as Map<String, dynamic>)['owl2']
          as Map<String, dynamic>;

  Set<String> paths(Map<String, dynamic> m) => {
    for (final g in m.entries)
      for (final k in (g.value as Map<String, dynamic>).keys)
        'owl2.${g.key}.$k',
  };

  test('English and Russian define the same owl2 keys, none empty', () {
    expect(paths(owl('ru')), paths(owl('en')));
    for (final lang in ['en', 'ru']) {
      for (final g in owl(lang).values) {
        for (final v in (g as Map<String, dynamic>).values) {
          expect((v as String).trim(), isNotEmpty);
        }
      }
    }
  });

  test('locale_keys_v2.dart lists exactly the owl2 keys', () {
    final source = File(
      'lib/core/utils/locale_keys_v2.dart',
    ).readAsStringSync();
    final declared = RegExp(
      r"static const \w+ = '(owl2\.[^']+)';",
    ).allMatches(source).map((m) => m[1]!).toSet();
    expect(declared, paths(owl('en')));
  });
}
