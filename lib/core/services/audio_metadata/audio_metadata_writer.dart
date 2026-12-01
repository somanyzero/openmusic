import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:owlsonic/core/native/owlsonic_native_bridge.dart';
import 'package:owlsonic/core/utils/app_logger.dart';
import 'package:path/path.dart' as p;

class AudioMetadata {
  const AudioMetadata({
    required this.title,
    this.artist,
    this.album,
    this.coverPath,
  });

  final String title;
  final String? artist;
  final String? album;

  /// Local image file to embed as the front cover.
  final String? coverPath;
}

/// Writes title/artist/album and the cover into an audio file, so a copy kept
/// on the device looks right in other players and file managers (the backend
/// strips all tags from uploads).
abstract interface class AudioMetadataWriter {
  /// Returns false when the file was left as it was.
  Future<bool> write(String audioPath, AudioMetadata metadata);
}

typedef FfmpegArgumentsRunner = Future<bool> Function(List<String> arguments);

/// Native Rust (`lofty`) metadata & cover tagger with FFmpeg stream-copy
/// fallback: audio is never re-encoded.
class FfmpegAudioMetadataWriter implements AudioMetadataWriter {
  const FfmpegAudioMetadataWriter({FfmpegArgumentsRunner? runner})
    : _runner = runner;

  final FfmpegArgumentsRunner? _runner;

  /// Containers where attached cover picture embedding via MJPEG is attempted
  /// on the FFmpeg fallback path.
  static const _coverContainers = {'.mp3', '.m4a', '.mp4'};

  @override
  Future<bool> write(String audioPath, AudioMetadata metadata) async {
    final sourceFile = File(audioPath);
    if (!await sourceFile.exists()) return false;

    final extension = p.extension(audioPath).toLowerCase();
    final cover = metadata.coverPath;
    final coverExists =
        cover != null && cover.isNotEmpty && await File(cover).exists();

    if (_runner == null && OwlsonicNativeBridge.instance.isAvailable) {
      final wroteInRust = await OwlsonicNativeBridge.instance.writeAudioTags(
        audioPath: audioPath,
        title: metadata.title,
        artist: metadata.artist,
        album: metadata.album,
        coverPath: coverExists ? cover : null,
      );
      if (wroteInRust &&
          await sourceFile.exists() &&
          await sourceFile.length() > 0) {
        return true;
      }
    }

    final canTryCover = coverExists && _coverContainers.contains(extension);

    final output = File(
      p.join(
        p.dirname(audioPath),
        '${p.basenameWithoutExtension(audioPath)}.tagged.$pid.${DateTime.now().microsecondsSinceEpoch}$extension',
      ),
    );

    final metadataArgs = <String>[
      '-metadata',
      'title=${metadata.title}',
      if (metadata.artist case final artist? when artist.isNotEmpty) ...[
        '-metadata',
        'artist=$artist',
      ],
      if (metadata.album case final album? when album.isNotEmpty) ...[
        '-metadata',
        'album=$album',
      ],
    ];

    try {
      if (canTryCover) {
        final withCoverArgs = <String>[
          '-y',
          '-i',
          audioPath,
          '-i',
          cover,
          '-map',
          '0:a',
          '-map',
          '1:v:0',
          '-c:a',
          'copy',
          '-c:v',
          'mjpeg',
          '-frames:v',
          '1',
          '-disposition:v:0',
          'attached_pic',
          if (extension == '.mp3') ...['-id3v2_version', '3'],
          ...metadataArgs,
          output.path,
        ];
        final taggedWithCover = await _runAndValidate(withCoverArgs, output);
        if (taggedWithCover) {
          await output.rename(audioPath);
          return true;
        }
        await _deleteQuietly(output);
      }

      final textOnlyArgs = <String>[
        '-y',
        '-i',
        audioPath,
        '-map',
        '0:a',
        '-c:a',
        'copy',
        if (extension == '.mp3') ...['-id3v2_version', '3'],
        ...metadataArgs,
        output.path,
      ];
      final taggedTextOnly = await _runAndValidate(textOnlyArgs, output);
      if (!taggedTextOnly) return false;

      await output.rename(audioPath);
      return true;
    } catch (error, stackTrace) {
      // Missing plugin (e.g. Linux) or I/O failure: the untagged file stays.
      await AppLogger.warning(
        'Could not write audio metadata.',
        operation: 'owlsonic.audio_metadata',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    } finally {
      await _deleteQuietly(output);
    }
  }

  Future<bool> _runAndValidate(List<String> arguments, File output) async {
    try {
      final runner = _runner;
      final bool succeeded;
      if (runner != null) {
        succeeded = await runner(arguments);
      } else {
        final session = await FFmpegKit.executeWithArguments(arguments);
        final code = await session.getReturnCode();
        succeeded = ReturnCode.isSuccess(code);
      }
      if (!succeeded || !await output.exists()) return false;
      return await output.length() > 0;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
