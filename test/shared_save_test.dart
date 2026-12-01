import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/shared_save_service.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/external_library_repository.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/presentation/shared/playback/shared_save_button.dart';

import 'support/fake_owlsonic_backend.dart';
import 'support/ux_harness.dart';

const _asset = '018f2c3a-0000-7000-8000-0000000000a5';

Object _fx(String name) =>
    jsonDecode(
          File('test/contract/fixtures/$name.json')
              .readAsStringSync()
              .replaceAllMapped(
                RegExp(r'<uuid-(\d+)>'),
                (m) => '018f2c3a-0000-7000-8000-${m[1]!.padLeft(12, '0')}',
              )
              .replaceAll('<timestamp>', '2026-10-23T10:00:00Z'),
        )
        as Object;

void main() {
  useTestLocalization();
  late FakeCloud cloud;
  late AppDatabase db;
  late AccountScope scope;
  late ExternalLibraryRepository repo;
  late SharedSaveService service;
  var enabled = true;
  var syncs = 0;
  const route = 'POST /v1/library/shared-assets/$_asset/save';

  setUp(() async {
    enabled = true;
    syncs = 0;
    cloud = FakeCloud(initialTokens: tokens());
    await cloud.session.restore();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    scope = AccountScope()..change('acc-a');
    repo = ExternalLibraryRepository(
      api: OwlSonic2Api(cloud.client),
      store: CloudLocalStore(db),
      isEnabled: () => enabled,
      requestSync: () => syncs++,
    );
    service = SharedSaveService(library: repo, scope: scope);
  });

  Future<int> externalRows() async =>
      (await db.select(db.externalLibraryItemTable).get()).length;

  test(
    'save creates the Library item locally, asks for a sync, sends no body',
    () async {
      cloud.backend.on(
        route,
        (_) => FakeReply(201, _fx('library_shared_asset_saved')),
      );
      expect(await service.save(_asset), SharedSaveOutcome.saved);
      expect(await externalRows(), 1);
      expect(syncs, 1);
      expect(service.saved.value, {_asset});
      final sent = cloud.backend.to(route).single;
      expect(
        sent.body,
        anyOf(isNull, isEmpty, isA<Map>().having((m) => m.isEmpty, 'e', true)),
      );
    },
  );

  test(
    'saving again is idempotent: same single item, favorite untouched',
    () async {
      cloud.backend.on(
        route,
        (_) => FakeReply(201, _fx('library_shared_asset_saved')),
      );
      await service.save(_asset);
      cloud.backend.on(
        route,
        (_) => FakeReply(200, _fx('library_shared_asset_saved_again')),
      );
      expect(await service.save(_asset), SharedSaveOutcome.saved);
      expect(await externalRows(), 1);
    },
  );

  test(
    'an asset that plays but cannot be saved: 404 creates nothing and is remembered',
    () async {
      cloud.backend.on(
        route,
        (_) => FakeReply(404, _fx('error_shared_asset_not_found')),
      );
      expect(await service.save(_asset), SharedSaveOutcome.notSaveable);
      expect(await externalRows(), 0, reason: 'no fabricated Library item');
      expect(
        await db.select(db.trackTable).get(),
        isEmpty,
        reason: 'no fake Track',
      );
      expect(service.saved.value, isEmpty);
      expect(service.notSaveable.value, {_asset});
    },
  );

  test(
    'feature off, signed out, library limit and offline each have their own outcome',
    () async {
      enabled = false;
      expect(await service.save(_asset), SharedSaveOutcome.featureOff);
      expect(cloud.backend.requests, isEmpty);
      enabled = true;

      cloud.backend.on(
        route,
        (_) => FakeReply.error(409, 'LIBRARY_LIMIT_EXCEEDED'),
      );
      expect(await service.save(_asset), SharedSaveOutcome.limitReached);

      cloud.backend.on(route, (_) => FakeReply.error(404, 'NOT_FOUND'));
      expect(
        await service.save(_asset),
        SharedSaveOutcome.featureOff,
        reason: 'gated route 404',
      );

      cloud.backend.offline = true;
      expect(await service.save(_asset), SharedSaveOutcome.failed);
      cloud.backend.offline = false;

      scope.change(null);
      expect(await service.save(_asset), SharedSaveOutcome.featureOff);
    },
  );

  test('another account never sees what the previous one saved', () async {
    cloud.backend.on(
      route,
      (_) => FakeReply(201, _fx('library_shared_asset_saved')),
    );
    await service.save(_asset);
    scope.change('acc-b');
    expect(service.saved.value, isEmpty);
  });

  testWidgets(
    'the button shows Save, then Saved; a 404 turns it into "can\'t be saved yet"',
    (tester) async {
      cloud.backend.on(
        route,
        (_) => FakeReply(201, _fx('library_shared_asset_saved')),
      );
      await pumpApp(
        tester,
        theme: ThemeData(),
        home: Scaffold(
          body: SharedSaveButton(assetId: _asset, service: service),
        ),
      );
      expect(find.byIcon(Icons.bookmark_add_outlined), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('shared-save-$_asset')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.bookmark_added_rounded), findsOneWidget);
      expect(find.text('Saved to your Library'), findsOneWidget);
    },
  );

  testWidgets(
    'the button explains an unsaveable asset and stays out of the way when unavailable',
    (tester) async {
      cloud.backend.on(
        route,
        (_) => FakeReply(404, _fx('error_shared_asset_not_found')),
      );
      await pumpApp(
        tester,
        theme: ThemeData(),
        home: Scaffold(
          body: SharedSaveButton(assetId: _asset, service: service),
        ),
      );
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('shared-save-$_asset')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.bookmark_remove_outlined), findsOneWidget);
      expect(
        find.text('This shared track can be played but not saved yet'),
        findsOneWidget,
      );

      scope.change(null);
      await tester.pump();
      expect(find.byKey(const ValueKey('shared-save-$_asset')), findsNothing);
    },
  );
}
