import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_file_dialog/flutter_file_dialog.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../closures/road_closure.dart';
import '../jma/jma_api.dart';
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
import 'radar_map/map_session.dart';
import 'radar_map/radar_frame_controller.dart';
import 'radar_map/radar_legend.dart';
import 'radar_map/radar_map_view.dart';
import 'radar_map/weather_sheet.dart';
import '../net/tile_status.dart';

/// Rider-centred rain radar over a CyclOSM cycling base map, with nearby road
/// closures overlaid. One screen, plain setState. The widgets live in
/// `radar_map/`, and so does [MapSession], which owns the controllers and the
/// wiring between them. This file owns the camera, the sheets and the layout.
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

  final _mapController = MapController();

  // The clients, the controllers and the wiring between them. The screen just
  // drives the camera and reads the controllers' getters.
  late final _session = MapSession(
    vsync: this,
    onFix: _onFix,
    cacheDir: getApplicationCacheDirectory(),
    english: widget.english,
  );

  AssetMonitor get _assets => _session.assets;
  ConnectivityMonitor get _connectivity => _session.connectivity;
  TileStatusMonitor get _tileStatus => _session.tileStatus;
  ClosuresController get _closures => _session.closures;
  RadarFrameController get _radar => _session.radar;
  LocationController get _location => _session.location;

  // Greyscale base map by default, like JMA's own nowcast page, so that the
  // radar and the closures stand out. The map view applies the filter, and the
  // palette button toggles this flag.
  bool _greyscale = true;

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session.repaint.addListener(_repaint);
    _mapEvents = _mapController.mapEventStream.listen(
      (e) => _rotation.value = e.camera.rotation,
    );
    _session.start();
    // First launch only: the data-limits warning, before the map is usable.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => showFirstRunDisclaimer(context),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_mapEvents?.cancel());
    _session.repaint.removeListener(_repaint);
    _session.dispose();
    _rotation.dispose();
    _mapController.dispose();
    super.dispose();
  }

  void _repaint() {
    if (mounted) setState(() {});
  }

  /// 'inactive' alone, such as the permission dialogue or the notification
  /// shade, changes nothing.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _session.resume();
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        _session.suspend();
      case AppLifecycleState.inactive || AppLifecycleState.detached:
        break;
    }
  }

  // ------------------------------------------------------------- location

  void _onFix(LatLng fix, {required bool first}) {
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

  /// Compass tap: turn the map back to north-up. onRotationChanged then clears
  /// _rotation, which hides the compass.
  void _faceNorth() => _mapController.rotate(0);

  // ------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          RadarMapView(
            mapController: _mapController,
            closures: _closures,
            httpClient: _session.tileClient,
            storedTiles: _session.storedTiles,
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
            onTileError: (layer, tile, error, _) =>
                _session.recordTileError(layer, tile.coordinates, error),
            onRetryTiles: _session.retryTiles,
          ),
          SafeArea(
            child: Column(
              children: [
                // Rebuilds when a frame's load dot changes and as playback
                // moves. It is scoped here so that the frame ticks do not
                // repaint the whole map stack, and it ignores the base-tile
                // traffic that the debug sheet's monitor also reports.
                ListenableBuilder(
                  listenable: _session.frameStripInputs,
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
                  listenable: _session.bannerInputs,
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
                    onRetryTiles: _session.retryTiles,
                    onDismiss: _session.dismissBanner,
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
        onToggleLanguage: _session.toggleLanguage,
        onToggleGreyscale: () => setState(() => _greyscale = !_greyscale),
        onShowClosures: _showList,
        onRefresh: _session.refreshAll,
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
      tileCache: '${_session.tileClient.stats}',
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
      load: _session.forecast.fetch,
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
