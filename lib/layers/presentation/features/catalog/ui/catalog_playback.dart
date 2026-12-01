import 'package:flutter/material.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/playback/shared_playback_launcher.dart';
import 'package:owlsonic/layers/domain/entities/catalog/catalog_models.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';
import 'package:owlsonic/layers/domain/entities/shared_playable.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/presentation/shared/playback/shared_play.dart';

enum CatalogPlayOutcome { started, noStream, busy, featureOff }

/// Providers whose own song identity can be saved to the Library and played
/// from a shared stream. Metadata-only providers (MusicBrainz) cannot.
const streamingProviders = {'youtube', 'soundcloud', 'spotify'};

/// The source to save: the recording's own entry at a streaming provider.
CatalogSource? saveableSource(CatalogTrack track) {
  for (final s in track.sources) {
    if (streamingProviders.contains(s.provider)) return s;
  }
  return null;
}

/// Asks the server whether OwlSonic holds verified audio for this catalog
/// recording and, if so, plays it by asset id: no Library entry, no download.
/// The answer never depends on who asks; an unsupported or unverified source
/// is reported as "no stream", never as playing.
Future<CatalogPlayOutcome> playCatalogTrack(
  BuildContext context,
  CatalogTrack track, {
  OwlSonic2ClientPort? api,
  SharedPlaybackLauncher? launcher,
}) async {
  if (api == null && !getIt.isRegistered<OwlSonic2ClientPort>()) {
    return CatalogPlayOutcome.featureOff;
  }
  final client = api ?? getIt<OwlSonic2ClientPort>();
  var busy = false;
  for (final source in track.sources) {
    final ResolveResult result;
    try {
      result = await client.resolve(
        provider: source.provider,
        providerTrackId: source.providerTrackId,
        catalogTrackId: track.id,
      );
    } on OwlSonicApiException catch (error) {
      if (error.statusCode == 404) return CatalogPlayOutcome.featureOff;
      busy = true;
      continue;
    } on Object {
      busy = true;
      continue;
    }
    switch (result) {
      case ResolveAvailable(:final assetId):
        if (!context.mounted) return CatalogPlayOutcome.started;
        final played = await playSharedPlayable(
          context,
          SharedPlayable.asset(
            assetId: assetId,
            title: track.title,
            artists: [for (final a in track.artists) a.name],
            album: track.album?.title,
            duration: track.duration,
          ),
          launcher: launcher,
        );
        switch (played) {
          case SharedPlayResult.started:
            return CatalogPlayOutcome.started;
          case SharedPlayResult.featureOff:
            return CatalogPlayOutcome.featureOff;
          case SharedPlayResult.notAvailable:
            continue;
        }
      case ResolveNotFound():
        continue;
      case ResolveTemporarilyUnavailable():
        busy = true;
    }
  }
  return busy ? CatalogPlayOutcome.busy : CatalogPlayOutcome.noStream;
}
