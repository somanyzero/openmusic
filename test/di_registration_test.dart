import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owlsonic/core/di/di.dart';
import 'package:owlsonic/layers/data/database/app_database.dart';
import 'package:owlsonic/layers/domain/repositories/mood_map_repository.dart';
import 'package:owlsonic/layers/domain/repositories/owlsonic2_ports.dart';
import 'package:owlsonic/layers/domain/repositories/track_emotion_repository.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_to_playlist_use_case.dart';
import 'package:owlsonic/layers/presentation/features/mood_map/bloc/mood_map/mood_map_cubit.dart';
import 'package:owlsonic/layers/presentation/shared/blocs/music_analysis_status/music_analysis_status_cubit.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  late Directory scratch;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    scratch = Directory.systemTemp.createTempSync('owlsonic_di_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => scratch.path);
  });

  tearDown(() async {
    await getIt.reset();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, null);
    try {
      scratch.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('Music Analysis and domain port graph resolves from GetIt', () async {
    await getIt.reset();
    final db = AppDatabase(NativeDatabase.memory());

    await configureDependencies(appDir: scratch.path, database: db);

    expect(getIt<TrackEmotionRepository>(), isNotNull);
    expect(getIt<MoodMapRepository>(), isNotNull);
    expect(getIt<ExternalLibraryPort>(), isNotNull);
    expect(getIt<MixedPlaylistPort>(), isNotNull);
    expect(getIt<OwlSonic2ClientPort>(), isNotNull);
    expect(getIt<AddTrackToPlaylistUseCase>(), isNotNull);
    final moodMap = getIt<MoodMapCubit>();
    expect(moodMap, isA<MoodMapCubit>());
    await moodMap.close();
    final status = getIt<MusicAnalysisStatusCubit>();
    expect(status, isA<MusicAnalysisStatusCubit>());
    await status.close();
  });
}
