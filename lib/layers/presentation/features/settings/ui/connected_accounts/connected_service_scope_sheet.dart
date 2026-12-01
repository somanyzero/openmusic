import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';

final bool _isFlutterTest =
    !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');

TextStyle connOutfitStyle({
  double? fontSize,
  FontWeight? fontWeight,
  Color? color,
}) => _isFlutterTest
    ? TextStyle(fontSize: fontSize, fontWeight: fontWeight, color: color)
    : GoogleFonts.outfit(
        fontSize: fontSize,
        fontWeight: fontWeight,
        color: color,
      );

TextStyle connFigtreeStyle({
  double? fontSize,
  FontWeight? fontWeight,
  Color? color,
}) => _isFlutterTest
    ? TextStyle(fontSize: fontSize, fontWeight: fontWeight, color: color)
    : GoogleFonts.figtree(
        fontSize: fontSize,
        fontWeight: fontWeight,
        color: color,
      );

/// Checkbox picker modal shown right after connecting an account (and anytime
/// via "Источники / чекбоксы") allowing the user to select:
/// 1. `[x]` Liked Songs (`Любимые треки / Мне нравится`)
/// 2. `[x]` Individual Playlists (with search & Select All)
/// 3. Toggle `Автоматически добавлять новые треки`
class ConnectedServiceScopeSheet extends StatefulWidget {
  const ConnectedServiceScopeSheet({
    super.key,
    required this.overview,
    this.initialScope,
    this.isInitialConnect = true,
  });

  final RemoteCatalogOverview overview;
  final ConnectedSyncScope? initialScope;
  final bool isInitialConnect;

  @override
  State<ConnectedServiceScopeSheet> createState() =>
      _ConnectedServiceScopeSheetState();
}

