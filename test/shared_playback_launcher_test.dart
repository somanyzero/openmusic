import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/local/shared_playable/shared_playable_snapshot_store.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';

class _Gateway implements SharedAvailabilityGateway {
  _Gateway(this.answer);
  Future<SharedStream?> Function() answer;
  int calls = 0;
  @override
  Future<SharedStream?> resolve(ProviderRef ref) {
    calls++;
    return answer();
  }
}

void main() {
  const playable = SharedPlayable(
    provider: 'youtube',
    providerTrackId: 'abc',
    title: 'Song',
    artists: ['A'],
    duration: Duration(minutes: 3),
  );
  late AppDatabase db;
  late SharedPlayableSnapshotStore snapshots;
  late _Gateway gateway;
  late SharedSourceResolver resolver;
  late SharedPlaybackLauncher launcher;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    snapshots = SharedPlayableSnapshotStore(db);
    gateway = _Gateway(
      () async => SharedStream(
        uri: Uri.parse('https://s3.test/a'),
        expiresAt: DateTime.now().add(const Duration(minutes: 10)),
      ),
    );
    resolver = SharedSourceResolver(gateway: gateway)..setOwner('acc');
    launcher = SharedPlaybackLauncher(
      resolver: resolver,
      snapshots: snapshots,
      startBudget: const Duration(milliseconds: 80),
    );
  });

  test(
    'a verified stream prepares a queue item and remembers its display data',
    () async {
      final launch = await launcher.prepare(playable) as SharedReady;
      expect(launch.track.id, 'provider:youtube:abc');
      expect(launch.track.title, 'Song');
      expect(launch.track.filePath, isNull);
      expect(
        (await db.select(db.trackTable).get()),
        isEmpty,
        reason: 'no Track row is created',
      );
      expect(
        (await snapshots.loadMany(['provider:youtube:abc'])).values.single,
        playable,
      );
    },
  );

  test('NOT_FOUND: the provider path; nothing is remembered', () async {
    gateway.answer = () async => null;
    final launch = await launcher.prepare(playable) as SharedUnavailable;
    expect(launch.reason, SharedUnavailableReason.notAvailable);
    expect(await snapshots.loadMany(['provider:youtube:abc']), isEmpty);
  });

  test('a slow backend costs at most the budget', () async {
    gateway.answer = () =>
        Future.delayed(const Duration(seconds: 5), () => null);
    final watch = Stopwatch()..start();
    final launch = await launcher.prepare(playable) as SharedUnavailable;
    expect(launch.reason, SharedUnavailableReason.notAvailable);
    expect(watch.elapsedMilliseconds, lessThan(1000));
  });

  test('signed out or feature off is reported as such', () async {
    resolver.setOwner(null);
    expect(
      ((await launcher.prepare(playable)) as SharedUnavailable).reason,
      SharedUnavailableReason.featureOff,
    );
    resolver.setOwner('acc');
    gateway.answer = () async =>
        throw const SharedResolveException(SharedResolveFailureKind.featureOff);
    expect(
      ((await launcher.prepare(playable)) as SharedUnavailable).reason,
      SharedUnavailableReason.featureOff,
    );
  });

  test('prefetch makes the later press instant', () async {
    launcher.prefetch([playable]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(gateway.calls, 1);
    await launcher.prepare(playable);
    expect(gateway.calls, 1);
  });
}
