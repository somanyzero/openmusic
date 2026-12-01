import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:owlsonic/layers/domain/entities/ingestion/audio_ingestion_job.dart';
import 'package:owlsonic/layers/data/datasources/local/ingestion/audio_ingestion_job_store.dart';
import 'package:owlsonic/core/services/ingestion/ingestion_policy.dart';
import 'package:owlsonic/core/services/ingestion/file_digest_service.dart';
import 'package:owlsonic/core/services/ingestion/audio_ingestion_worker.dart';
import 'package:owlsonic/core/services/account_scope.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:owlsonic/core/config/owlsonic_api_config.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/client_capabilities.dart';
import 'package:owlsonic/core/network/owlsonic/installation_identity.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_client.dart';
import 'package:owlsonic/core/services/cloud/cloud_sync_coordinator.dart';
import 'package:owlsonic/core/services/cloud/sync_engine.dart';
import 'package:owlsonic/core/services/cloud/sync_view.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/data/datasources/remote/owlsonic/owlsonic_sync_parser.dart';
import 'package:owlsonic/layers/data/repositories/cloud_local_store.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic2_api.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_cloud_repositories.dart';
import 'package:owlsonic/layers/data/repositories/owlsonic_track_upload_repository.dart';
import 'package:owlsonic/layers/domain/entities/cloud/cloud_upload.dart';
import 'package:uuid/uuid.dart';

import '../support/fake_owlsonic_backend.dart'
    show
        MemoryInstallationIdStorage,
        MemoryPendingVerificationStore,
        MemoryTokenStore;

/// The isolated local OwlSonic backend started by
/// `scripts/local_integration.py up` (see docs/contract/LOCAL_INTEGRATION.md).
/// Live tests run only when `OWLSONIC_LIVE=1`; otherwise they are reported as
/// skipped with the reason, never as passed.
class LiveEnv {
  LiveEnv._(this.baseUrl, this.storageEndpoint, this.statePath);

  final String baseUrl;
  final String storageEndpoint;
  final String statePath;

  static const password = 'Dev-pass-12345';

  static LiveEnv? tryLoad() {
    if (Platform.environment['OWLSONIC_LIVE'] != '1') return null;
    final path =
        Platform.environment['OWLSONIC_LIVE_STATE'] ??
        '${Platform.environment['HOME']}/.owlsonic-local/state.json';
    final file = File(path);
    if (!file.existsSync()) return null;
    final state = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    return LiveEnv._(
      state['base_url'] as String,
      state['storage_endpoint'] as String,
      path,
    );
  }

  static String get skipReason =>
      'live backend not configured: start it with tool/live/run_live_tests.sh '
      '(sets OWLSONIC_LIVE=1)';

  /// Operator step on the isolated backend (e-mail verification, shared audio
  /// verification/revocation). Throws if the helper fails.
  Future<Map<String, dynamic>> operator(
    String action,
    List<String> args,
  ) async {
    final backend =
        Platform.environment['OWLSONIC_BACKEND_DIR'] ??
        '${Platform.environment['HOME']}/owlsonic-backend';
    final result = await Process.run('$backend/.venv/bin/python', [
      'tool/live/operator.py',
      statePath,
      action,
      ...args,
    ]);
    if (result.exitCode != 0) {
      throw StateError('operator $action failed: ${result.stderr}');
    }
    return jsonDecode((result.stdout as String).trim().split('\n').last)
        as Map<String, dynamic>;
  }

  /// A fresh Flutter-side client state: its own tokens, installation id and
  /// HTTP stack, as if it were another device.
  LiveClient newClient({String? installation}) =>
      LiveClient._(this, installation);
}

class LiveClient {
  LiveClient._(this.env, String? installation) {
    final tokens = MemoryTokenStore();
    session = AuthSession(store: tokens);
    tokenStore = tokens;
    client = OwlSonicApiClient(
      config: OwlSonicApiConfig(
        environment: OwlSonicEnvironment.development,
        baseUrl: env.baseUrl,
      ),
      session: session,
      dio: Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 60),
          responseType: ResponseType.json,
        ),
      ),
    );
    auth = OwlSonicAuthRepository(
      client: client,
      identity: InstallationIdentity(
        storage: MemoryInstallationIdStorage()..value = installation,
      ),
      pending: MemoryPendingVerificationStore(),
      appVersion: '1.0.0',
    );
  }

  final LiveEnv env;
  late final MemoryTokenStore tokenStore;
  late final AuthSession session;
  late final OwlSonicApiClient client;
  late final OwlSonicAuthRepository auth;
  String? email;

  /// Register (the backend answers 503 after creating the pending account
  /// because no mail provider exists locally), verify through the operator
  /// command, then sign in through the Flutter auth repository.
  Future<void> createAccountAndLogin(String who) async {
    email = '$who-${DateTime.now().microsecondsSinceEpoch}@local.example.com';
    try {
      await auth.register(email: email!, password: LiveEnv.password);
    } on Object {
      // 503 EMAIL_DELIVERY_FAILED is the documented local outcome.
    }
    await env.operator('verify-email', [email!]);
    await auth.login(email: email!, password: LiveEnv.password);
  }
}

