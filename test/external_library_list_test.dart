import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/presentation/features/library/ui/external_library_section.dart';

import 'support/ux_harness.dart';

ExternalItem _item(
  String id, {
  String provider = 'spotify',
  bool favorite = false,
  String? artist = 'Artist',
  DateTime? added,
}) => ExternalItem(
  id: id,
  provider: provider,
  providerTrackId: 'p-$id',
  title: 'Song $id',
  artistName: artist,
  albumTitle: null,
  durationMs: 1000,
  artworkUrl: null,
  favorite: favorite,
  addedAt: added ?? DateTime(2026, 10, 1),
  updatedAt: DateTime(2026, 10, 1),
);

void main() {
  useTestLocalization();
  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

  final played = <String>[];
  final favorited = <(String, bool)>[];
  final removed = <String>[];
  Object? failWith;

  Future<void> pump(
    WidgetTester tester,
    Stream<List<ExternalItem>> items, {
    Locale locale = const Locale('en'),
  }) => pumpApp(
    tester,
    locale: locale,
    home: Scaffold(
      body: ExternalLibraryList(
        items: items,
        onPlay: (i) async {
          if (failWith != null) throw failWith!;
          played.add(i.id);
        },
        onFavorite: (i, f) async {
          if (failWith != null) throw failWith!;
          favorited.add((i.id, f));
        },
        onRemove: (i) async {
          if (failWith != null) throw failWith!;
          removed.add(i.id);
        },
      ),
    ),
  );

  setUp(() {
    played.clear();
    favorited.clear();
    removed.clear();
    failWith = null;
  });

  testWidgets(
    'saved songs say they are saved, not downloaded, and show their source',
    (tester) async {
      await pump(
        tester,
        Stream.value([
          _item('a', provider: 'soundcloud'),
          _item(
            'b',
            provider: 'tidal',
            artist: null,
            added: DateTime(2026, 10, 2),
          ),
        ]),
      );
      expect(find.text('Artist · SoundCloud'), findsOneWidget);
      expect(
        find.text('Tidal'),
        findsOneWidget,
        reason: 'unknown provider is shown by name',
      );
      expect(find.textContaining('Saved, not downloaded'), findsNWidgets(2));
      expect(find.textContaining('Not available offline'), findsNWidgets(2));
      // Newest first.
      final first = tester.getTopLeft(find.byKey(const ValueKey('external-b')));
      final second = tester.getTopLeft(
        find.byKey(const ValueKey('external-a')),
      );
      expect(first.dy, lessThan(second.dy));
    },
  );

  testWidgets('tap plays; favorite toggles from its current state', (
    tester,
  ) async {
    await pump(tester, Stream.value([_item('a'), _item('b', favorite: true)]));
    await tester.tap(find.byKey(const ValueKey('external-a')));
    await tester.tap(find.byKey(const ValueKey('external-fav-a')));
    await tester.tap(find.byKey(const ValueKey('external-fav-b')));
    expect(played, ['a']);
    expect(favorited, [('a', true), ('b', false)]);
  });

  testWidgets('remove asks first; cancelling removes nothing', (tester) async {
    await pump(tester, Stream.value([_item('a')]));
    await tester.tap(find.byKey(const ValueKey('external-remove-a')));
    await tester.pumpAndSettle();
    expect(find.text('Remove from your Library?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('external-remove-cancel')));
    await tester.pumpAndSettle();
    expect(removed, isEmpty);

    await tester.tap(find.byKey(const ValueKey('external-remove-a')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('external-remove-ok')));
    await tester.pumpAndSettle();
    expect(removed, ['a']);
  });

  testWidgets('failures are explained: offline, feature off, other', (
    tester,
  ) async {
    await pump(tester, Stream.value([_item('a')]));
    failWith = const OwlSonicApiException(
      kind: OwlSonicApiErrorKind.network,
      code: 'NETWORK',
      message: 'offline',
      retryable: true,
    );
    await tester.tap(find.byKey(const ValueKey('external-fav-a')));
    await tester.pump();
    expect(find.textContaining("You're offline"), findsOneWidget);

    ScaffoldMessenger.of(
      tester.element(find.byType(Scaffold).first),
    ).clearSnackBars();
    await tester.pump();
    failWith = const ValidationFailure('cloud.unifiedLibraryOff');
    await tester.tap(find.byKey(const ValueKey('external-fav-a')));
    await tester.pump();
    expect(
      find.text('Saving songs is not available right now'),
      findsOneWidget,
    );
  });

  testWidgets('empty state explains how to fill it', (tester) async {
    await pump(tester, Stream.value(const []));
    expect(find.byKey(const ValueKey('external-empty')), findsOneWidget);
  });

  testWidgets('the list follows the stream (another device removed an item)', (
    tester,
  ) async {
    final controller = StreamController<List<ExternalItem>>();
    addTearDown(controller.close);
    await pump(tester, controller.stream);
    controller.add([_item('a'), _item('b')]);
    await flushMicrotasks();
    await tester.pump();
    expect(find.byKey(const ValueKey('external-b')), findsOneWidget);
    controller.add([_item('a')]);
    await flushMicrotasks();
    await tester.pump();
    expect(find.byKey(const ValueKey('external-b')), findsNothing);
  });

  testWidgets('Russian', (tester) async {
    await pump(
      tester,
      Stream.value([_item('a', provider: 'youtube')]),
      locale: const Locale('ru'),
    );
    expect(find.text('Artist · YouTube'), findsOneWidget);
    expect(find.textContaining('Сохранено, не скачано'), findsOneWidget);
  });
}
