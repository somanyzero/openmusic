import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/domain/entities/owlsonic2/owlsonic2_models.dart';

/// `POST /v1/playback/resolve` as the player's [SharedAvailabilityGateway].
///
/// * `AVAILABLE` -> a stream; `NOT_FOUND` -> null (play the provider way);
/// * `TEMPORARILY_UNAVAILABLE` -> a retryable failure with the server's wait;
/// * 404 (the route is off), 429, 401, 5xx and network trouble -> typed
///   failures the resolver turns into "use the provider" without blocking.
/// The container list is a hint only; the server decides what it can serve.
class OwlSonicSharedGateway implements SharedAvailabilityGateway {
  OwlSonicSharedGateway(
    this._api, {
    this.supportedContainers,
    this.onRouteNotFound,
    this.isEnabled,
  });

  final OwlSonic2Api _api;
  final List<String>? supportedContainers;

  /// Called when the route answered 404: the server's flags may have changed.
  final void Function()? onRouteNotFound;

  /// False while the server has not said that shared playback is on: no
  /// request is made at all.
  final bool Function()? isEnabled;

  @override
  Future<SharedStream?> resolve(ProviderRef ref) async {
    if (isEnabled != null && !isEnabled!()) {
      throw const SharedResolveException(SharedResolveFailureKind.featureOff);
    }
    final ResolveResult result;
    try {
      result = ref.isAsset
          ? await _api.resolveAsset(
              ref.assetId,
              supportedContainers: supportedContainers,
            )
          : await _api.resolve(
              provider: ref.provider,
              providerTrackId: ref.providerTrackId,
              supportedContainers: supportedContainers,
            );
    } on OwlSonicApiException catch (error) {
      throw _failure(error);
    }
    switch (result) {
      case ResolveAvailable(:final assetId, :final stream):
        return SharedStream(
          uri: stream.url,
          expiresAt: stream.expiresAt,
          assetId: assetId,
          mimeType: stream.mimeType,
          contentLength: stream.contentLength,
          duration: Duration(milliseconds: stream.durationMs),
        );
      case ResolveNotFound():
        return null;
      case ResolveTemporarilyUnavailable(:final retryAfterSeconds):
        throw SharedResolveException(
          SharedResolveFailureKind.server,
          retryAfter: retryAfterSeconds == null
              ? null
              : Duration(seconds: retryAfterSeconds.clamp(1, 300)),
        );
    }
  }

  SharedResolveException _failure(OwlSonicApiException error) {
    if (error.statusCode == 404) {
      onRouteNotFound?.call();
      return const SharedResolveException(SharedResolveFailureKind.featureOff);
    }
    if (error.statusCode == 429) {
      return SharedResolveException(
        SharedResolveFailureKind.rateLimited,
        retryAfter: error.retryAfter,
      );
    }
    if (error.statusCode == 422) {
      // A malformed identity (for example a non-UUID asset id): not retried.
      return const SharedResolveException(
        SharedResolveFailureKind.invalidRequest,
      );
    }
    if (error.isUnauthorized) {
      return const SharedResolveException(
        SharedResolveFailureKind.unauthorized,
      );
    }
    if (error.isNetwork) {
      return const SharedResolveException(SharedResolveFailureKind.network);
    }
    return SharedResolveException(
      SharedResolveFailureKind.server,
      retryAfter: error.retryAfter,
    );
  }
}

/// Containers this device's player is expected to decode, sent as a hint.
/// Apple platforms have no native Ogg support; the rest play everything the
/// server accepts. Unverified on hardware.
List<String> defaultSupportedContainers({required bool isApple}) => isApple
    ? const ['mp3', 'm4a', 'flac', 'wav']
    : const ['mp3', 'm4a', 'flac', 'wav', 'ogg_vorbis', 'ogg_opus'];
