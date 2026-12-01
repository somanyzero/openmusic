import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';

void main() {
  late Directory dir;
  late FileDigestService service;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('owl_digest_');
    service = FileDigestService(appDir: dir.path);
  });
  tearDown(() => dir.delete(recursive: true));

  test(
    'streams a multi-chunk file and matches the reference SHA-256',
    () async {
      final bytes = Uint8List.fromList(
        List.generate(3 * 1024 * 1024 + 17, (i) => i % 251),
      );
      File('${dir.path}/big.mp3').writeAsBytesSync(bytes);

      final digest = await service.digest('big.mp3');

      expect(digest.sizeBytes, bytes.length);
      expect(digest.sha256Hex, sha256.convert(bytes).toString());
    },
  );

  test('an empty file hashes to the empty digest', () async {
    File('${dir.path}/e.mp3').writeAsBytesSync(const []);
    final digest = await service.digest('e.mp3');
    expect(digest.sizeBytes, 0);
    expect(digest.sha256Hex, sha256.convert(const []).toString());
  });

  test('paths leaving the app directory are refused', () async {
    for (final bad in ['/etc/hosts', '../x.mp3', 'a/../../x.mp3', '']) {
      await expectLater(
        service.digest(bad),
        throwsA(isA<FileDigestException>()),
        reason: bad,
      );
    }
  });

  test('a missing file or a directory is file_missing', () async {
    Directory('${dir.path}/sub').createSync();
    for (final name in ['nope.mp3', 'sub']) {
      await expectLater(
        service.digest(name),
        throwsA(
          isA<FileDigestException>().having(
            (e) => e.code,
            'code',
            'file_missing',
          ),
        ),
      );
    }
  });

  test('matches() is false once the bytes changed', () async {
    final file = File('${dir.path}/s.mp3')..writeAsBytesSync([1, 2, 3]);
    final before = await service.digest('s.mp3');
    expect(await service.matches('s.mp3', before), isTrue);

    file.writeAsBytesSync([1, 2, 4]);
    expect(await service.matches('s.mp3', before), isFalse);

    file.deleteSync();
    expect(await service.matches('s.mp3', before), isFalse);
  });
}
