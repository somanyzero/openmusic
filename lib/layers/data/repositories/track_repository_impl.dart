import 'dart:async';

import 'package:owlsonic/core/errors/failures/failure.dart';
import 'package:owlsonic/layers/data/datasources/local/track/track_local_data_source.dart';

import 'package:owlsonic/layers/domain/entities/track.dart';
import 'package:owlsonic/layers/domain/entities/track_like_level.dart';
import 'package:owlsonic/layers/domain/repositories/track_preference_repository.dart';
import 'package:owlsonic/layers/domain/repositories/track_repository.dart';
import 'package:owlsonic/layers/data/mappers/track_mapper.dart';

class TrackRepositoryImpl
    implements TrackRepository, TrackPreferenceRepository {
  final TrackLocalDataSource localDataSource;

  Future<List<Track>>? _cachedTracks;
  int _cacheGeneration = 0;
  StreamSubscription<void>? _invalidationSub;

  TrackRepositoryImpl({required this.localDataSource});

  void _ensureInvalidationAttached() {
    if (_invalidationSub != null) return;
    var first = true;
    _invalidationSub = localDataSource.watchChanges().listen((_) {
      if (first) {
        first = false;
        return;
      }
      _invalidateCache();
    }, onError: (_) => _invalidateCache());
  }

  void _invalidateCache() {
    _cacheGeneration++;
    _cachedTracks = null;
  }

  @override
  Future<List<Track>> getTracks() {
    _ensureInvalidationAttached();
    final existing = _cachedTracks;
    if (existing != null) return existing;
    final generation = _cacheGeneration;
    late final Future<List<Track>> load;
    load = () async {
      try {
        final models = await localDataSource.getTracks();
        return List<Track>.unmodifiable(models.map(TrackMapper.toEntity));
      } catch (_) {
        if (identical(_cachedTracks, load)) _cachedTracks = null;
        rethrow;
      }
    }();
    if (_cacheGeneration == generation) {
      _cachedTracks = load;
    }
    return load;
  }

  @override
  Future<List<Track>> getTracksByIds(List<String> ids) async {
    final dtos = await localDataSource.getTracksByIds(ids);
    return dtos.map(TrackMapper.toEntity).toList();
  }

  @override
  Future<Track?> getTrackById(String id) async {
    final model = await localDataSource.getTrackById(id);
    return model != null ? TrackMapper.toEntity(model) : null;
  }

  @override
  Future<List<Track>> searchTracks(
    String query, {
    required int limit,
    required int offset,
  }) async {
    final dtos = await localDataSource.searchTracks(
      query,
      limit: limit,
      offset: offset,
    );
    return dtos.map(TrackMapper.toEntity).toList();
  }

  @override
  Future<void> updateMetadata(Track track) async {
    final updated = await localDataSource.updateTrackMetadata(
      TrackMapper.toDto(track),
    );
    if (!updated) throw ConflictFailure('track metadata', track.id);
    _invalidateCache();
  }

  @override
  Future<void> setLikeLevel(String trackId, TrackLikeLevel level) async {
    await localDataSource.setTrackLikeLevel(trackId, level.value);
    _invalidateCache();
  }

  @override
  Stream<void> watchChanges() => localDataSource.watchChanges();
}
