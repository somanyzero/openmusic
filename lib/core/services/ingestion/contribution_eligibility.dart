import 'package:owlsonic/core/services/playback/provider_playback_planning.dart';
import 'package:owlsonic/core/services/playback/shared_source_resolver.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track.dart';

enum ContributionIneligible {
  noFile,
  notFromProvider,
  noProviderIdentity,
  privateCloudTrack,
}

class ContributionCheck {
  const ContributionCheck.eligible(ProviderRef this.claim) : reason = null;
  const ContributionCheck.ineligible(ContributionIneligible this.reason)
    : claim = null;

  /// The provider identity the contribution claims (a claim, never proof).
  final ProviderRef? claim;
  final ContributionIneligible? reason;

  bool get isEligible => claim != null;
}

/// Which tracks may ever be offered for contribution.
///
/// Only a complete file this app itself fetched from a provider counts, and it
/// claims that provider's own identity. A user's own imports have no provider
/// identity, OwlSonic cloud tracks are private uploads (never shared
/// retroactively), and a Spotify song whose audio came from another upload
/// would claim the wrong recording.
ContributionCheck checkContribution(Track track) {
  if (track.isCloudTrack) {
    return const ContributionCheck.ineligible(
      ContributionIneligible.privateCloudTrack,
    );
  }
  if (track.filePath == null) {
    return const ContributionCheck.ineligible(ContributionIneligible.noFile);
  }
  final type = track.source.type;
  if (type != SourceType.youtube && type != SourceType.soundcloud) {
    return const ContributionCheck.ineligible(
      ContributionIneligible.notFromProvider,
    );
  }
  final ref = providerRefOf(track);
  if (ref == null) {
    return const ContributionCheck.ineligible(
      ContributionIneligible.noProviderIdentity,
    );
  }
  return ContributionCheck.eligible(ref);
}
