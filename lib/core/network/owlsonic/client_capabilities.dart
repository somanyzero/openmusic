/// Optional protocol features this build can really read, sent to the backend
/// as `X-OwlSonic-Capabilities` so it may serve newer sync events.
///
/// A token is declared only when the client implements it end to end. A build
/// that declares nothing sends no header and is served the legacy view.
class ClientCapabilities {
  const ClientCapabilities([this.tokens = const {}]);

  static const headerName = 'X-OwlSonic-Capabilities';

  final Set<String> tokens;

  /// Tokens the client supports and the backend has advertised (for example
  /// in `GET /v1/capabilities`). Nothing is declared on a guess.
  ClientCapabilities negotiate(Set<String> advertised) =>
      ClientCapabilities(tokens.intersection(advertised));

  Map<String, String> get headers => tokens.isEmpty
      ? const {}
      : {headerName: (tokens.toList()..sort()).join(',')};
}

/// An optional protocol feature the client could declare.
class CapabilityDefinition {
  const CapabilityDefinition({
    required this.token,
    required this.requiredEvents,
    required this.contractConfirmed,
  });

  final String token;

  /// Every sync `(type, version)` the client must apply to honour the token.
  final Set<(String, int)> requiredEvents;

  /// True only once the backend published this exact token in its contract.
  final bool contractConfirmed;
}

/// Capabilities the backend defines (contract 8d53911b: `GET /v1/capabilities`
/// `sync_capabilities`, handoff "Sync capability"). The token below is the
/// exact string of the contract.
const knownCapabilities = <CapabilityDefinition>[
  CapabilityDefinition(
    token: syncExtToken,
    requiredEvents: {
      ('library.external.upsert', 1),
      ('library.external.delete', 1),
      ('playlist.items', 2),
      ('history.append', 2),
    },
    contractConfirmed: true,
  ),
];

/// Unified Library sync events and typed playlist references.
const syncExtToken = 'sync-ext.v1';

/// The tokens this build may truthfully declare: confirmed by the contract and
/// fully supported by the local sync parser (persistence and application are
/// part of "supported" - a pair is added to the parser only with them).
ClientCapabilities declarableCapabilities({
  required bool Function(String type, int version) supportsEvent,
  List<CapabilityDefinition> definitions = knownCapabilities,
}) => ClientCapabilities({
  for (final d in definitions)
    if (d.contractConfirmed &&
        d.requiredEvents.every((e) => supportsEvent(e.$1, e.$2)))
      d.token,
});
