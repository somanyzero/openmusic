import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';

/// Which view of `GET /v1/sync` this client asks for: the legacy one (no
/// header) or the capable one (`X-OwlSonic-Capabilities`). A cursor belongs to
/// the view it was issued under, so a change of view is a re-bootstrap.
///
/// The view is what this build can really apply ([declarable]) intersected
/// with what the server advertises. While the server's answer is unknown
/// (offline, not fetched yet) the view the account last used is kept instead
/// of guessing a new one.
class SyncViewPolicy {
  SyncViewPolicy({
    required ClientCapabilities declarable,
    required Set<String>? Function() serverTokens,
  }) : _declarable = declarable,
       _serverTokens = serverTokens;

  final ClientCapabilities _declarable;
  final Set<String>? Function() _serverTokens;
  Set<String> _assumed = const {};

  /// The view the account last synced under, used while the server's
  /// advertised capabilities are unknown.
  void assume(String storedView) {
    _assumed = storedView.isEmpty ? const {} : storedView.split(',').toSet();
  }

  Set<String> get tokens {
    final server = _serverTokens();
    return _declarable.tokens.intersection(server ?? _assumed);
  }

  ClientCapabilities get capabilities => ClientCapabilities(tokens);

  /// Stable text of the view; empty for the legacy one.
  String get view => (tokens.toList()..sort()).join(',');
}
