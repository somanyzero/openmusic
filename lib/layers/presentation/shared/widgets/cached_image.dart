import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/services/cloud/signed_url_cache.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_artwork.dart';

class CachedImage extends StatelessWidget {
  const CachedImage({
    super.key,
    this.url,
    this.filePath,
    required this.size,
    this.width,
    this.height,
    this.fallback,
  });
  final String? url;
  final String? filePath;
  final double size;
  final double? width;
  final double? height;
  final Widget? fallback;

  static int _targetDecodeDimension(
    BuildContext context,
    double width,
    double height,
  ) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final logical = width.isFinite && width > 0
        ? (height.isFinite && height > width ? height : width)
        : (height.isFinite && height > 0 ? height : 256.0);
    final scaled = logical * dpr;
    if (!scaled.isFinite || scaled <= 0) return 512;
    return scaled.round().clamp(64, 1024);
  }

  @override
  Widget build(BuildContext context) {
    final resolvedWidth = width ?? size;
    final resolvedHeight = height ?? size;
    final decodePx = _targetDecodeDimension(
      context,
      resolvedWidth,
      resolvedHeight,
    );

    final cloudTrackId = cloudArtworkTrackId(url);
    if (cloudTrackId != null) {
      return _CloudArtwork(
        trackId: cloudTrackId,
        width: resolvedWidth,
        height: resolvedHeight,
        decodePx: decodePx,
        fallback: fallback ?? const Icon(Icons.image),
      );
    }

    // Local imports store the extracted artwork as a plain file path in
    // `url`; CachedNetworkImage cannot load those.
    final localPath =
        filePath ??
        (url != null && !_httpSchemeRegex.hasMatch(url!) ? url : null);

    if (localPath != null) {
      return Image.file(
        File(localPath),
        width: resolvedWidth,
        height: resolvedHeight,
        cacheWidth: decodePx,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.low,
        errorBuilder: (context, error, stackTrace) =>
            fallback ?? const Icon(Icons.image),
      );
    }

    if (url != null) {
      return CachedNetworkImage(
        imageUrl: url!,
        width: resolvedWidth,
        height: resolvedHeight,
        memCacheWidth: decodePx,
        maxWidthDiskCache: 1024,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.low,
        errorWidget: (context, url, error) =>
            fallback ?? const Icon(Icons.image),
      );
    }

    return SizedBox(
      width: resolvedWidth,
      height: resolvedHeight,
      child: Center(child: fallback ?? const Icon(Icons.image)),
    );
  }

  static final _httpSchemeRegex = RegExp(r'^https?://', caseSensitive: false);
}

/// Artwork of an OwlSonic cloud track: a short-lived signed URL from
/// `GET /v1/library/{id}/artwork`, never persisted. The image cache key is the
/// track id, so a fresh signed URL does not re-download cached bytes.
class _CloudArtwork extends StatefulWidget {
  const _CloudArtwork({
    required this.trackId,
    required this.width,
    required this.height,
    required this.decodePx,
    required this.fallback,
  });

  final String trackId;
  final double width;
  final double height;
  final int decodePx;
  final Widget fallback;

  static SignedUrlCache? get _urls =>
      getIt.isRegistered<SignedUrlCache>(instanceName: 'cloudArtworkUrls')
      ? getIt<SignedUrlCache>(instanceName: 'cloudArtworkUrls')
      : null;

  @override
  State<_CloudArtwork> createState() => _CloudArtworkState();
}

class _CloudArtworkState extends State<_CloudArtwork> {
  Future<Uri?>? _url;
  Uri? _resolvedSync;
  bool _retried = false;

  @override
  void initState() {
    super.initState();
    _prime();
  }

  @override
  void didUpdateWidget(covariant _CloudArtwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.trackId != widget.trackId) {
      _retried = false;
      _prime();
    }
  }

  void _prime() {
    final urls = _CloudArtwork._urls;
    final syncHit = urls?.peek(widget.trackId);
    if (syncHit != null) {
      _resolvedSync = syncHit.url;
      _url = null;
      return;
    }
    _resolvedSync = null;
    _url = _resolve();
  }

  Future<Uri?> _resolve() async {
    final urls = _CloudArtwork._urls;
    if (urls == null) return null;
    try {
      return (await urls.get(widget.trackId)).url;
    } catch (_) {
      return null; // offline / no artwork: show the placeholder
    }
  }

  void _onImageError() {
    if (_retried) return;
    _retried = true;
    // Expired or rejected signed URL: re-acquire once.
    _CloudArtwork._urls?.invalidate(widget.trackId);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        setState(() {
          _resolvedSync = null;
          _url = _resolve();
        });
      }
    });
  }

  Widget _buildImage(Uri uri) => CachedNetworkImage(
    imageUrl: uri.toString(),
    cacheKey: cloudArtworkUri(widget.trackId),
    width: widget.width,
    height: widget.height,
    memCacheWidth: widget.decodePx,
    maxWidthDiskCache: 1024,
    fit: BoxFit.cover,
    filterQuality: FilterQuality.low,
    errorWidget: (context, _, _) {
      _onImageError();
      return widget.fallback;
    },
  );

  @override
  Widget build(BuildContext context) {
    final syncUri = _resolvedSync ?? _CloudArtwork._urls?.peek(widget.trackId)?.url;
    if (syncUri != null) {
      return _buildImage(syncUri);
    }
    return FutureBuilder<Uri?>(
      future: _url,
      builder: (context, snapshot) {
        final uri = snapshot.data;
        if (uri == null) {
          return SizedBox(
            width: widget.width,
            height: widget.height,
            child: Center(child: widget.fallback),
          );
        }
        return _buildImage(uri);
      },
    );
  }
}
