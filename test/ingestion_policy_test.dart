import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

void main() {
  const mb = 1024 * 1024;
  const wifi = DeviceConditions(network: NetworkKind.unmetered);
  const settings = IngestionPolicySettings();

  IngestionDecision decide(
    DeviceConditions c, {
    IngestionPolicySettings s = settings,
    int bytes = 10 * mb,
    int used = 0,
  }) => IngestionPolicy(
    s,
  ).decide(conditions: c, jobBytes: bytes, cellularBytesUsedToday: used);

  DeferReason reasonOf(IngestionDecision d) => (d as Defer).reason;

  test('Wi-Fi with nothing special runs', () {
    expect(decide(wifi), isA<RunNow>());
  });

  test('offline defers', () {
    expect(
      reasonOf(decide(const DeviceConditions(network: NetworkKind.none))),
      DeferReason.offline,
    );
  });

  test('cellular is refused by default', () {
    expect(
      reasonOf(decide(const DeviceConditions(network: NetworkKind.cellular))),
      DeferReason.cellularNotAllowed,
    );
  });

  test('unknown network is treated as costly, not as Wi-Fi', () {
    expect(
      reasonOf(decide(const DeviceConditions(network: NetworkKind.unknown))),
      DeferReason.unknownNetwork,
    );
  });

  group('cellular allowed', () {
    final allow = settings.copyWith(allowCellular: true);
    const cell = DeviceConditions(network: NetworkKind.cellular);

    test('runs within the daily budget', () {
      expect(decide(cell, s: allow), isA<RunNow>());
    });

    test('defers when the job would exceed the budget', () {
      expect(
        reasonOf(decide(cell, s: allow, used: 45 * mb)),
        DeferReason.cellularBudget,
      );
    });

    test('does not compete with playback on mobile data', () {
      expect(
        reasonOf(
          decide(
            const DeviceConditions(
              network: NetworkKind.cellular,
              playbackActive: true,
            ),
            s: allow,
          ),
        ),
        DeferReason.playingOnCellular,
      );
    });

    test('playback on Wi-Fi does not pause contribution', () {
      expect(
        decide(
          const DeviceConditions(
            network: NetworkKind.unmetered,
            playbackActive: true,
          ),
        ),
        isA<RunNow>(),
      );
    });
  });

  group('power', () {
    test('requireCharging defers unless known to be charging', () {
      final s = settings.copyWith(requireCharging: true);
      expect(
        reasonOf(decide(wifi, s: s)),
        DeferReason.needsCharging,
        reason: 'unknown charging state is not "charging"',
      );
      expect(
        decide(
          const DeviceConditions(
            network: NetworkKind.unmetered,
            charging: false,
          ),
          s: s,
        ),
        isA<Defer>(),
      );
      expect(
        decide(
          const DeviceConditions(
            network: NetworkKind.unmetered,
            charging: true,
          ),
          s: s,
        ),
        isA<RunNow>(),
      );
    });

    test(
      'low battery defers when not charging; unknown level does not block',
      () {
        expect(
          reasonOf(
            decide(
              const DeviceConditions(
                network: NetworkKind.unmetered,
                charging: false,
                batteryPercent: 10,
              ),
            ),
          ),
          DeferReason.lowBattery,
        );
        expect(
          decide(
            const DeviceConditions(
              network: NetworkKind.unmetered,
              charging: true,
              batteryPercent: 10,
            ),
          ),
          isA<RunNow>(),
        );
        expect(decide(wifi), isA<RunNow>());
      },
    );

    test('low power mode defers unless charging', () {
      expect(
        reasonOf(
          decide(
            const DeviceConditions(
              network: NetworkKind.unmetered,
              lowPowerMode: true,
            ),
          ),
        ),
        DeferReason.lowPowerMode,
      );
    });
  });

  test('connectivity results map conservatively', () {
    expect(networkKindOf(const []), NetworkKind.none);
    expect(networkKindOf([ConnectivityResult.none]), NetworkKind.none);
    expect(networkKindOf([ConnectivityResult.wifi]), NetworkKind.unmetered);
    expect(
      networkKindOf([ConnectivityResult.ethernet, ConnectivityResult.wifi]),
      NetworkKind.unmetered,
    );
    expect(
      networkKindOf([ConnectivityResult.wifi, ConnectivityResult.mobile]),
      NetworkKind.cellular,
    );
    expect(
      networkKindOf([ConnectivityResult.wifi, ConnectivityResult.vpn]),
      NetworkKind.unknown,
    );
    expect(networkKindOf([ConnectivityResult.other]), NetworkKind.unknown);
  });

  group('persistence', () {
    setUp(() {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      addTearDown(() => SharedPreferencesAsyncPlatform.instance = null);
    });

    test(
      'defaults, then round trip, with out-of-range values clamped',
      () async {
        final store = IngestionPolicyStore(
          preferences: SharedPreferencesAsync(),
        );
        expect((await store.load()).allowCellular, isFalse);

        await store.save(
          const IngestionPolicySettings(
            allowCellular: true,
            requireCharging: true,
            minBatteryPercent: 250,
            cellularBytesPerDay: -5,
          ),
        );
        final loaded = await store.load();
        expect(loaded.allowCellular, isTrue);
        expect(loaded.requireCharging, isTrue);
        expect(loaded.minBatteryPercent, 100);
        expect(loaded.cellularBytesPerDay, 0);
      },
    );

    test('the daily cellular ledger resets on a new day', () async {
      var now = DateTime(2026, 10, 23, 23, 0);
      final ledger = CellularUsageLedger(
        preferences: SharedPreferencesAsync(),
        now: () => now,
      );
      await ledger.add(5 * mb);
      await ledger.add(3 * mb);
      expect(await ledger.usedToday(), 8 * mb);

      now = DateTime(2026, 10, 24, 0, 5);
      expect(await ledger.usedToday(), 0);
    });
  });
}
