import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/core/utils/locale_keys.dart';
import 'package:owlsonic/layers/domain/entities/resolved_track_input.dart';
import 'package:owlsonic/layers/domain/entities/source.dart';
import 'package:owlsonic/layers/domain/entities/track_preview.dart';
import 'package:owlsonic/layers/domain/usecases/add_track_use_case.dart';
import 'package:owlsonic/layers/domain/usecases/fetch_track_preview_use_case.dart';
import 'package:owlsonic/layers/presentation/features/track/bloc/add_track/add_track_bloc.dart';
import 'package:owlsonic/layers/presentation/features/track/ui/widgets/add_track_sheet_widgets/add_track_components.dart';

import 'support/ux_harness.dart';

const _url = 'https://soundcloud.com/blonded/pink-white';

TrackPreview _preview(String title) => TrackPreview(
  id: '342393211',
  title: title,
  artist: 'blonded',
  source: SourceType.soundcloud,
  originalUrl: _url,
  urlFile: '',
);

class _PreviewLookup extends Fake implements FetchTrackPreviewUseCase {
  _PreviewLookup(this.result);

  final Future<ResolvedTrackInput> Function(String url) result;
  final requestedUrls = <String>[];

  @override
  Future<ResolvedTrackInput> call(String input) {
    requestedUrls.add(input);
    return result(input);
  }
}

class _AddTrack extends Fake implements AddTrackUseCase {
  var calls = 0;

  @override
  Future<AddTrackResult> addResolved(ResolvedTrackInput resolved) async {
    calls++;
    return const AddTrackResult(addedTracks: [], failures: []);
  }
}

void main() {
  useTestLocalization();

  test(
    'search selection rejects a SoundCloud track without a full stream',
    () async {
      final lookup = _PreviewLookup(
        (_) async => throw const UnsupportedMediaFailure('SoundCloud stream'),
      );
      final addTrack = _AddTrack();
      final bloc = AddTrackBloc(
        addTrackUseCase: addTrack,
        fetchTrackPreviewUseCase: lookup,
      );
      addTearDown(bloc.close);

      final outcome = bloc.stream.firstWhere(
        (state) => state is AddTrackError || state is AddTrackPreviewLoaded,
      );
      bloc.add(
        UseResolvedTrackInput(
          ResolvedTrackInput.single(_preview('Pink + White')),
        ),
      );
      final state = await outcome;

      expect(lookup.requestedUrls, [_url]);
      expect(state, isA<AddTrackError>());
      expect(
        (state as AddTrackError).error.localeKey,
        LocaleKeys.errorSoundcloudUnavailable,
      );
      expect(addTrack.calls, 0);
    },
  );

  test('search selection shows newly verified SoundCloud metadata', () async {
    final verified = ResolvedTrackInput.single(_preview('Verified title'));
    final lookup = _PreviewLookup((_) async => verified);
    final bloc = AddTrackBloc(
      addTrackUseCase: _AddTrack(),
      fetchTrackPreviewUseCase: lookup,
    );
    addTearDown(bloc.close);

    final loaded = bloc.stream.firstWhere(
      (state) => state is AddTrackPreviewLoaded,
    );
    bloc.add(
      UseResolvedTrackInput(ResolvedTrackInput.single(_preview('Stale title'))),
    );
    final state = await loaded as AddTrackPreviewLoaded;

    expect(lookup.requestedUrls, [_url]);
    expect(state.preview.title, 'Verified title');
  });

  testWidgets('unsupported SoundCloud track offers the original source', (
    tester,
  ) async {
    var opened = 0;
    var retried = 0;
    await pumpApp(
      tester,
      home: Scaffold(
        body: AddTrackErrorBody(
          message: 'No compatible audio stream',
          onRetry: () => retried++,
          onCancel: () {},
          onOpenSoundCloud: () => opened++,
        ),
      ),
    );

    expect(find.text('No compatible audio stream'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('open-soundcloud-track')));
    expect(opened, 1);
    expect(retried, 0);
  });
}
