import 'dart:async';

import 'package:dio/dio.dart';
import 'package:owlsonic/core/errors/failures/failure_platform_stub.dart'
    if (dart.library.io) 'package:owlsonic/core/errors/failures/failure_platform_io.dart';
import 'package:owlsonic/core/errors/failures/platform_failure_kind.dart';
import 'package:owlsonic/core/utils/locale_keys.dart';
import 'package:sqlite3/common.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

sealed class Failure implements Exception {
  const Failure();

  static Failure fromException(Object error) => failureFromException(error);
}

class NetworkFailure extends Failure {
  const NetworkFailure();
}

class FileNotFoundFailure extends Failure {
  const FileNotFoundFailure();
}

class PermissionFailure extends Failure {
  const PermissionFailure();
}

class StorageFailure extends Failure {
  const StorageFailure();
}

class TrackNotReadyFailure extends Failure {
  const TrackNotReadyFailure();
}

class YouTubeFailure extends Failure {
  const YouTubeFailure({this.botCheck = false});

  /// YouTube answered "Sign in to confirm you're not a bot": the network
  /// (usually a VPN or a data-center IP) is blocked, not the video.
  final bool botCheck;

  @override
  String toString() => botCheck
      ? 'YouTubeFailure: YouTube asked to confirm this network is not a bot'
      : 'YouTubeFailure';
}

class ParseFailure extends Failure {
  const ParseFailure();
}

class DbFailure extends Failure {
  const DbFailure();
}

class NotFoundFailure extends Failure {
  const NotFoundFailure(this.resource, [this.id]);

  final String resource;
  final Object? id;
}

class ConflictFailure extends Failure {
  const ConflictFailure(this.resource, [this.id]);

  final String resource;
  final Object? id;
}

class UnsupportedSourceFailure extends Failure {
  const UnsupportedSourceFailure(this.input);

  final String input;
}

class UnsupportedMediaFailure extends Failure {
  const UnsupportedMediaFailure(this.details);

  final String details;
}

class RemoteServiceFailure extends Failure {
  const RemoteServiceFailure(this.service, {this.statusCode});

  final String service;
  final int? statusCode;
}

class RemoteAccessFailure extends Failure {
  const RemoteAccessFailure();
}

class RateLimitFailure extends Failure {
  const RateLimitFailure({this.retryAfter});

  final Duration? retryAfter;
}

class EmptyResultFailure extends Failure {
  const EmptyResultFailure(this.operation);

  final String operation;
}

class ValidationFailure extends Failure {
  const ValidationFailure(this.field);

  final String field;
}

/// `POST /v1/tracks` rejected or could not complete. [kind] is the client
/// category derived from the backend `error.code`, which is kept verbatim.
class CloudUploadFailure extends Failure {
  const CloudUploadFailure(
    this.kind, {
    this.code,
    this.message,
    this.requestId,
  });

  final String kind;
  final String? code;
  final String? message;
  final String? requestId;
}

class UnknownFailure extends Failure {
  const UnknownFailure(this.cause);
  final Object cause;
}

bool isYouTubeBotCheckMessage(String message) => message.contains('not a bot');

Failure failureFromException(Object e) {
  if (e is Failure) return e;
  if (e is TimeoutException) return const NetworkFailure();
  if (e is DioException) return _failureFromDio(e);
  if (e is YoutubeExplodeException) {
    return YouTubeFailure(botCheck: isYouTubeBotCheckMessage('$e'));
  }
  if (e is SqliteException) return const DbFailure();
  if (e is FormatException) return const ParseFailure();
  switch (platformFailureKind(e)) {
    case PlatformFailureKind.network:
      return const NetworkFailure();
    case PlatformFailureKind.fileNotFound:
      return const FileNotFoundFailure();
    case PlatformFailureKind.permission:
      return const PermissionFailure();
    case PlatformFailureKind.storage:
      return const StorageFailure();
    case null:
      break;
  }
  return UnknownFailure(e);
}

Failure _failureFromDio(DioException e) {
  switch (e.type) {
    case DioExceptionType.connectionTimeout:
    case DioExceptionType.sendTimeout:
    case DioExceptionType.receiveTimeout:
    case DioExceptionType.connectionError:
    case DioExceptionType.badCertificate:
      return const NetworkFailure();
    case DioExceptionType.badResponse:
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) return const RemoteAccessFailure();
      if (code == 404) return const NotFoundFailure('remote resource');
      if (code == 408) return const NetworkFailure();
      if (code == 429) {
        final seconds = int.tryParse(
          e.response?.headers.value('retry-after') ?? '',
        );
        return RateLimitFailure(
          retryAfter: seconds == null ? null : Duration(seconds: seconds),
        );
      }
      if (code != null && code >= 500) {
        return RemoteServiceFailure('remote', statusCode: code);
      }
      return RemoteServiceFailure('remote', statusCode: code);
    case DioExceptionType.cancel:
    case DioExceptionType.unknown:
      final inner = e.error;
      if (inner != null && inner is! DioException) {
        final mapped = failureFromException(inner);
        if (mapped is! UnknownFailure) return mapped;
      }
      return UnknownFailure(e);
  }
}

extension FailureLocaleKey on Failure {
  String toLocaleKey() => switch (this) {
    NetworkFailure() => LocaleKeys.errorNoInternet,
    FileNotFoundFailure() => LocaleKeys.errorFileNotFound,
    PermissionFailure() => LocaleKeys.errorPermission,
    StorageFailure() => LocaleKeys.errorStorage,
    TrackNotReadyFailure() => LocaleKeys.snackDownloading,
    YouTubeFailure(:final botCheck) =>
      botCheck ? LocaleKeys.errorYoutubeBotCheck : LocaleKeys.errorYoutube,
    ParseFailure() => LocaleKeys.errorUnreadable,
    DbFailure() => LocaleKeys.snackErrorGeneric,
    NotFoundFailure() => LocaleKeys.errorNotFound,
    ConflictFailure() => LocaleKeys.snackErrorGeneric,
    UnsupportedSourceFailure() => LocaleKeys.errorUnsupportedLink,
    UnsupportedMediaFailure(:final details)
        when details.startsWith('SoundCloud') =>
      LocaleKeys.errorSoundcloudUnavailable,
    UnsupportedMediaFailure() => LocaleKeys.errorUnsupportedMedia,
    RemoteServiceFailure() => LocaleKeys.errorProvider,
    RemoteAccessFailure() => LocaleKeys.errorRemoteAccess,
    RateLimitFailure() => LocaleKeys.errorRateLimited,
    EmptyResultFailure() => LocaleKeys.errorNoTracks,
    ValidationFailure(:final field) =>
      field.startsWith('cloud.') ? field : LocaleKeys.errorInvalidInput,
    CloudUploadFailure(:final kind) => 'cloud.upload.$kind',
    UnknownFailure() => LocaleKeys.errorUnknown,
  };
}
