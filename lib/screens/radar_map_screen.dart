import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_file_dialog/flutter_file_dialog.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/io_client.dart';
import 'package:latlong2/latlong.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../closures/closure_repository.dart';
import '../closures/road_closure.dart';
import '../jma/jma_api.dart';
import '../jma/jma_forecast.dart';
import '../route/gpx_route.dart';
import '../translate/weather_translation.dart';
import '../net/asset_monitor.dart';
import '../net/connectivity_monitor.dart';
import 'radar_map/closure_sheets.dart';
import 'radar_map/debug_sheet.dart';
import 'radar_map/disclaimer.dart';
import 'radar_map/closures_controller.dart';
import 'radar_map/frame_controls.dart';
import 'radar_map/location_controller.dart';
import 'radar_map/map_banners.dart';
import 'radar_map/map_compass.dart';
import 'radar_map/map_fab_stack.dart';
import 'radar_map/radar_frame_controller.dart';
import 'radar_map/radar_legend.dart';
import 'radar_map/radar_map_view.dart';
import 'radar_map/stored_tile.dart';
import 'radar_map/weather_sheet.dart';
import '../translate/language_preference.dart';
import '../net/tile_disk_cache.dart';
import '../net/tile_http_client.dart';
import '../net/tile_status.dart';

/// Rider-centred rain radar over a CyclOSM cycling base map, with nearby road
/// closures overlaid. One screen, plain setState. The widgets live in
/// `radar_map/`, and this file owns the state and the layer stack.
class RadarMapScreen extends StatefulWidget {
  const RadarMapScreen({super.key, this.english});

  /// The saved language choice, or null to follow the phone.
  final bool? english;

  @override
  State<RadarMapScreen> createState() => _RadarMapScreenState();
}

