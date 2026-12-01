import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:owlsonic/core/app_router/app_router_names.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/repositories/catalog_repository.dart';
import 'package:owlsonic/layers/presentation/features/catalog/bloc/catalog_search_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/widgets/app_surface.dart';
import 'package:owlsonic/layers/presentation/features/catalog/ui/discover_pane.dart';

/// Global catalog search. The query lives in [CatalogSearchCubit], so coming
/// back from a result restores both the text and the results.
class CatalogSearchScreen extends StatefulWidget {
  const CatalogSearchScreen({super.key});

  @override
  State<CatalogSearchScreen> createState() => _CatalogSearchScreenState();
}

class _CatalogSearchScreenState extends State<CatalogSearchScreen> {
  late final TextEditingController _controller;
  bool _discover = false;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(
      text: context.read<CatalogSearchCubit>().state.query,
    );
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _controller.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 200) {
      context.read<CatalogSearchCubit>().loadMore();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bg,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: AppColors.textSub),
          onPressed: () =>
              context.canPop() ? context.pop() : context.goNamed('home'),
        ),
        title: Text(context.tr('catalog.title'), style: AppText.display3),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _TypeChip(
                    key: const ValueKey('catalog-tab'),
                    label: context.tr('catalog.title'),
                    selected: !_discover,
                    onTap: () => setState(() => _discover = false),
                  ),
                  _TypeChip(
                    key: const ValueKey('discover-tab'),
                    label: context.tr('discover.title'),
                    selected: _discover,
                    onTap: () {
                      FocusScope.of(context).unfocus();
                      setState(() => _discover = true);
                    },
                  ),
                ],
              ),
            ),
            if (!_discover) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
                child: TextField(
                  key: const ValueKey('catalog-search-field'),
                  controller: _controller,
                  autofocus: _controller.text.isEmpty,
                  style: AppText.bodyM.copyWith(color: AppColors.text),
                  onChanged: context.read<CatalogSearchCubit>().queryChanged,
                  decoration: InputDecoration(
                    hintText: context.tr('catalog.hint'),
                    hintStyle: AppText.bodyM.copyWith(color: AppColors.textSub),
                    prefixIcon: const Icon(
                      Icons.public,
                      color: AppColors.textSub,
                      size: 20,
                    ),
                    filled: true,
                    fillColor: AppColors.surface,
                    contentPadding: const EdgeInsets.symmetric(vertical: 12),
                    border: _border(AppColors.border),
                    enabledBorder: _border(AppColors.border),
                    focusedBorder: _border(AppColors.textSub),
                  ),
                ),
              ),
              BlocSelector<
                CatalogSearchCubit,
                CatalogSearchState,
                CatalogSearchType
              >(
                selector: (s) => s.type,
                builder: (context, type) => Padding(
                  padding: const EdgeInsets.fromLTRB(24, 12, 24, 4),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final t in CatalogSearchType.values)
                        _TypeChip(
                          key: ValueKey('catalog-type-${t.name}'),
                          label: context.tr('catalog.type.${t.name}'),
                          selected: t == type,
                          onTap: () =>
                              context.read<CatalogSearchCubit>().typeChanged(t),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            Expanded(
              child: _discover
                  ? const DiscoverPane()
                  : BlocBuilder<CatalogSearchCubit, CatalogSearchState>(
                      builder: (context, state) => _body(context, state),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppRadius.m),
    borderSide: BorderSide(color: color),
  );

  Widget _body(BuildContext context, CatalogSearchState state) {
    switch (state.status) {
      case CatalogSearchStatus.idle:
        return state.query.isEmpty
            ? _Message(
                key: const ValueKey('catalog-idle'),
                text: context.tr('catalog.start'),
              )
            : const SizedBox.shrink();
      case CatalogSearchStatus.loading:
        return const Center(
          child: CircularProgressIndicator(
            color: AppColors.accent,
            strokeWidth: 1.5,
          ),
        );
      case CatalogSearchStatus.failed:
        return _Failure(kind: state.failure ?? CatalogFailureKind.server);
      case CatalogSearchStatus.loaded:
        if (state.items.isEmpty) {
          return _Message(
            key: const ValueKey('catalog-empty'),
            text: context.tr('catalog.empty'),
          );
        }
        return ListView.builder(
          controller: _scroll,
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
          itemCount: state.items.length + 2,
          itemBuilder: (context, index) {
            if (index == 0)
              return _Degraded(providers: state.degradedProviders);
            if (index == state.items.length + 1) return _Footer(state: state);
            return _ResultTile(item: state.items[index - 1]);
          },
        );
    }
  }
}

class _ResultTile extends StatelessWidget {
  const _ResultTile({required this.item});

  final CatalogItem item;

  @override
  Widget build(BuildContext context) {
    final item = this.item;
    final (subtitle, icon) = switch (item) {
      CatalogTrack t => (
        [
          if (t.artistLine.isNotEmpty) t.artistLine,
          if (t.album != null) t.album!.title,
          if (t.version.displayLabel != null) t.version.displayLabel!,
        ].join(' · '),
        Icons.music_note_rounded,
      ),
      CatalogAlbum a => (
        [?a.artistByline, ?a.albumType].join(' · '),
        Icons.album_outlined,
      ),
      CatalogArtist a => (a.disambiguation ?? '', Icons.person_outline_rounded),
    };
    final sources = item is CatalogTrack ? _providers(item.sources) : '';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: AppSurface(
        key: ValueKey('catalog-result-${item.id}'),
        padding: const EdgeInsets.all(14),
        onTap: item is CatalogTrack
            ? () => context.pushNamed(
                AppRouterNames.catalogTrack,
                pathParameters: {'id': item.id},
                extra: item,
              )
            : null,
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.s),
                color: AppColors.surface2,
                border: Border.all(color: AppColors.border),
              ),
              child: Icon(icon, size: 20, color: AppColors.textSub),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.displayTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodyM.copyWith(color: AppColors.text),
                  ),
                  if (subtitle.isNotEmpty)
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyS,
                    ),
                  if (sources.isNotEmpty)
                    Text(
                      context.tr(
                        'catalog.via',
                        namedArgs: {'providers': sources},
                      ),
                      key: ValueKey('catalog-source-${item.id}'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyXS.copyWith(color: AppColors.muted),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _providers(List<CatalogSource> sources) =>
    {for (final s in sources) providerLabel(s.provider)}.join(', ');

/// Provider ids are backend slugs; show them capitalised, never rewritten.
String providerLabel(String provider) {
  if (provider.toLowerCase() == 'musicbrainz') return 'MusicBrainz';
  if (provider.isEmpty) return provider;
  return provider[0].toUpperCase() + provider.substring(1);
}

class _Degraded extends StatelessWidget {
  const _Degraded({required this.providers});

  final List<CatalogProviderStatus> providers;

  @override
  Widget build(BuildContext context) {
    if (providers.isEmpty) return const SizedBox.shrink();
    return Padding(
      key: const ValueKey('catalog-partial'),
      padding: const EdgeInsets.only(bottom: 10),
      child: Text(
        context.tr(
          'catalog.partial',
          namedArgs: {
            'providers': providers
                .map((p) => providerLabel(p.provider))
                .join(', '),
          },
        ),
        style: AppText.bodyXS.copyWith(color: AppColors.textSub),
      ),
    );
  }
}

class _Footer extends StatelessWidget {
  const _Footer({required this.state});

  final CatalogSearchState state;

  @override
  Widget build(BuildContext context) {
    if (state.loadingMore) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child: CircularProgressIndicator(
            color: AppColors.accent,
            strokeWidth: 1.5,
          ),
        ),
      );
    }
    if (state.loadMoreFailed) {
      return TextButton(
        key: const ValueKey('catalog-load-more-retry'),
        onPressed: context.read<CatalogSearchCubit>().loadMore,
        child: Text(context.tr('common.retry')),
      );
    }
    return const SizedBox.shrink();
  }
}

