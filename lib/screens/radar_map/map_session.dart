import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show TickerProvider;
import 'package:flutter_map/flutter_map.dart' show TileCoordinates;
import 'package:http/http.dart' show Client;
import 'package:http/io_client.dart';
import 'package:latlong2/latlong.dart';

import '../../closures/closure_repository.dart';
import '../../jma/jma_api.dart';
import '../../jma/jma_forecast.dart';
import '../../net/asset_monitor.dart';
import '../../net/connectivity_monitor.dart';
import '../../net/tile_disk_cache.dart';
import '../../net/tile_http_client.dart';
import '../../net/tile_status.dart';
import '../../translate/language_preference.dart';
import '../../translate/ja_en_translator.dart';
import 'closures_controller.dart';
import 'location_controller.dart';
import 'map_banners.dart';
import 'radar_frame_controller.dart';
import 'stored_tile.dart';

/// Everything behind the map screen that is not a widget: the HTTP clients,
/// the controllers, and above all what they do to each other. It says what
/// happens when the radar loads after an outage, when the app goes to the
/// background, and when the rider retries.
///
/// The screen keeps the camera, the sheets and the layout. This class has no
/// BuildContext, so the recovery paths can be tested without a screen.
class MapSession {
  /// The optional parameters stand in for the network and the platform in
  /// tests.
  MapSession({
    required TickerProvider vsync,
    required this.onFix,
    required Future<Directory> cacheDir,
    bool? english,
    Client? tileTransport,
    Client? apiTransport,
    Future<List<JmaFrame>> Function()? loadFrames,
    ClosureRepository Function(Client)? repository,
    JaEnTranslator? translator,
    LocationSource location = const GeolocatorSource(),
    Future<void> Function(bool)? saveEnglish,
    DateTime Function()? now,
  }) : _saveEnglish = saveEnglish ?? saveEnglishPreference,
       connectivity = ConnectivityMonitor(now: now),
       tileCache = TileDiskCache(cacheDir) {
    tileClient = CachingTileClient(
      MonitoredClient(tileTransport ?? tileHttpClient(), assets),
      tileCache,
    );
    storedTiles = StoredTileImages(tileCache);
    _apiClient = MonitoredClient(
      apiTransport ??
          IOClient(
            HttpClient()..connectionTimeout = const Duration(seconds: 10),
          ),
      assets,
    );
    forecast = JmaForecastApi(client: _apiClient);
    closures = ClosuresController(
      vsync: vsync,
      repository:
          repository?.call(_apiClient) ?? ClosureRepository(client: _apiClient),
      translator: translator,
      english: english,
      now: now,
    );
    radar = RadarFrameController(
      loadFrames: loadFrames ?? JmaApi(client: _apiClient).getFrames,
      // On success the monitor heals, and re-keys the tiles if there was an
      // outage. The per-tile bookkeeping then starts afresh.
      onLoaded: () {
        if (connectivity.heal()) _resetTileBookkeeping();
      },
      // A new frame set: stale failures must not pin the banner.
      onFramesReplaced: _resetTileBookkeeping,
      onReconnect: () => unawaited(closures.refresh(force: false)),
    );
    this.location = LocationController(onFix: _onFix, source: location);

    closures.addListener(_onClosuresChanged);
    repaint = Listenable.merge([closures, connectivity, this.location]);
    frameStripInputs = Listenable.merge([assets.frameStates, radar]);
    bannerInputs = Listenable.merge([tileStatus, radar]);
  }

  /// A transient closures error banner auto-hides after this.
  static const errorLinger = Duration(seconds: 8);

  /// A GPS fix arrived, and the search area has it already. [first] marks the
  /// first fix of the session. The screen moves the camera.
  final void Function(LatLng fix, {required bool first}) onFix;

  final Future<void> Function(bool) _saveEnglish;

  /// Every HTTP fetch reports its lifecycle here: the tiles, the JMA indexes
  /// and the closures feeds. The debug sheet can then show what is in flight,
  /// what failed at which zoom, and why.
  final assets = AssetMonitor();

  /// Offline heuristic, tile epoch, banner-dismissed state, cold-start grace.
  final ConnectivityMonitor connectivity;

  /// Failed-tile bookkeeping for the retry banner that counts failed tiles.
  final tileStatus = TileStatusMonitor();

  /// One shared, deadline-guarded client for every tile layer, base and radar.
  /// It is injected so that flutter_map does not close it when a layer
  /// re-keys. The deadline is what stops a stalled tile from hanging forever,
  /// see tile_http_client.dart.
  ///
  /// The disk cache wraps the monitored client, so a tile served from disk
  /// never shows as network traffic in the debug sheet. It keeps CyclOSM tiles
  /// only, see tile_disk_cache.dart. It lives in the app's cache directory,
  /// which the system may clear when storage runs low.
  final TileDiskCache tileCache;
  late final CachingTileClient tileClient;