// ── A whole Flutter client state for one device ────────────────────────────

class _MemOwner implements CloudAccountOwnerStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String? accountId) async => value = accountId;
}

class _MemCursor implements SyncCursorStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String cursor) async => value = cursor;
  @override
  Future<void> clear() async => value = null;
}

class _MemEpoch implements SyncSupportEpochStore {
  int? value;
  @override
  Future<int?> read() async => value;
  @override
  Future<void> write(int epoch) async => value = epoch;
}

class _MemView implements SyncViewStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String view) async => value = view;
}

/// One device of an account: its own tokens, installation id, database,
/// cursor and sync view - independent of every other [LiveDevice], even of the
/// same account. [capable] decides whether it asks for the `sync-ext.v1` view.
class LiveDevice {
  LiveDevice._(
    this.live,
    this.db,
    this.store,
    this.coordinator,
    this.cursor,
    this.view,
    this.policy,
  );

  final LiveClient live;
  final AppDatabase db;
  final CloudLocalStore store;
  final CloudSyncCoordinator coordinator;
  final SyncCursorStore cursor;
  final SyncViewStore view;
  final SyncViewPolicy policy;

  OwlSonicApiClient get client => live.client;
  OwlSonic2Api get api => OwlSonic2Api(live.client);

  /// Signs the SAME account in on a new device. [email] is the account's.
  static Future<LiveDevice> signIn(
    LiveEnv env, {
    required String email,
    required String installation,
    required bool capable,
  }) async {
    final live = env.newClient(installation: installation);
    live.email = email;
    await live.auth.login(email: email, password: LiveEnv.password);
    return _build(live, capable);
  }

  /// A brand-new account on a new device.
  static Future<LiveDevice> newAccount(
    LiveEnv env,
    String who, {
    required bool capable,
  }) async {
    final live = env.newClient(
      installation: 'live-$who-${DateTime.now().microsecondsSinceEpoch}',
    );
    await live.createAccountAndLogin(who);
    return _build(live, capable);
  }

  static Future<LiveDevice> _build(LiveClient live, bool capable) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = CloudLocalStore(db);
    final api = OwlSonic2Api(live.client);
    final caps = await api.capabilities();
    final policy = SyncViewPolicy(
      declarable: capable
          ? declarableCapabilities(supportsEvent: OwlSonicSyncParser.supports)
          : const ClientCapabilities(),
      serverTokens: () => caps.syncCapabilities,
    );
    final cursor = _MemCursor();
    final view = _MemView();
    final coordinator = CloudSyncCoordinator(
      session: live.session,
      configured: true,
      account: OwlSonicAccountRepository(live.client),
      remote: OwlSonicSyncRepository(
        live.client,
        capabilities: () => policy.capabilities,
      ),
      local: store,
      owner: _MemOwner(),
      cursorsFor: (_) => cursor,
      epochsFor: (_) => _MemEpoch(),
      viewsFor: (_) => view,
      viewPolicy: policy,
    );
    return LiveDevice._(live, db, store, coordinator, cursor, view, policy);
  }

  Future<void> sync() => coordinator.requestSync();

  Future<void> close() async {
    await coordinator.dispose();
    await db.close();
  }
}

/// Uploads a small private Cloud track (`POST /v1/tracks`) and returns its id.
/// The audio is generated by FFmpeg, unique per call so nothing collides with
/// earlier runs.
Future<String> uploadPrivateTrack(
  LiveClient client,
  Directory dir,
  String title, {
  required int frequency,
}) async {
  final path = '${dir.path}/private-$frequency.mp3';
  final ff = await Process.run('ffmpeg', [
    '-v',
    'error',
    '-y',
    '-f',
    'lavfi',
    '-i',
    'sine=frequency=${frequency + (DateTime.now().microsecondsSinceEpoch % 100000) / 100000}:duration=2',
    path,
  ]);
  if (ff.exitCode != 0) throw StateError('ffmpeg failed: ${ff.stderr}');
  final id = const Uuid().v7();
  final uploaded = await OwlSonicTrackUploadRepository(client.client).upload(
    CloudUploadRequest(
      localId: 'live-$id',
      audioPath: path,
      manifest: TrackManifest(trackId: id, title: title),
      idempotencyKey: 'live-key-$id',
    ),
  );
  return uploaded.id;
}