class _Message extends StatelessWidget {
  const _Message({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(32, 32, 32, 0),
      child: Text(
        text,
        style: AppText.bodyL.copyWith(color: AppColors.textSub),
        textAlign: TextAlign.center,
      ),
    ),
  );
}

class _Failure extends StatelessWidget {
  const _Failure({required this.kind});

  final CatalogFailureKind kind;

  @override
  Widget build(BuildContext context) {
    final needsAccount = kind == CatalogFailureKind.accountRequired;
    return Center(
      child: Padding(
        key: ValueKey('catalog-failure-${kind.name}'),
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              context.tr('catalog.failure.${kind.name}'),
              style: AppText.bodyM,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            if (needsAccount)
              FilledButton(
                key: const ValueKey('catalog-sign-in'),
                onPressed: () => context.pushNamed(AppRouterNames.account),
                child: Text(context.tr('catalog.signIn')),
              )
            else
              TextButton(
                key: const ValueKey('catalog-retry'),
                onPressed: context.read<CatalogSearchCubit>().retry,
                child: Text(context.tr('common.retry')),
              ),
          ],
        ),
      ),
    );
  }
}

class _TypeChip extends StatelessWidget {
  const _TypeChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(AppRadius.pill),
    child: Container(
      constraints: const BoxConstraints(minHeight: 38),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: selected ? AppColors.surface2 : Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(
          color: selected ? AppColors.borderAct : AppColors.border,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: AppText.bodyS.copyWith(
              color: selected ? AppColors.text : AppColors.textSub,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
    ),
  );
}
