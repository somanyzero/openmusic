import 'package:just_audio/just_audio.dart';
import 'package:owlsonic/core/services/audio_player/cloud_stream_audio_source.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/domain/entities/playable_ref.dart';

/// Finds the current signed URL of a provider item's shared stream. The URL
/// is a bearer secret: it is handed straight to the source and never stored.
abstract interface class SharedStreamLocator {
  /// A usable URL now, or null when there is no verified stream (any longer).
  Future<Uri?> current(PlayableRef item);

  /// The URL was rejected (expired, revoked): forget it and ask again.
  Future<Uri?> renew(PlayableRef item, {Uri? rejectedUrl});
}

/// [SharedStreamLocator] over the cloud-first resolver. Reading audio needs an
/// answer, not a quick one, so it waits longer than the start-up budget.
class ResolverSharedStreamLocator implements SharedStreamLocator {
  ResolverSharedStreamLocator(
    this._resolver, {
    this.patience = const Duration(seconds: 8),
  });

  final SharedSourceResolver _resolver;
  final Duration patience;

  /// A provider item is looked up by its provider identity, a shared asset by
  /// its own id; nothing else is playable this way.
  ProviderRef _ref(PlayableRef item) => switch (item) {
    ProviderItemRef() => ProviderRef(item.provider, item.providerTrackId),
    SharedAssetRef() => ProviderRef.asset(item.assetId),
    _ => throw ArgumentError.value(item, 'item', 'not a streamable reference'),
  };

  @override
  Future<Uri?> current(PlayableRef item) async {
    final choice = await _resolver.choose(_ref(item), within: patience);
    return choice is UseShared ? choice.stream.uri : null;
  }

  @override
  Future<Uri?> renew(PlayableRef item, {Uri? rejectedUrl}) async {
    _resolver.reportStreamRejected(_ref(item), rejectedUrl: rejectedUrl);
    return current(item);
  }
}

/// The engine source for a provider item: ranged reads with seeking, one URL
/// renewal after a rejection. A late resolver answer never swaps the source of
/// a track that is already playing; the source just keeps reading.
AudioSource buildSharedStreamSource(
  PlayableRef item,
  SharedStreamLocator locator, {
  Object? tag,
}) => SharedStreamAudioSource(
  currentUri: () => locator.current(item),
  renewUri: () => locator.renew(item),
  renewRejectedUri: (rejectedUrl) =>
      locator.renew(item, rejectedUrl: rejectedUrl),
  tag: tag,
);