/// Contributes a small generated song through the Flutter ingestion worker and
/// returns the shared asset id. The audio is unique per call (a revoked asset
/// is never resurrected by the backend). Nothing is verified here: that is the
/// development operator's step ([LiveEnv.operator]).
Future<({String assetId, String ingestionId, String providerTrackId})>
contributeSharedSong(
  LiveEnv env,
  LiveClient contributor,
  Directory dir, {
  required String tag,
  required int frequency,
  int seconds = 4,
}) async {
  final api = OwlSonic2Api(contributor.client);
  final s = await api.sharing();
  if (!s.contributeSharedAudio) {
    await api.setSharing(
      contribute: true,
      consentVersion: s.currentConsentVersion,
    );
  }
  final file = '${dir.path}/shared-$tag.mp3';
  final ff = await Process.run('ffmpeg', [
    '-v',
    'error',
    '-y',
    '-f',
    'lavfi',
    '-i',
    // A fraction of a hertz makes the audio unique: the backend never takes
    // back revoked content, and live files share one backend.
    'sine=frequency=${frequency + (DateTime.now().microsecondsSinceEpoch % 100000) / 100000}:duration=$seconds',
    file,
  ]);
  if (ff.exitCode != 0) throw StateError('ffmpeg failed: ${ff.stderr}');
  final db = AppDatabase(NativeDatabase.memory());
  try {
    final store = AudioIngestionJobStore(db);
    final worker = AudioIngestionWorker(
      store: store,
      api: api,
      digests: FileDigestService(appDir: dir.path),
      scope: AccountScope()..change('contributor-$tag'),
      settings: IngestionPolicySettings.new,
      conditions: () async =>
          const DeviceConditions(network: NetworkKind.unmetered),
      cellular: CellularUsageLedger(preferences: SharedPreferencesAsync()),
      ingestionEnabled: () => true,
      pollDelay: const Duration(seconds: 1),
    );
    await db
        .into(db.trackTable)
        .insert(
          TrackTableCompanion.insert(
            id: 'track-$tag',
            title: 'Live $tag',
            sourceType: 'youtube',
            sourceUri: 'x',
            pathToFile: Value('shared-$tag.mp3'),
          ),
        );
    final providerTrackId = 'live-$tag';
    final job = await store.enqueue(
      ownerKey: 'contributor-$tag',
      trackId: 'track-$tag',
      filePath: 'shared-$tag.mp3',
      consentGiven: true,
      claimProvider: 'fixture',
      claimProviderTrackId: providerTrackId,
    );
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    AudioIngestionJob? current;
    while (DateTime.now().isBefore(deadline)) {
      await worker.runOnce();
      current = await store.get(job.id);
      if (current!.state.isTerminal) break;
      await Future<void>.delayed(const Duration(milliseconds: 700));
    }
    if (current?.state != AudioIngestionState.done) {
      throw StateError(
        'contribution did not finish: ${current?.lastErrorCode}',
      );
    }
    final session = (await api.ingestions()).items.firstWhere(
      (x) => x.claim.providerTrackId == providerTrackId,
    );
    return (
      assetId: session.assetId!,
      ingestionId: session.id,
      providerTrackId: providerTrackId,
    );
  } finally {
    await db.close();
  }
}

/// Development-operator verification of a contributed asset. [catalogTitle]
/// null leaves the link WITHOUT a catalog track (playable, but Home / Wave do
/// not offer it and Save has no trusted metadata).
Future<void> verifySharedSong(
  LiveEnv env,
  String assetId,
  String providerTrackId, {
  String? catalogTitle,
  String? extraCatalogProvider,
}) async {
  final link = await env.operator('link-id', [assetId]);
  if (catalogTitle != null) {
    await env.operator('seed-catalog', [
      providerTrackId,
      catalogTitle,
      ?extraCatalogProvider,
    ]);
  }
  await env.operator('verify-link', [link['link_id'] as String]);
}
