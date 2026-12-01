/// Pseudo image URL for a cloud track whose artwork lives on the backend. It is
/// resolved to a short-lived signed URL at display time and never stores one.
const cloudArtworkScheme = 'owlsonic-artwork';

String cloudArtworkUri(String trackId) => '$cloudArtworkScheme:$trackId';

String? cloudArtworkTrackId(String? imageUrl) {
  if (imageUrl == null || !imageUrl.startsWith('$cloudArtworkScheme:')) {
    return null;
  }
  return imageUrl.substring(cloudArtworkScheme.length + 1);
}