class _ConnectedServiceScopeSheetState
    extends State<ConnectedServiceScopeSheet> {
  late bool _syncLikes;
  late Set<String> _selectedPlaylistIds;
  late bool _autoSyncEnabled;
  String _filter = '';

  @override
  void initState() {
    super.initState();
    final initial = widget.initialScope;
    if (initial != null) {
      _syncLikes = initial.syncLikes;
      _selectedPlaylistIds = Set<String>.from(initial.selectedPlaylistIds);
      _autoSyncEnabled = initial.autoSyncEnabled;
    } else {
      _syncLikes = true;
      _selectedPlaylistIds = {
        for (final p in widget.overview.playlists) p.id,
      };
      _autoSyncEnabled = true;
    }
  }

  int get _estimatedTrackCount {
    var total = _syncLikes ? widget.overview.likedCount : 0;
    for (final p in widget.overview.playlists) {
      if (_selectedPlaylistIds.contains(p.id)) {
        total += p.trackCount;
      }
    }
    return total;
  }

  List<RemotePlaylistSummary> get _filteredPlaylists {
    final q = _filter.trim().toLowerCase();
    if (q.isEmpty) return widget.overview.playlists;
    return [
      for (final p in widget.overview.playlists)
        if (p.title.toLowerCase().contains(q)) p,
    ];
  }

  void _toggleAllPlaylists() {
    final allIds = {for (final p in widget.overview.playlists) p.id};
    setState(() {
      if (_selectedPlaylistIds.length == allIds.length) {
        _selectedPlaylistIds.clear();
      } else {
        _selectedPlaylistIds = allIds;
      }
    });
  }

  void _confirm() {
    final chosenPlaylists = [
      for (final p in widget.overview.playlists)
        if (_selectedPlaylistIds.contains(p.id)) p,
    ];
    Navigator.of(context).pop(
      ConnectedSyncScope(
        syncLikes: _syncLikes,
        selectedPlaylists: chosenPlaylists,
        autoSyncEnabled: _autoSyncEnabled,
        playlistLocalIds: widget.initialScope?.playlistLocalIds ?? const {},
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final profile = widget.overview.profile;
    final playlists = _filteredPlaylists;
    final allSelected =
        widget.overview.playlists.isNotEmpty &&
        _selectedPlaylistIds.length == widget.overview.playlists.length;
    final canSubmit = _syncLikes || _selectedPlaylistIds.isNotEmpty;

    return Dialog(
      backgroundColor: AppColors.surface,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.cardBR,
        side: const BorderSide(color: AppColors.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 540, maxHeight: 680),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
              child: Row(
                children: [
                  _AvatarThumb(url: profile.avatarUrl, name: profile.displayName),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          context.tr('connectedServices.scopeTitle'),
                          style: connOutfitStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                            color: AppColors.text,
                          ),
                        ),
                        Text(
                          profile.handle != null
                              ? '${profile.displayName} · ${profile.handle}'
                              : profile.displayName,
                          style: AppText.bodyS.copyWith(
                            color: AppColors.textSub,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close, color: AppColors.textSub),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: AppColors.border),
            Flexible(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
                shrinkWrap: true,
                children: [
                  // 1. Liked Songs Checkbox Card
                  InkWell(
                    key: const ValueKey('scope-checkbox-likes'),
                    onTap: () => setState(() => _syncLikes = !_syncLikes),
                    borderRadius: BorderRadius.circular(12),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.bg,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: _syncLikes
                              ? AppColors.borderAct
                              : AppColors.border,
                        ),
                      ),
                      child: Row(
                        children: [
                          Checkbox(
                            value: _syncLikes,
                            onChanged: (v) =>
                                setState(() => _syncLikes = v ?? false),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: AppColors.surface2,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Icon(
                              Icons.favorite_rounded,
                              color: AppColors.text,
                              size: 20,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  context.tr('connectedServices.likedTracks'),
                                  style: connFigtreeStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.text,
                                  ),
                                ),
                                Text(
                                  context.tr(
                                    'connectedServices.tracksCount',
                                    namedArgs: {
                                      'count': '${widget.overview.likedCount}',
                                    },
                                  ),
                                  style: AppText.bodyS.copyWith(
                                    color: AppColors.textSub,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(height: 18),

                  // 2. Playlists Section Header
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          context
                              .tr('connectedServices.playlistsHeader')
                              .toUpperCase(),
                          style: AppText.label,
                        ),
                      ),
                      if (widget.overview.playlists.isNotEmpty)
                        TextButton(
                          onPressed: _toggleAllPlaylists,
                          child: Text(
                            allSelected
                                ? context.tr('connectedServices.unselectAll')
                                : context.tr('connectedServices.selectAll'),
                            style: AppText.bodyS.copyWith(
                              color: AppColors.text,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),

                  if (widget.overview.playlists.length > 5) ...[
                    const SizedBox(height: 6),
                    TextField(
                      onChanged: (v) => setState(() => _filter = v),
                      style: AppText.bodyM.copyWith(color: AppColors.text),
                      decoration: InputDecoration(
                        isDense: true,
                        prefixIcon: const Icon(
                          Icons.search,
                          size: 18,
                          color: AppColors.textSub,
                        ),
                        hintText: context.tr(
                          'connectedServices.searchPlaylists',
                        ),
                        hintStyle: AppText.bodyS.copyWith(
                          color: AppColors.textSub,
                        ),
                        filled: true,
                        fillColor: AppColors.bg,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: AppColors.border),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: AppColors.border),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],

                  if (widget.overview.playlists.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      child: Text(
                        context.tr('connectedServices.noPlaylistsFound'),
                        style: AppText.bodyM.copyWith(color: AppColors.textSub),
                      ),
                    )
                  else
                    for (final pl in playlists)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: InkWell(
                          key: ValueKey('scope-checkbox-pl-${pl.id}'),
                          onTap: () => setState(() {
                            if (!_selectedPlaylistIds.remove(pl.id)) {
                              _selectedPlaylistIds.add(pl.id);
                            }
                          }),
                          borderRadius: BorderRadius.circular(10),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.bg,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: _selectedPlaylistIds.contains(pl.id)
                                    ? AppColors.borderAct
                                    : AppColors.border,
                              ),
                            ),
                            child: Row(
                              children: [
                                Checkbox(
                                  value: _selectedPlaylistIds.contains(pl.id),
                                  onChanged: (checked) => setState(() {
                                    if (checked == true) {
                                      _selectedPlaylistIds.add(pl.id);
                                    } else {
                                      _selectedPlaylistIds.remove(pl.id);
                                    }
                                  }),
                                ),
                                const SizedBox(width: 6),
                                _PlaylistCoverThumb(url: pl.artworkUrl),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        pl.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: connFigtreeStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          color: AppColors.text,
                                        ),
                                      ),
                                      Text(
                                        context.tr(
                                          'connectedServices.tracksCount',
                                          namedArgs: {
                                            'count': '${pl.trackCount}',
                                          },
                                        ),
                                        style: AppText.bodyS.copyWith(
                                          color: AppColors.textSub,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                ],
              ),
            ),
            const Divider(height: 1, color: AppColors.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.tr('connectedServices.autoSyncToggle'),
                              style: connFigtreeStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: AppColors.text,
                              ),
                            ),
                            Text(
                              context.tr('connectedServices.autoSyncSubtitle'),
                              style: AppText.bodyS.copyWith(
                                color: AppColors.textSub,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Switch.adaptive(
                        key: const ValueKey('scope-switch-autosync'),
                        value: _autoSyncEnabled,
                        onChanged: (v) =>
                            setState(() => _autoSyncEnabled = v),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    key: const ValueKey('scope-submit-btn'),
                    onPressed: canSubmit ? _confirm : null,
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.text,
                      foregroundColor: AppColors.bg,
                      minimumSize: const Size.fromHeight(44),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    child: Text(
                      widget.isInitialConnect
                          ? context.tr(
                              'connectedServices.importSelectedBtn',
                              namedArgs: {'count': '$_estimatedTrackCount'},
                            )
                          : context.tr('connectedServices.saveSourcesBtn'),
                      style: connFigtreeStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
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

class _AvatarThumb extends StatelessWidget {
  const _AvatarThumb({required this.url, required this.name});

  final String? url;
  final String name;

  @override
  Widget build(BuildContext context) {
    if (url != null && url!.isNotEmpty) {
      return ClipOval(
        child: CachedNetworkImage(
          imageUrl: url!,
          width: 38,
          height: 38,
          fit: BoxFit.cover,
          errorWidget: (_, _, _) => _fallback(),
        ),
      );
    }
    return _fallback();
  }

  Widget _fallback() => Container(
    width: 38,
    height: 38,
    alignment: Alignment.center,
    decoration: const BoxDecoration(
      color: AppColors.surface2,
      shape: BoxShape.circle,
    ),
    child: Text(
      name.isNotEmpty ? name.characters.first.toUpperCase() : '?',
      style: connOutfitStyle(
        fontSize: 15,
        fontWeight: FontWeight.w700,
        color: AppColors.text,
      ),
    ),
  );
}

class _PlaylistCoverThumb extends StatelessWidget {
  const _PlaylistCoverThumb({required this.url});

  final String? url;

  @override
  Widget build(BuildContext context) {
    if (url != null && url!.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: CachedNetworkImage(
          imageUrl: url!,
          width: 38,
          height: 38,
          fit: BoxFit.cover,
          errorWidget: (_, _, _) => _fallback(),
        ),
      );
    }
    return _fallback();
  }

  Widget _fallback() => Container(
    width: 38,
    height: 38,
    decoration: BoxDecoration(
      color: AppColors.surface2,
      borderRadius: BorderRadius.circular(6),
    ),
    child: const Icon(
      Icons.queue_music_rounded,
      color: AppColors.textSub,
      size: 18,
    ),
  );
}
