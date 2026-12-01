import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:owlsonic/core/config/owlsonic_api_config.dart';
import 'package:owlsonic/core/network/owlsonic/auth_session.dart';
import 'package:owlsonic/core/network/owlsonic/auth_token_store.dart';
import 'package:owlsonic/core/network/owlsonic/owlsonic_api_exception.dart';
import 'package:owlsonic/core/utils/app_logger.dart';

typedef JsonMap = Map<String, dynamic>;

/// The only HTTP entry point to the OwlSonic backend.
///
/// - attaches `Authorization: Bearer` for authenticated calls;
/// - on 401 performs one shared refresh and retries the request once;
/// - retries idempotent calls (`GET` / `HEAD` / `Idempotency-Key`, excluding
///   fast-fail `/v1/playback/`) on transient transport / 502-504 blips;
/// - converts every failure into [OwlSonicApiException];
/// - logs one line per call (method, path, status, duration, request id and,
///   on failure, the underlying transport error), never bodies, query values,
///   tokens or signed URLs.
class OwlSonicApiClient {
  OwlSonicApiClient({
    required OwlSonicApiConfig config,
    required AuthSession session,
    Dio? dio,
    DateTime Function()? now,
    int? maxTransientRetries,
    Future<void> Function(Duration delay)? sleep,
  }) : _config = config,
       _session = session,
       _now = now ?? (() => DateTime.now().toUtc()),
       _maxTransientRetries = maxTransientRetries ?? config.maxTransientRetries,
       _sleep = sleep ?? Future<void>.delayed,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: config.connectTimeout,
               receiveTimeout: config.requestTimeout,
               sendTimeout: config.requestTimeout,
               responseType: ResponseType.json,
             ),
           ) {
    if (dio == null && _dio.transformer is BackgroundTransformer) {
      (_dio.transformer as BackgroundTransformer).jsonDecodeCallback =
          _decodeJsonOffMainIsolate;
    }
    if (config.isConfigured) _dio.options.baseUrl = config.baseUrl;
    _session.bindRefresher(_refresh);
  }

  static FutureOr<dynamic> _decodeJsonOffMainIsolate(String text) {
    if (text.length > 32768) {
      return Isolate.run(() => jsonDecode(text));
    }
    return jsonDecode(text);
  }

  final OwlSonicApiConfig _config;
  final AuthSession _session;
  final DateTime Function() _now;
  final int _maxTransientRetries;
  final Future<void> Function(Duration delay) _sleep;
  final Dio _dio;
  final math.Random _rng = math.Random();

  bool get isConfigured => _config.isConfigured;
  AuthSession get session => _session;

  Future<JsonMap> getJson(
    String path, {
    Map<String, Object?>? query,
    Map<String, String> headers = const {},
    CancelToken? cancelToken,
  }) async => _asMap(
    await _send(
      'GET',
      path,
      query: query,
      headers: headers,
      cancelToken: cancelToken,
    ),
  );

  Future<JsonMap> postJson(
    String path, {
    Object? body,
    bool authenticated = true,
    Map<String, String> headers = const {},
    CancelToken? cancelToken,
  }) async => _asMap(
    await _send(
      'POST',
      path,
      body: body,
      headers: headers,
      authenticated: authenticated,
      cancelToken: cancelToken,
    ),
  );

  Future<JsonMap> patchJson(
    String path, {
    required Object body,
    Map<String, String> headers = const {},
  }) async => _asMap(await _send('PATCH', path, body: body, headers: headers));

  Future<JsonMap> putJson(
    String path, {
    required Object body,
    Map<String, String> headers = const {},
  }) async => _asMap(await _send('PUT', path, body: body, headers: headers));

  /// For endpoints answering 204 / 202 where the body is optional.
  Future<Object?> send(
    String method,
    String path, {
    Object? body,
    Map<String, String> headers = const {},
    bool authenticated = true,
  }) => _send(
    method,
    path,
    body: body,
    headers: headers,
    authenticated: authenticated,
  );

  /// Raw `application/octet-stream` upload. [openStream] is called per attempt
  /// (a 401 retry needs a fresh stream) and must yield exactly [length] bytes;
  /// `Content-Length` is set from it, never chunked.
  Future<JsonMap> putOctetStream(
    String path, {
    required Stream<List<int>> Function() openStream,
    required int length,
    Map<String, String> headers = const {},
    ProgressCallback? onSendProgress,
    CancelToken? cancelToken,
    Duration? timeout,
  }) async => _asMap(
    await _send(
      'PUT',
      path,
      bodyBuilder: () async => openStream(),
      headers: {
        ...headers,
        'Content-Type': 'application/octet-stream',
        'Content-Length': '$length',
      },
      onSendProgress: onSendProgress,
      cancelToken: cancelToken,
      timeout: timeout ?? _config.uploadTimeout,
    ),
  );

  /// Multipart upload. [buildForm] is invoked per attempt because a FormData
  /// stream cannot be replayed after a 401 retry.
  Future<JsonMap> postMultipart(
    String path, {
    required Future<FormData> Function() buildForm,
    Map<String, String> headers = const {},
    ProgressCallback? onSendProgress,
    CancelToken? cancelToken,
  }) async => _asMap(
    await _send(
      'POST',
      path,
      formBuilder: buildForm,
      headers: headers,
      onSendProgress: onSendProgress,
      cancelToken: cancelToken,
      timeout: _config.uploadTimeout,
    ),
  );

  bool _canAutoRetry(
    String method,
    String path,
    Map<String, String> headers,
    OwlSonicApiException error,
  ) {
    if (_maxTransientRetries <= 0 || path.startsWith('/v1/playback/')) {
      return false;
    }
    final upper = method.toUpperCase();
    final safeOrIdempotent =
        upper == 'GET' ||
        upper == 'HEAD' ||
        headers.keys.any((k) => k.toLowerCase() == 'idempotency-key');
    if (!safeOrIdempotent) return false;
    if (error.isNetwork && error.retryable) return true;
    final sc = error.statusCode;
    return error.retryAfter == null && (sc == 502 || sc == 503 || sc == 504);
  }

  Duration _backoffDelay(int retryIndex) {
    final baseMs = retryIndex <= 0 ? 350 : 1000 * (1 << (retryIndex - 1));
    final cappedMs = math.min(baseMs, 3000);
    final jitterMs = (_rng.nextDouble() * 180).round();
    return Duration(milliseconds: cappedMs + jitterMs);
  }

  Future<Object?> _send(
    String method,
    String path, {
    Map<String, Object?>? query,
    Object? body,
    Future<FormData> Function()? formBuilder,
    Future<Object?> Function()? bodyBuilder,
    Map<String, String> headers = const {},
    bool authenticated = true,
    ProgressCallback? onSendProgress,
    CancelToken? cancelToken,
    Duration? timeout,
  }) async {
    if (!_config.isConfigured) throw OwlSonicApiException.notConfigured;

    void ensureNotCancelled() {
      if (cancelToken?.isCancelled ?? false) {
        throw const OwlSonicApiException(
          kind: OwlSonicApiErrorKind.cancelled,
          code: 'cancelled',
          message: 'Request cancelled',
          retryable: false,
        );
      }
    }

    ensureNotCancelled();

    var attempt = 0;
    Future<Object?> performOnce(String? token) async {
      ensureNotCancelled();
      final stopwatch = Stopwatch()..start();
      final tag = '$method $path#${++attempt}';
      try {
        final response = await _dio.request<Object?>(
          path,
          data: formBuilder != null
              ? await formBuilder()
              : bodyBuilder != null
              ? await bodyBuilder()
              : body,
          queryParameters: query == null
              ? null
              : {
                  for (final entry in query.entries)
                    if (entry.value != null) entry.key: entry.value,
                },
          cancelToken: cancelToken,
          onSendProgress: onSendProgress,
          options: Options(
            method: method,
            sendTimeout: timeout,
            receiveTimeout: timeout,
            headers: {
              ...headers,
              'Accept': 'application/json',
              if (token != null) 'Authorization': 'Bearer $token',
            },
          ),
        );
        _logCall(
          tag,
          stopwatch,
          status: response.statusCode,
          requestId: response.headers.value('x-request-id'),
        );
        return response.data;
      } on DioException catch (error) {
        final failure = OwlSonicApiException.fromDio(error);
        _logCall(
          tag,
          stopwatch,
          status: error.response?.statusCode,
          requestId:
              failure.requestId ??
              error.response?.headers.value('x-request-id'),
          error: error,
          failure: failure,
        );
        throw failure;
      }
    }

    Future<Object?> perform(
      String? token, {
      void Function()? checkSession,
    }) async {
      var retries = 0;
      while (true) {
        checkSession?.call();
        ensureNotCancelled();
        try {
          return await performOnce(token);
        } on OwlSonicApiException catch (error) {
          if (retries >= _maxTransientRetries ||
              !_canAutoRetry(method, path, headers, error)) {
            rethrow;
          }
          await _sleep(_backoffDelay(retries));
          retries++;
        }
      }
    }

    if (!authenticated) return perform(null);

    // The session this request belongs to: the one a background job was bound
    // to, else the current one. Its token, retry and result never cross into
    // another session (sign-out, or account B signing in after A).
    final epoch = _session.boundEpoch ?? _session.epoch;
    void ensureSameSession() {
      if (_session.epoch != epoch) throw OwlSonicApiException.sessionChanged;
    }

    ensureSameSession();
    final token = await _session.accessToken();
    if (token == null) throw OwlSonicApiException.signedOut;
    ensureSameSession();
    ensureNotCancelled();
    try {
      final result = await perform(token, checkSession: ensureSameSession);
      ensureSameSession();
      return result;
    } on OwlSonicApiException catch (error) {
      if (error.statusCode != 401) rethrow;
      ensureSameSession();
      ensureNotCancelled();
      final next = await _session.refreshAfterUnauthorized(token, epoch: epoch);
      if (next == null) throw OwlSonicApiException.signedOut;
      ensureSameSession();
      ensureNotCancelled();
      // Exactly one 401 refresh retry; transient transport blips still apply.
      final result = await perform(next, checkSession: ensureSameSession);
      ensureSameSession();
      return result;
    }
  }

  /// `fromDio` folds DNS, TLS, reset and timeout failures into one network
  /// error; this keeps the real cause (Dio type and the underlying exception,
  /// e.g. `HandshakeException`, `SocketException`) for diagnosis.
  void _logCall(
    String tag,
    Stopwatch stopwatch, {
    int? status,
    String? requestId,
    DioException? error,
    OwlSonicApiException? failure,
  }) {
    final ms = stopwatch.elapsedMilliseconds;
    final id = requestId == null ? '' : ' request_id=$requestId';
    if (error == null) {
      AppLogger.info(
        '[OwlSonicApi] $tag -> $status in ${ms}ms$id',
        operation: 'owlsonic.api',
      );
      return;
    }
    final cause = error.error;
    final causeText = cause == null
        ? ''
        : ' cause=${cause.runtimeType}: ${_trim('$cause')}';
    AppLogger.warning(
      '[OwlSonicApi] $tag FAILED in ${ms}ms status=$status$id '
      'dio=${error.type.name} code=${failure?.code} '
      'retryable=${failure?.retryable}$causeText',
      operation: 'owlsonic.api',
    );
  }

  static String _trim(String value) {
    final line = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    return line.length > 240 ? '${line.substring(0, 240)}…' : line;
  }

  Future<AuthTokens> _refresh(String refreshToken) async {
    final receivedAt = _now();
    final json = await postJson(
      '/v1/auth/refresh',
      body: {'refresh_token': refreshToken},
      authenticated: false,
    );
    return parseCredentials(json, receivedAt: receivedAt);
  }

  static AuthTokens parseCredentials(
    JsonMap json, {
    required DateTime receivedAt,
  }) {
    try {
      return AuthTokens.fromCredentials(json, receivedAt: receivedAt);
    } on FormatException {
      throw invalidResponse('CredentialsResponse');
    }
  }

  static OwlSonicApiException invalidResponse(String schema) =>
      OwlSonicApiException(
        kind: OwlSonicApiErrorKind.invalidResponse,
        code: 'invalid_response',
        message: 'Unexpected $schema from the OwlSonic server',
        retryable: false,
      );

  static JsonMap _asMap(Object? data) {
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    throw invalidResponse('response body');
  }
}