  /// Stored tiles of nearby zooms, for base tiles that have not arrived.
  late final StoredTileImages storedTiles;

  /// Shared client for the JSON and XML feeds: JMA targetTimes and the
  /// closures sources. Each fetch has its own deadline, but a deadline only
  /// stops the wait, not the socket. The connect timeout is what actually lets
  /// go of a black-holed connection.
  late final Client _apiClient;

  /// Shares the monitored feed client, so a weather fetch shows up in the
  /// debug sheet alongside everything else. It has no state of its own. The
  /// sheet fetches when it opens, and the report dies with it.
  late final JmaForecastApi forecast;

  /// Closures, translation and the search area: the rider, the pin or the
  /// route.
  late final ClosuresController closures;

  /// Radar frames: the list and its refresh cycle, the playback, the error
  /// linger, and the fast-reconnect backoff.
  late final RadarFrameController radar;

  /// GPS permission, the position stream, and its recovery on resume.
  late final LocationController location;

  /// What the whole screen rebuilds on. The epoch and the offline state drive
  /// the map stack itself. The radar playback, the 5 Hz asset chatter and the
  /// per-tile failure counts deliberately are NOT here. Their consumers
  /// rebuild themselves.
  late final Listenable repaint;

  /// What the frame strip rebuilds on: the per-frame load states only, not the
  /// monitor itself, which also notifies for every base-tile request.
  late final Listenable frameStripInputs;

  /// What the banners rebuild on, besides the whole screen.
  late final Listenable bannerInputs;

  // Auto-dismiss timer for the transient closures error banner. Location
  // errors are persistent states, about permission or the service, so they do
  // not auto-hide.
  Timer? _closuresErrorTimer;
  String? _lastClosuresError;
  bool _disposed = false;

  void start() {
    radar.start();
    unawaited(location.start());
    // Take the tile cache back under its size limit from the last session.
    unawaited(tileCache.trim(force: true));
  }

  /// The app went to the background. Stop the GPS, the radar playback and its
  /// refresh: a hidden map is not worth the battery or the data.
  void suspend() {
    radar.suspend();
    location.suspend();
  }

  /// The app is back in front. Pick all of it up again, and retry location if
  /// it had failed.
  void resume() {
    radar.resume();
    unawaited(location.resume());
    unawaited(closures.refresh(force: false));
  }

  /// Retry every failed tile. Re-key the layers and clear the bookkeeping.
  void retryTiles() {
    _resetTileBookkeeping();
    connectivity.bumpEpoch();
  }

  /// The refresh button. It re-keys the tile layers too. That retries any
  /// tiles that errored, which flutter_map will not do by itself.
  void refreshAll() {
    retryTiles();
    unawaited(radar.load());
    unawaited(closures.refresh(force: true));
  }

  /// Tile-layer error hook. The monitor filters out the JMA 404s from
  /// rain-free tiles. Socket-level failures also drive the offline banner.
  void recordTileError(String layer, TileCoordinates tile, Object error) {
    // Tiles still in flight when the screen closes can fail afterwards.
    if (_disposed) return;
    tileStatus.recordError(layer, tile, error);
    connectivity.recordTileError(error);
  }

  /// The × on an error banner. Clear that error's source, so it stays hidden
  /// until the condition recurs. Offline keeps its recovery state, and only
  /// the banner is suppressed, so tiles still refetch when the network
  /// returns.
  void dismissBanner(MapBanner banner) {
    switch (banner) {
      case MapBanner.offline:
        connectivity.dismissOffline();
      case MapBanner.tiles:
        tileStatus.reset();
      case MapBanner.radar:
        radar.dismissError();
      case MapBanner.location:
        location.dismissError();
      case MapBanner.closures:
        closures.dismissError();
    }
  }

  void toggleLanguage() {
    closures.toggleLanguage();
    unawaited(_saveEnglish(closures.english));
  }

  void _resetTileBookkeeping() {
    tileStatus.reset();
    assets.resetRadarFrames();
  }

  void _onFix(LatLng fix) {
    if (_disposed) return;
    final first = closures.rider == null;
    closures.setRider(fix); // updates the search area + refreshes closures
    onFix(fix, first: first);
  }

  void _onClosuresChanged() {
    // Auto-hide a freshly raised closures error after a few seconds. A later
    // failed fetch raises a new one and arms this timer again.
    final err = closures.error;
    if (err != null && err != _lastClosuresError) {
      _closuresErrorTimer?.cancel();
      _closuresErrorTimer = Timer(errorLinger, closures.dismissError);
    }
    _lastClosuresError = err;
  }

  void dispose() {
    _disposed = true;
    _closuresErrorTimer?.cancel();
    closures.removeListener(_onClosuresChanged);
    location.dispose();
    radar.dispose();
    connectivity.dispose();
    tileStatus.dispose();
    closures.dispose();
    tileClient.close();
    _apiClient.close();
    assets.dispose();
  }
}
