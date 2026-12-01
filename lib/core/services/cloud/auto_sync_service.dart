import 'dart:async';

import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:owlsonic/core/services/cloud/auto_sync_settings.dart';
import 'package:owlsonic/core/services/cloud/cloud_playlist_sync.dart';
import 'package:owlsonic/core/services/cloud/local_library_migration.dart';
import 'package:owlsonic/core/utils/app_logger.dart';

/// Sends the whole local library to OwlSonic while the setting is on: first
/// the tracks, then the playlists (which need the tracks to exist there).
///
/// It runs after every sync (sign-in, app start, resume, the foreground
/// timer), when the setting changes, and when the connection becomes allowed
/// (Wi-Fi only). Passes never overlap; a request during a pass schedules one
/// more.
class AutoSyncService {
  AutoSyncService({
    required AuthSession session,
    required AutoSyncPolicy policy,
    required LocalLibraryMigration tracks,
    required CloudPlaylistSync playlists,
    required bool configured,
    AccountScope? scope,
    LocalLibrarySyncConsentStore? consent,
  }) : _session = session,
       _policy = policy,
       _tracks = tracks,
       _playlists = playlists,
       _configured = configured,
       _scope = scope,
       _consent = consent;

  final AuthSession _session;
  final AutoSyncPolicy _policy;
  final LocalLibraryMigration _tracks;
  final CloudPlaylistSync _playlists;
  final bool _configured;
  final AccountScope? _scope;
  final LocalLibrarySyncConsentStore? _consent;

  Future<void>? _running;
  bool _again = false;
  bool _started = false;
  bool _suppressConsentTrigger = false;
  AutoSyncPrefs? _lastPrefs;
  StreamSubscription<void>? _network;

  /// Starts reacting to setting, consent and connection changes.
  void start() {
    if (!_configured || _started) return;
    _started = true;
    _lastPrefs = _policy.prefs;
    _policy.settings.current.addListener(_onPrefs);
    _consent?.changes.addListener(_onConsent);
    _network = _policy.networkChanges.listen((_) => unawaited(run()));
  }

  void stop() {
    if (!_started) return;
    _started = false;
    _policy.settings.current.removeListener(_onPrefs);
    _consent?.changes.removeListener(_onConsent);
    final sub = _network;
    _network = null;
    if (sub != null) unawaited(sub.cancel());
  }

  void _onPrefs() {
    final next = _policy.prefs;
    final previous = _lastPrefs;
    _lastPrefs = next;
    // Turning sync on, or allowing mobile data, can only add work.
    if (next.enabled && (previous == null || previous != next)) {
      unawaited(run());
    }
  }

  void _onConsent() {
    if (_suppressConsentTrigger) return;
    final consent = _consent;
    if (consent == null) return;
    final owner = _scope?.ownerKey;
    if (owner != null &&
        consent.decisionFor(owner) == LocalLibrarySyncDecision.allowed) {
      unawaited(run());
    }
  }

  Future<void> run() {
    if (!_configured || !_session.isSignedIn) return Future.value();
    if (_scope != null && _scope.ownerKey == null) return Future.value();
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    final pass = _loop().whenComplete(() => _running = null);
    _running = pass;
    return pass;
  }

  Future<void> _loop() async {
    do {
      _again = false;
      try {
        final epoch = _session.epoch;
        final work = _scope?.begin();
        if (_scope != null && work == null) return;
        final owner = work?.ownerKey;
        bool stillSameAccount() =>
            _session.isSignedIn &&
            _session.isCurrent(epoch) &&
            (work == null || work.isCurrent);

        if (!stillSameAccount() || !await _policy.allowsUploadNow()) return;
        if (!stillSameAccount()) return;

        if (owner != null && _consent != null) {
          final decision = _consent.decisionFor(owner);
          if (decision == LocalLibrarySyncDecision.declined) return;
          if (decision == LocalLibrarySyncDecision.undecided) {
            final hasTracks = (await _tracks.candidates()).isNotEmpty;
            if (!stillSameAccount()) return;
            final hasPlaylists = await _playlists.hasLocalOnlyPlaylists();
            if (!stillSameAccount()) return;
            if (hasTracks || hasPlaylists) {
              // Pre-existing local music or playlists exist on this device;
              // leave undecided so the UI asks the user before uploading.
              return;
            }
            _suppressConsentTrigger = true;
            try {
              await _consent.setDecision(
                owner,
                LocalLibrarySyncDecision.allowed,
              );
            } finally {
              _suppressConsentTrigger = false;
            }
            if (!stillSameAccount()) return;
          }
        }

        await _tracks.uploadWaiting();
        if (!stillSameAccount()) return;
        await _playlists.reconcile();
      } catch (error, stackTrace) {
        // Offline or server trouble: the next sync tries again.
        await AppLogger.warning(
          'Auto-sync pass stopped.',
          operation: 'owlsonic.auto_sync',
          error: error,
          stackTrace: stackTrace,
        );
        return;
      }
    } while (_again);
  }

  /// "Sync" on one song of a playlist: uploads it, then adds it to the server
  /// playlists that were waiting for it. Works with auto-sync switched off.
  Future<void> syncTrack(String trackId) async {
    if (!_configured || !_session.isSignedIn) return;
    final epoch = _session.epoch;
    final work = _scope?.begin();
    if (_scope != null && work == null) return;
    await _tracks.uploadNow(trackId);
    if (!_session.isCurrent(epoch) || (work != null && !work.isCurrent)) return;
    try {
      await _playlists.addUploadedTracks();
    } catch (error, stackTrace) {
      await AppLogger.warning(
        'Could not add the synced song to its playlists.',
        operation: 'owlsonic.auto_sync.track',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> dispose() async {
    _started = false;
    _policy.settings.current.removeListener(_onPrefs);
    _consent?.changes.removeListener(_onConsent);
    final sub = _network;
    _network = null;
    await sub?.cancel();
  }
}
