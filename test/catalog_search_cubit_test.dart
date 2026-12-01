import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_search_cubit.dart';

import 'support/catalog_fixtures.dart';

CatalogPage _page(List<String> ids, {String? next}) => CatalogPage(
  items: [for (final id in ids) catalogTrack(id)],
  nextCursor: next,
  hasMore: next != null,
);

void main() {
  late FakeCatalogRepository repo;
  late CatalogSearchCubit cubit;

  setUp(() {
    repo = FakeCatalogRepository();
    cubit = CatalogSearchCubit(repository: repo);
  });
  tearDown(() => cubit.close());

  testWidgets('debounces typing into a single request for the final text', (
    tester,
  ) async {
    cubit.queryChanged('m');
    await tester.pump(const Duration(milliseconds: 200));
    cubit.queryChanged('ma');
    await tester.pump(const Duration(milliseconds: 200));
    cubit.queryChanged('mas');
    expect(repo.calls, isEmpty);
    await tester.pump(const Duration(milliseconds: 349));
    expect(repo.calls, isEmpty);
    await tester.pump(const Duration(milliseconds: 2));
    expect(repo.calls.map((c) => c.query), ['mas']);
  });

  testWidgets('a stale response never replaces the latest query results', (
    tester,
  ) async {
    cubit.queryChanged('old');
    await tester.pump(const Duration(milliseconds: 400));
    cubit.queryChanged('new');
    await tester.pump(const Duration(milliseconds: 400));
    expect(repo.calls.map((c) => c.query), ['old', 'new']);

    repo.calls[1].completer.complete(_page(['new-1']));
    await tester.pump();
    repo.calls[0].completer.complete(_page(['old-1']));
    await tester.pump();

    expect(cubit.state.items.map((i) => i.id), ['new-1']);
    expect(cubit.state.query, 'new');
  });

  testWidgets('a stale failure is ignored too', (tester) async {
    cubit.queryChanged('old');
    await tester.pump(const Duration(milliseconds: 400));
    cubit.queryChanged('new');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[1].completer.complete(_page(['n']));
    await tester.pump();
    repo.calls[0].completer.completeError(
      const CatalogException(CatalogFailureKind.offline),
    );
    await tester.pump();
    expect(cubit.state.status, CatalogSearchStatus.loaded);
  });

  testWidgets('clearing the query drops results and ignores late responses', (
    tester,
  ) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    cubit.queryChanged('');
    repo.calls[0].completer.complete(_page(['x']));
    await tester.pump();
    expect(cubit.state.status, CatalogSearchStatus.idle);
    expect(cubit.state.items, isEmpty);
  });

  testWidgets('loadMore follows the cursor and appends without duplicates', (
    tester,
  ) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[0].completer.complete(_page(['1', '2'], next: 'c2'));
    await tester.pump();
    expect(cubit.state.hasMore, isTrue);

    cubit.loadMore();
    cubit.loadMore(); // ignored while a page is loading
    expect(repo.calls, hasLength(2));
    expect(repo.calls[1].cursor, 'c2');
    repo.calls[1].completer.complete(_page(['2', '3']));
    await tester.pump();

    expect(cubit.state.items.map((i) => i.id), ['1', '2', '3']);
    expect(cubit.state.hasMore, isFalse);
    cubit.loadMore();
    expect(repo.calls, hasLength(2));
  });

  testWidgets('loadMore failure keeps the results and is retryable', (
    tester,
  ) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[0].completer.complete(_page(['1'], next: 'c2'));
    await tester.pump();
    cubit.loadMore();
    repo.calls[1].completer.completeError(
      const CatalogException(CatalogFailureKind.offline),
    );
    await tester.pump();
    expect(cubit.state.items, hasLength(1));
    expect(cubit.state.loadMoreFailed, isTrue);
    expect(cubit.state.status, CatalogSearchStatus.loaded);
  });

  testWidgets('loadMore is blocked while a new query is pending', (
    tester,
  ) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[0].completer.complete(_page(['1'], next: 'c2'));
    await tester.pump();
    cubit.queryChanged('abcd');
    cubit.loadMore();
    expect(repo.calls, hasLength(1));
    await tester.pump(const Duration(milliseconds: 400)); // drain debounce
  });

  testWidgets('switching type searches again with that type', (tester) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[0].completer.complete(_page(['1']));
    await tester.pump();
    cubit.typeChanged(CatalogSearchType.album);
    expect(repo.calls.last.type, CatalogSearchType.album);
    expect(repo.calls.last.query, 'abc');
  });

  testWidgets('failure kinds are surfaced and retry re-runs the query', (
    tester,
  ) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[0].completer.completeError(
      const CatalogException(CatalogFailureKind.unavailable),
    );
    await tester.pump();
    expect(cubit.state.status, CatalogSearchStatus.failed);
    expect(cubit.state.failure, CatalogFailureKind.unavailable);
    cubit.retry();
    expect(repo.calls, hasLength(2));
    repo.calls[1].completer.complete(_page(['1']));
    await tester.pump();
    expect(cubit.state.status, CatalogSearchStatus.loaded);
    expect(cubit.state.failure, isNull);
  });

  testWidgets('empty page and degraded providers are exposed', (tester) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[0].completer.complete(
      const CatalogPage(
        providerStatus: [
          CatalogProviderStatus(provider: 'musicbrainz', status: 'timeout'),
        ],
      ),
    );
    await tester.pump();
    expect(cubit.state.items, isEmpty);
    expect(cubit.state.degradedProviders.single.provider, 'musicbrainz');
  });

  testWidgets('queries under 2 characters are never sent (backend 422)', (
    tester,
  ) async {
    cubit.queryChanged('a');
    await tester.pump(const Duration(milliseconds: 400));
    expect(repo.calls, isEmpty);
    expect(cubit.state.status, CatalogSearchStatus.idle);
  });

  testWidgets('first-page provider status survives later pages (skipped)', (
    tester,
  ) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[0].completer.complete(
      CatalogPage(
        items: [catalogTrack('1')],
        nextCursor: 'c2',
        hasMore: true,
        providerStatus: const [
          CatalogProviderStatus(provider: 'musicbrainz', status: 'timeout'),
        ],
      ),
    );
    await tester.pump();
    cubit.loadMore();
    repo.calls[1].completer.complete(
      CatalogPage(
        items: [catalogTrack('2')],
        providerStatus: const [
          CatalogProviderStatus(provider: 'musicbrainz', status: 'skipped'),
        ],
      ),
    );
    await tester.pump();
    expect(cubit.state.items, hasLength(2));
    expect(cubit.state.degradedProviders.single.status, 'timeout');
  });

  testWidgets('an invalid cursor restarts the search from page one', (
    tester,
  ) async {
    cubit.queryChanged('abc');
    await tester.pump(const Duration(milliseconds: 400));
    repo.calls[0].completer.complete(
      CatalogPage(items: [catalogTrack('1')], nextCursor: 'c2', hasMore: true),
    );
    await tester.pump();
    cubit.loadMore();
    repo.calls[1].completer.completeError(
      const CatalogException(CatalogFailureKind.invalidCursor),
    );
    await tester.pump();
    expect(repo.calls, hasLength(3));
    expect(repo.calls[2].cursor, isNull);
    expect(repo.calls[2].query, 'abc');
  });
}
