import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/openapi_validator.dart';

/// The backend contract this client is built against (FL-023). Changing the
/// pinned file means re-checking every consumer test and fixture.
const pinnedContractSha =
    '7afd1ff71d2d1e284b99e2d7643d69ab7e8768a7eacc349d3cac1ae86faa1877';

/// The backend commit that produced the pinned contract.
const pinnedBackendCommit = '9f448f44227eb173ba101da12e45ea6f524bf10b';

/// The previous contract. It is obsolete and must never be pinned again.
const obsoleteContractSha =
    'e192c6c71444581c1946cda34bc75995069ec5b23beab5e42ec771da06795e0f';

void main() {
  if (!File('docs/contract/openapi.2.0.json').existsSync() ||
      !File('docs/contract/manifest.json').existsSync()) {
    test(
      'contract pin verification requires local docs/contract/',
      () {},
      skip: 'Internal docs/contract/ files are not present in public checkouts',
    );
    return;
  }

  test('the committed contract is exactly the pinned one', () {
    final bytes = File('docs/contract/openapi.2.0.json').readAsBytesSync();
    expect(sha256.convert(bytes).toString(), pinnedContractSha);
    expect(
      File('docs/contract/openapi.2.0.sha256').readAsStringSync(),
      startsWith(pinnedContractSha),
    );
  });

  final contract = OpenApiContract.load('docs/contract/openapi.2.0.json');

  final manifest =
      jsonDecode(File('docs/contract/manifest.json').readAsStringSync())
          as Map<String, dynamic>;
  final entries = (manifest['fixtures'] as List).cast<Map<String, dynamic>>();

  test(
    'the pin records the backend commit and is not the obsolete contract',
    () {
      final pin = File('docs/contract/BACKEND_PIN.txt').readAsStringSync();
      expect(pin, contains('commit=$pinnedBackendCommit'));
      expect(pin, contains('contract_sha=$pinnedContractSha'));
      expect(pinnedContractSha, isNot(obsoleteContractSha));
    },
  );

  group('handoff fixtures conform to the contract', () {
    test('the manifest lists 60 fixtures and every file is listed', () {
      expect(entries, hasLength(60));
      final files = Directory('test/contract/fixtures')
          .listSync()
          .map((e) => e.path.split('/').last.replaceAll('.json', ''))
          .toSet();
      expect(files, entries.map((e) => e['file'] as String).toSet());
    });

    for (final entry in entries) {
      test(
        '${entry['file']} (${entry['method']} ${entry['path']} ${entry['status']})',
        () {
          final json = jsonDecode(
            File(
              'test/contract/fixtures/${entry['file']}.json',
            ).readAsStringSync(),
          );
          expect(
            contract.validateResponse(
              entry['method'] as String,
              entry['path'] as String,
              entry['status'] as int,
              json,
            ),
            isEmpty,
          );
        },
      );
    }
  });

  group('the validator itself rejects wrong documents', () {
    test('missing required field', () {
      expect(
        contract.validate('SharingUpdate', {'contribute_shared_audio': true}),
        isNotEmpty,
      );
    });
    test('wrong type, extra field on a strict object, bad enum', () {
      expect(
        contract.validate('SharingUpdate', {
          'contribute_shared_audio': 'yes',
          'consent_version': 1,
        }),
        isNotEmpty,
      );
      expect(
        contract.validate('ReportRequest', {
          'asset_id': '00000000-0000-7000-8000-000000000001',
          'reason': 'NOPE',
        }),
        isNotEmpty,
      );
      expect(
        contract.validate('PlaylistItemsV2', {
          'playlist_id': 'x',
          'items': <Object>[],
          'updated_at': 't',
          'surprise': 1,
        }),
        isNotEmpty,
      );
    });
    test('a valid document passes', () {
      expect(
        contract.validate('SharingUpdate', {
          'contribute_shared_audio': true,
          'consent_version': 1,
        }),
        isEmpty,
      );
    });
  });
}