class _RadarMapScreenState extends State<RadarMapScreen>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  static const _fallbackCenter = LatLng(35.681, 139.767); // Tokyo Station
  static const _initialZoom = 10.0;
  // A transient closures error banner auto-hides after this.
  static const _errorLinger = Duration(seconds: 8);

  final _mapController = MapController();

  // Every HTTP fetch reports its lifecycle here: the tiles, the JMA indexes
  // and the closures feeds. The debug sheet can then show what is in flight,
  // what failed at which zoom, and why.
  final _assets = AssetMonitor();

  // One shared, deadline-guarded client for every tile layer, base and radar.
  // It is injected so that flutter_map does not close it when a layer re-keys.
  // This screen owns its lifecycle. The deadline is what stops a stalled tile
  // from hanging forever, see tile_http_client.dart.
  //
  // The disk cache wraps the monitored client, so a tile served from disk
  // never shows as network traffic in the debug sheet. It keeps CyclOSM tiles
  // only, see tile_disk_cache.dart. It lives in the app's cache directory,
  // which the system may clear when storage runs low.
  late final _tileCache = TileDiskCache(getApplicationCacheDirectory());
  late final _tileClient = CachingTileClient(
    MonitoredClient(tileHttpClient(), _assets),
    _tileCache,
  );
  late final _storedTiles = StoredTileImages(_tileCache);

  // Shared client for the JSON and XML feeds: JMA targetTimes and the closures
  // sources. Each fetch has its own deadline, but a deadline only stops the
  // wait, not the socket. The connect timeout is what actually lets go of a
  // black-holed connection.
  late final _apiClient = MonitoredClient(
    IOClient(HttpClient()..connectionTimeout = const Duration(seconds: 10)),
    _assets,
  );

  late final _jma = JmaApi(client: _apiClient);

  // Shares the monitored feed client, so a weather fetch shows up in the debug
  // sheet alongside everything else. It has no state of its own. The sheet
  // fetches when it opens, and the report dies with it.
  late final _forecast = JmaForecastApi(client: _apiClient);

  // Closures, translation and the search area all live in the controller. The
  // search area is the rider, the pin or the route. The screen just drives the
  // camera and reads the controller's getters.
  late final ClosuresController _closures = ClosuresController(
    vsync: this,
    repository: ClosureRepository(client: _apiClient),
    english: widget.english,
  );

  // Greyscale base map by default, like JMA's own nowcast page, so that the
  // radar and the closures stand out. The map view applies the filter, and the
  // palette button toggles this flag.
  bool _greyscale = true;

  // Offline heuristic, tile epoch, banner-dismissed state, cold-start grace.
  final _connectivity = ConnectivityMonitor();

  // Radar frames: the list and its refresh cycle, the playback, the error
  // linger, and the fast-reconnect backoff. On success the monitor heals, and
  // re-keys the tiles if there was an outage. On a frame-set swap the per-tile
  // bookkeeping resets, so that stale failures do not pin the banner.
  late final RadarFrameController _radar = RadarFrameController(
    loadFrames: _jma.getFrames,
    onLoaded: () {
      if (_connectivity.heal()) {
        _tileStatus.reset();
        _assets.resetRadarFrames();
      }
    },
    onFramesReplaced: () {
      _tileStatus.reset();
      _assets.resetRadarFrames();
    },
    onReconnect: () => unawaited(_closures.refresh(force: false)),
  );

  // GPS permission, the position stream, and its recovery on resume.
  late final LocationController _location = LocationController(onFix: _onFix);

  // Camera-follow: on by default, disengaged by a manual pan, a pin or a
  // route.
  bool _follow = true;

  // Current map bearing in degrees, where 0 is north-up. It drives the compass
  // button, which appears only when the map is turned off north. It is fed by
  // the map event stream, NOT by MapOptions.onPositionChanged. flutter_map
  // fires that only for moves, so a rotation-only change never reaches it,
  // which left the needle frozen. Such a change comes from the compass tap or
  // a clean two-finger twist. This is a ValueNotifier rather than setState, so
  // that only the compass repaints.
  final _rotation = ValueNotifier<double>(0);
  StreamSubscription<MapEvent>? _mapEvents;

  // Auto-dismiss timer for the transient closures error banner. Location
  // errors are persistent states, about permission or the service, so they do
  // not auto-hide.
  Timer? _closuresErrorTimer;
  String? _lastClosuresError;

  // Failed-tile bookkeeping for the retry banner that counts failed tiles, and
  // for the per-tile broken placeholders.
  final _tileStatus = TileStatusMonitor();

  // What the frame strip and the banners rebuild on, built once so the
  // scoped builders below keep their subscriptions across screen rebuilds.
  // The strip listens to the per-frame load states only, not to the monitor
  // itself, which also notifies for every base-tile request.
  late final _frameStripInputs = Listenable.merge([
    _assets.frameStates,
    _radar,
  ]);
  late final _bannerInputs = Listenable.merge([_tileStatus, _radar]);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Repaint on any change to the closures, the translation or the search
    // area.
    _closures.addListener(_onClosuresChanged);
    // The epoch and the offline state drive the map stack itself, so these
    // repaint the whole screen. The radar playback, the 5 Hz asset chatter
    // and the per-tile failure counts deliberately do NOT. Their consumers
    // rebuild themselves: the radar layers listen to the frame controller,
    // and the rest sit in scoped ListenableBuilders in build().
    _connectivity.addListener(_repaint);
    _location.addListener(_repaint);
    _mapEvents = _mapController.mapEventStream.listen(
      (e) => _rotation.value = e.camera.rotation,
    );
    _radar.start();
    unawaited(_location.start());
    // Take the tile cache back under its size limit from the last session.
    unawaited(_tileCache.trim(force: true));
    // First launch only: the data-limits warning, before the map is usable.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => showFirstRunDisclaimer(context),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _closuresErrorTimer?.cancel();
    unawaited(_mapEvents?.cancel());
    _location.dispose();
    _radar.dispose();
    _connectivity.dispose();
    _rotation.dispose();
    _tileStatus.dispose();
    _closures.dispose();
    _mapController.dispose();
    _tileClient.close();
    _apiClient.close();
    _assets.dispose();
    super.dispose();
  }

  void _repaint() {
    if (mounted) setState(() {});
  }

  void _onClosuresChanged() {
    if (!mounted) return;
    // Auto-hide a freshly raised closures error after a few seconds. A later
    // failed fetch raises a new one and arms this timer again.
    final err = _closures.error;
    if (err != null && err != _lastClosuresError) {
      _closuresErrorTimer?.cancel();
      _closuresErrorTimer = Timer(_errorLinger, () {
        if (mounted) _closures.dismissError();
      });
    }
    _lastClosuresError = err;
    setState(() {});
  }

  /// In the background, stop the GPS, the radar playback and its refresh: a
  /// hidden map is not worth the battery or the data. Back in front, pick all
  /// of it up again, and retry location if it had failed. 'inactive' alone,
  /// such as the permission dialogue or the notification shade, changes
  /// nothing.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _radar.resume();
        unawaited(_location.resume());
        unawaited(_closures.refresh(force: false));
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        _radar.suspend();
        _location.suspend();
      case AppLifecycleState.inactive || AppLifecycleState.detached:
        break;
    }
  }

  // ------------------------------------------------------------- location

  void _onFix(LatLng fix) {
    final first = _closures.rider == null;
    _closures.setRider(fix); // updates the search area + refreshes closures
    if (_follow || first) {
      _mapController.move(
        fix,
        first ? _initialZoom : _mapController.camera.zoom,
      );
    }
  }

  // ------------------------------------------------------------- GPX route

  /// Route button action: pick a .gpx to scout, or clear the loaded one.
  Future<void> _pickOrClearRoute() async {
    if (_closures.routeMode) {
      _closures.clearRoute();
      return;
    }
    try {
      // No extension filter. Android greys .gpx out under one, because the
      // MIME type is unregistered. copyFileToCacheDir gives a readable path
      // even for the content: URIs of cloud storage and Downloads.
      final path = await FlutterFileDialog.pickFile(
        params: const OpenFileDialogParams(copyFileToCacheDir: true),
      );
      if (path == null) return; // cancelled
      final file = File(path);
      final content = await file.readAsString();
      // The picker copied the file into the cache directory. Once it is
      // parsed, that copy is rubbish. Without this, every picked route
      // accumulates there.
      try {
        await file.delete();
      } catch (_) {}
      if (!mounted) return;
      // Parsed and thinned off the UI isolate, see loadGpx.
      final route = await loadGpx(content);
      if (!mounted) return;
      setState(() => _follow = false); // route owns the view now
      _closures.loadRoute(route.points);
      _mapController.fitCamera(
        CameraFit.coordinates(
          coordinates: route.fit,
          padding: const EdgeInsets.fromLTRB(48, 240, 48, 140),
        ),
      );
    } catch (e) {
      if (mounted) {
        _closures.reportError('GPX: $e');
      }
    }
  }

  // --------------------------------------------------------- connectivity

  /// Retry every failed tile. Re-key the layers and clear the bookkeeping.
  void _retryTiles() {
    _tileStatus.reset();
    _assets.resetRadarFrames();
    _connectivity.bumpEpoch();
  }

  /// Compass tap: turn the map back to north-up. onRotationChanged then clears
  /// _rotation, which hides the compass.
  void _faceNorth() => _mapController.rotate(0);

  /// Tile-layer error hook. The monitor filters out the JMA 404s from
  /// rain-free tiles. Socket-level failures also drive the offline banner.
  void _onTileError(
    String layer,
    TileImage tile,
    Object error,
    StackTrace? stackTrace,
  ) {
    _tileStatus.recordError(layer, tile.coordinates, error);
    _connectivity.recordTileError(error);
  }

  /// The × on an error banner. Clear that error's source, so it stays hidden
  /// until the condition recurs. Offline keeps its recovery state, and only
  /// the banner is suppressed, so tiles still refetch when the network
  /// returns.
  void _dismissBanner(MapBanner banner) {
    switch (banner) {
      case MapBanner.offline:
        _connectivity.dismissOffline();
      case MapBanner.tiles:
        _tileStatus.reset();
      case MapBanner.radar:
        _radar.dismissError();
      case MapBanner.location:
        _location.dismissError();
      case MapBanner.closures:
        _closures.dismissError();
    }
  }

  // ------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          RadarMapView(
            mapController: _mapController,
            closures: _closures,
            httpClient: _tileClient,
            storedTiles: _storedTiles,
            radar: _radar,
            tileEpoch: _connectivity.tileEpoch,
            greyscale: _greyscale,
            initialCenter: _closures.rider ?? _fallbackCenter,
            initialZoom: _initialZoom,
            onCameraGesture: () {
              // A manual pan breaks follow mode until the locate button
              // enables it again.
              if (_follow) setState(() => _follow = false);
            },
            onLongPress: (latLng) {
              _closures.dropPin(latLng);
              setState(() => _follow = false);
            },
            onShowPlace: _showPlace,
            onShowDetail: _showDetail,
            onOpenUrl: _open,
            onTileError: _onTileError,
            onRetryTiles: _retryTiles,
          ),
          SafeArea(
            child: Column(
              children: [
                // Rebuilds when a frame's load dot changes and as playback
                // moves. It is scoped here so that the frame ticks do not
                // repaint the whole map stack, and it ignores the base-tile
                // traffic that the debug sheet's monitor also reports.
                ListenableBuilder(
                  listenable: _frameStripInputs,
                  builder: (context, _) => FrameControls(
                    frames: _radar.frames,
                    frameIndex: _radar.frameIndex,
                    frameStatus: _frameStatuses(),
                    playing: _radar.playing,
                    onPlayPause: _radar.togglePlay,
                    onSeek: _radar.seek,
                  ),
                ),
                // Rebuilds per failed-tile count change and radar error,
                // scoped for the same reason as the frame strip above.
                ListenableBuilder(
                  listenable: _bannerInputs,
                  builder: (context, _) => MapBanners(
                    // Hold the connectivity banners during the cold-start
                    // grace, so that a momentary launch gap does not flash
                    // before the first retry lands. The informational
                    // banners, such as translation, still show.
                    offline:
                        _connectivity.pastStartupGrace &&
                        _connectivity.isOffline,
                    offlineDismissed: _connectivity.offlineDismissed,
                    english: _closures.english,
                    translatorStatus: _closures.translatorStatus,
                    translatorError: _closures.translatorError,
                    downloadStartedAt: _closures.downloadStartedAt,
                    translating: _closures.translating,
                    radarError: _connectivity.pastStartupGrace
                        ? _radar.radarError
                        : null,
                    locationError: _location.error,
                    closuresError: _connectivity.pastStartupGrace
                        ? _closures.error
                        : null,
                    failedTileCount: _connectivity.pastStartupGrace
                        ? _tileStatus.failedCount
                        : 0,
                    onRetryTiles: _retryTiles,
                    onDismiss: _dismissBanner,
                  ),
                ),
                ValueListenableBuilder<double>(
                  valueListenable: _rotation,
                  builder: (context, deg, _) =>
                      MapCompass(rotationDeg: deg, onFaceNorth: _faceNorth),
                ),
                const Spacer(),
                const Align(
                  alignment: Alignment.bottomLeft,
                  child: RadarLegend(),
                ),
              ],
            ),
          ),
        ],
      ),
      floatingActionButton: MapFabStack(
        routeLoaded: _closures.routeMode,
        english: _closures.english,
        greyscale: _greyscale,
        closureCount: _closures.shown.length,
        closuresLoading: _closures.loading,
        pinned: _closures.pinned,
        following: _follow,
        onShowDebug: _showDebug,
        onToggleRoute: _pickOrClearRoute,
        onToggleLanguage: () {
          _closures.toggleLanguage();
          unawaited(saveEnglishPreference(_closures.english));
        },
        onToggleGreyscale: () => setState(() => _greyscale = !_greyscale),
        onShowClosures: _showList,
        onRefresh: () {
          // Re-key the tile layers too. That retries any tiles that errored,
          // which flutter_map will not do by itself.
          _retryTiles();
          unawaited(_radar.load());
          unawaited(_closures.refresh(force: true));
        },
        onRecenter: () {
          _closures.clearPin();
          setState(() => _follow = true);
          final r = _closures.rider;
          if (r != null) _mapController.move(r, _mapController.camera.zoom);
        },
      ),
    );
  }

  /// The even level the radar layers are pinned to right now, see
  /// jmaNativeZoom. It falls back to the initial zoom before the first layout.
  int get _radarNativeZoom {
    double zoom;
    try {
      zoom = _mapController.camera.zoom;
    } catch (_) {
      zoom = _initialZoom;
    }
    return jmaNativeZoom(zoom);
  }

  /// Per-frame load dots for the frame strip, at the current native zoom.
  List<FrameLoadState> _frameStatuses() {
    final z = _radarNativeZoom;
    return [for (final f in _radar.frames) _assets.frameState(f.validtime, z)];
  }

  void _showDebug() =>
      showAssetDebugSheet(context, monitor: _assets, snapshot: _debugState);

  /// Fresh snapshot for the debug sheet, called on each of its repaints.
  DebugScreenState _debugState() {
    MapCamera? cam;
    try {
      cam = _mapController.camera;
    } catch (_) {} // map not laid out yet
    return DebugScreenState(
      cameraZoom: cam?.zoom,
      cameraCenter: cam == null
          ? null
          : '${cam.center.latitude.toStringAsFixed(3)}, '
                '${cam.center.longitude.toStringAsFixed(3)}',
      offline: _connectivity.isOffline,
      pastStartupGrace: _connectivity.pastStartupGrace,
      offlineDismissed: _connectivity.offlineDismissed,
      tileEpoch: _connectivity.tileEpoch,
      reconnectAttempt: _radar.reconnectAttempt,
      tileCache: '${_tileClient.stats}',
      failedTileCount: _tileStatus.failedCount,
      lastTileError: _tileStatus.lastError,
      frames: _radar.frames,
      frameIndex: _radar.frameIndex,
      radarNativeZoom: _radarNativeZoom,
      radarError: _radar.radarError,
      hasFix: _closures.rider != null,
      locationError: _location.error,
      closureCount: _closures.shown.length,
      closuresLoading: _closures.loading,
      closuresError: _closures.error,
      translatorStatus: _closures.translatorStatus.name,
      translating: _closures.translating,
    );
  }

  void _showList() => showClosureList(
    context,
    closures: _closures.shown,
    center: _closures.distanceCenter,
    pinned: _closures.pinned,
    routeMode: _closures.routeMode,
    loading: _closures.loading,
    radiusKm: _closures.activeRadiusKm,
    attribution: _closures.attribution,
    onSelect: (c) {
      _mapController.move(c.point, 12);
      setState(() => _follow = false);
      _showDetail(c);
    },
  );

  /// Tap on the rider dot or the scouting pin: what is available *here*.
  void _showPlace(LatLng point, {required bool pinned}) => showPlaceSheet(
    context,
    pinned: pinned,
    onWeather: () => showWeatherSheet(
      context,
      at: point,
      load: _forecast.fetch,
      onOpenSource: _open,
      // Japanese mode reads JMA verbatim, exactly like the closure list.
      translate: _closures.english
          ? (r) => translateReport(r, _closures.translator)
          : null,
    ),
    onClearPin: _closures.clearPin,
  );

  void _showDetail(RoadClosure c) => showClosureDetail(
    context,
    c,
    center: _closures.distanceCenter,
    pinned: _closures.pinned,
    onOpenSource: _open,
  );

  /// Open a source page in the browser. With no app to open it, or a
  /// platform error, say so rather than let the tap do nothing.
  Future<void> _open(Uri url) async {
    var opened = false;
    try {
      opened = await launchUrl(url, mode: LaunchMode.externalApplication);
    } catch (_) {}
    if (!opened && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not open $url')));
    }
  }
}
