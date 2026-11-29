import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart';
import 'package:latlong2/latlong.dart';

import '../../jma/jma_api.dart';
import '../../map/japan_outline.g.dart';
import '../../closures/road_closure.dart';
import '../../net/rekey_safe_tile_provider.dart';
import 'closure_presentation.dart';
import 'closures_controller.dart';
import 'disclaimer.dart';
import 'radar_frame_controller.dart';
import 'stored_tile.dart';
import 'tile_pulse.dart';

/// The full map: prefecture skeleton, base tiles, stacked radar frames, the
/// search overlay (a route track, or a ring and its pulse), closure geometry
/// and markers, the rider and pin markers, and the attribution. It reads the
/// [ClosuresController] for the search area and the closures. The screen owns
/// the camera and the wiring.
///
/// The screen rebuilds this on every closures, translation or connectivity
/// change, so the state keeps the layers whose inputs did not change and hands
/// flutter_map the identical widgets again. See [_RadarMapViewState].
class RadarMapView extends StatefulWidget {
  final MapController mapController;
  final ClosuresController closures;

  /// Shared, deadline-guarded client for every tile layer, owned by the
  /// screen (see tile_http_client.dart).
  final Client httpClient;

  /// Stored CyclOSM tiles that stand in for a tile that has not arrived.
  /// Japanese mode only: Esri tiles are never stored.
  final StoredTileImages? storedTiles;

  /// The radar frames and the playback position. Only the radar layers
  /// listen to it. Playback moves the frame every 750 ms, and rebuilding the
  /// whole map for that repainted every marker and polyline with it.
  final RadarFrameController radar;

  final int tileEpoch;
  final bool greyscale;

  final LatLng initialCenter;
  final double initialZoom;

  /// A gesture pan happened, so the screen breaks camera-follow. (Rotation is
  /// NOT reported from here. MapOptions.onPositionChanged does not fire for
  /// rotation-only changes, so the screen watches the map event stream.)
  final VoidCallback onCameraGesture;
  final void Function(LatLng) onLongPress;

  /// A tap on the rider dot or the scouting pin. The screen then offers the
  /// weather there, and for the pin it also offers to clear the pin.
  final void Function(LatLng point, {required bool pinned}) onShowPlace;

  final void Function(RoadClosure) onShowDetail;
  final void Function(Uri) onOpenUrl;

  /// Tile failure hook, labelled 'base' or 'radar' so that the expected radar
  /// 404s can be told apart from real failures.
  final void Function(String layer, TileImage, Object, StackTrace?) onTileError;

  /// Retry everything (the screen bumps the tile epoch). Wired to taps on
  /// the broken-tile placeholders.
  final VoidCallback onRetryTiles;

  const RadarMapView({
    super.key,
    required this.mapController,
    required this.closures,
    required this.httpClient,
    this.storedTiles,
    required this.radar,
    required this.tileEpoch,
    required this.greyscale,
    required this.initialCenter,
    required this.initialZoom,
    required this.onCameraGesture,
    required this.onLongPress,
    required this.onShowPlace,
    required this.onShowDetail,
    required this.onOpenUrl,
    required this.onTileError,
    required this.onRetryTiles,
  });

  static const _userAgent = 'com.hebberd.rindo';

  /// How long the camera must hold still before the tiles react to it. A
  /// gesture emits camera events every frame, and reacting to each one fetches
  /// tiles for camera states that are gone a frame later. On a marginal mobile
  /// link that mid-gesture burst is what floods the connection, see
  /// tile_http_client.dart. Debouncing fetches once, for the camera the user
  /// actually settles on. GPS follow-mode moves are discrete, about one a
  /// second, which is well over this delay, so riding along still loads
  /// promptly.
  static const _settleDelay = Duration(milliseconds: 250);

  /// How long a tile may load before a stored one stands in for it. In a dead
  /// zone a request can hang for many seconds before it fails.
  static const _storedTileDelay = Duration(seconds: 2);

  static const _cyclosmUrl =
      'https://{s}.tile-cyclosm.openstreetmap.fr/cyclosm/{z}/{x}/{y}.png';
  // English-labelled world base map from Esri. Note the {y}/{x} order.
  static const _esriUrl =
      'https://server.arcgisonline.com/ArcGIS/rest/services/'
      'World_Street_Map/MapServer/tile/{z}/{y}/{x}';

  static const _greyscale = ColorFilter.matrix(<double>[
    0.2126, 0.7152, 0.0722, 0, 0, //
    0.2126, 0.7152, 0.0722, 0, 0, //
    0.2126, 0.7152, 0.0722, 0, 0, //
    0, 0, 0, 1, 0,
  ]);

  // One widget for the life of the app, because the prefecture rings never
  // change. It must be the same *instance* on every build, not just equal
  // polylines. flutter_map's polyline layer clears its projection and
  // simplification caches in every didUpdateWidget, so a fresh PolylineLayer
  // per screen rebuild re-projected all ~30,000 outline points, about once a
  // second while riding. Flutter skips the update for an identical widget, so
  // the caches survive.
  static final _outlineLayer = PolylineLayer(
    polylines: [
      for (final ring in japanOutline)
        Polyline(
          points: ring,
          color: Colors.blueGrey.withValues(alpha: 0.55),
          strokeWidth: 1,
        ),
    ],
  );

  // Explicit provider for every tile layer. This controls the client and,
  // crucially, disables flutter_map 8's process-wide built-in cache singleton.
  // That singleton is the one piece of the base-tile path that a tile-epoch
  // re-key cannot reset, so a bad state in it survives every in-app retry and
  // clears only on a full restart. Live radar does not need cross-session tile
  // caching anyway. It is cheap to build on every rebuild, because the client
  // is injected: no client is created, and layer disposal does not close it.
  //
  // RekeySafeTileProvider handles the *other* process-wide cache in the tile
  // path, Flutter's own image cache, where a re-key would otherwise leave
  // every in-flight tile permanently blank. See that file.
  TileProvider _tileProvider() => RekeySafeTileProvider(
    httpClient: httpClient,
    cachingProvider: const DisabledMapCachingProvider(),
  );

  @override
  State<RadarMapView> createState() => _RadarMapViewState();
}

/// Builds the map and keeps the layers that are expensive to update.
///
/// A rebuild of the screen used to rebuild every layer. For the polyline
/// layers that meant re-projecting every point, see [RadarMapView._outlineLayer], and for the closures it meant a new marker widget per closure. The
/// layers that depend only on the closures list are therefore rebuilt only
/// when that list changes, and the rider's own layers listen to
/// [ClosuresController.riderPosition], so a GPS fix moves the dot without
/// rebuilding anything else.
class _RadarMapViewState extends State<RadarMapView> {
  // Closure lines and markers, and the list they were built from. The list is
  // replaced, never mutated, when a fetch or a translation lands, so an
  // identity check is enough.
  List<RoadClosure>? _shownFor;
  Widget? _closureLines;
  Widget? _closureMarkers;

  // The colours also depend on the time: a scheduled closure changes colour
  // when its window opens. That moment is the earliest future validFrom in
  // the list. The layers are rebuilt once it has passed, and a timer makes
  // sure a build happens then, because the screen may not rebuild by itself.
  DateTime? _nextFlip;
  Timer? _flipTimer;

  // The GPX track layer, for the same reason: thousands of points that would
  // otherwise be re-projected on every rebuild.
  List<LatLng>? _routeFor;
  Widget? _routeLayer;

  @override
  void dispose() {
    _flipTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FlutterMap(
      mapController: widget.mapController,
      options: MapOptions(
        initialCenter: widget.initialCenter,
        initialZoom: widget.initialZoom,
        minZoom: 5,
        maxZoom: 17,
        onPositionChanged: (camera, hasGesture) {
          if (hasGesture) widget.onCameraGesture();
        },
        // Long-press drops a scouting pin. Closures then load around the pin
        // instead of around the GPS fix. Tap the pin or the locate button to
        // go back.
        onLongPress: (_, latLng) => widget.onLongPress(latLng),
      ),
      children: [
        ..._baseAndRadar(),
        ..._searchOverlay(),
        ..._closureLayers(),
        _attribution(context),
      ],
    );
  }

  /// Base-map tile chrome: a pulse while the image is on its way, and a
  /// visible, tappable 'broken tile' placeholder when it failed. A blank spot
  /// is then diagnosable, as loading or as failed, and recoverable in place.
  ///
  /// The greyscale is drawn with the tile's own image paint, see [_greyTile].
  /// Nothing here may add a compositing layer. Each layer is an offscreen
  /// texture at the tile's full on-screen resolution, and a rotated or
  /// zoomed-out map shows dozens of tiles. On Impeller's Vulkan backend that
  /// ran the PowerVR GPU in the Pixel 10 out of image memory
  /// (VK_ERROR_COMPRESSION_EXHAUSTED_EXT), and Impeller aborts the app when an
  /// offscreen texture cannot be allocated. The old per-tile ColorFiltered,
  /// and a FadeTransition for the loading pulse, were exactly such layers.
  Widget _pulsingTile(BuildContext context, Widget tile, TileImage image) {
    final failed = image.loadError;
    final t = widget.greyscale ? _greyTile(image) : tile;
    if (!failed && image.loadFinishedAt != null) return t;
    // A stored tile of another zoom, if there is one, rather than a blank. A
    // failed tile still counts as failed and is still retried by a tap, so
    // the warning and the recovery are the same either way.
    final storedTiles = widget.closures.english ? null : widget.storedTiles;
    final stored = storedTiles == null
        ? null
        : StoredTile(
            key: const ValueKey('stored'),
            images: storedTiles,
            at: image.coordinates,
            delay: failed ? Duration.zero : RadarMapView._storedTileDelay,
            filter: widget.greyscale ? RadarMapView._greyscale : null,
          );
    return GestureDetector(
      onTap: failed ? widget.onRetryTiles : null,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (failed) _brokenTile else const TilePulse(),
          ?stored,
          if (!failed) t,
        ],
      ),
    );
  }

  static final _brokenTile = Container(
    decoration: BoxDecoration(
      color: Colors.blueGrey.withValues(alpha: 0.10),
      border: Border.all(
        color: Colors.blueGrey.withValues(alpha: 0.25),
        width: 0.5,
      ),
    ),
    child: Center(
      child: Icon(
        Icons.refresh,
        size: 22,
        color: Colors.blueGrey.withValues(alpha: 0.55),
      ),
    ),
  );

  /// The tile as flutter_map draws it, with its fade-in, but in greyscale.
  ///
  /// The colour matrix goes on the image paint itself. Impeller applies a
  /// matrix filter on an image draw in the shader, with no offscreen texture.
  /// A ColorFiltered around the tile needed a layer each, and so did a
  /// BlendMode.saturation tint, which is an 'advanced' blend that Impeller
  /// renders through a texture.
  static Widget _greyTile(TileImage image) => CustomPaint(
    size: Size.infinite,
    painter: _FilteredImagePainter(
      image: image.imageInfo?.image,
      opacity: image.animation,
      fixedOpacity: image.opacity,
      filter: RadarMapView._greyscale,
    ),
  );

  /// Prefecture skeleton below the tiles, the base map, and the stacked radar
  /// frames. Only the active frame is visible.
  List<Widget> _baseAndRadar() => [
    // The skeleton sits BELOW the tile layers, so it shows only where opaque
    // map tiles have not painted yet, either still loading or unreachable
    // offline. It disappears as those tiles arrive.
    RadarMapView._outlineLayer,
    TileLayer(
      key: ValueKey('base-${widget.tileEpoch}-${widget.closures.english}'),
      urlTemplate: widget.closures.english
          ? RadarMapView._esriUrl
          : RadarMapView._cyclosmUrl,
      tileProvider: widget._tileProvider(),
      // Only used where the template has an {s} (CyclOSM).
      subdomains: const ['a', 'b', 'c'],
      userAgentPackageName: RadarMapView._userAgent,
      maxNativeZoom: 19,
      // A fresh instance per layer. These transformers hold per-stream timer
      // state, so a shared static would cross-wire the layers' debounce
      // clocks.
      tileUpdateTransformer: TileUpdateTransformers.debounce(
        RadarMapView._settleDelay,
      ),
      errorTileCallback: (t, e, st) => widget.onTileError('base', t, e, st),
      // Base map only: the radar layers are transparent overlays, where a
      // pulse would paint grey over perfectly loaded map.
      tileBuilder: _pulsingTile,
    ),
    // All frames stay mounted so that their tiles pre-load and the animation
    // never flickers. Only the active frame is visible. A 404 from JMA means
    // 'no rain in this tile' and simply renders as nothing.
    _RadarFrameLayers(view: widget),
  ];

  /// The loaded GPX track. In point mode, the search ring plus its loading
  /// pulse instead. The ring follows the rider, so in point mode it rebuilds
  /// on [ClosuresController.riderPosition] alone.
  List<Widget> _searchOverlay() {
    final closures = widget.closures;
    final route = closures.route;
    if (route != null) {
      if (!identical(route, _routeFor)) {
        _routeFor = route;
        _routeLayer = PolylineLayer(
          polylines: [
            Polyline(
              points: route,
              color: Colors.deepPurple.withValues(alpha: 0.75),
              strokeWidth: 4,
            ),
          ],
        );
      }
      return [_routeLayer!];
    }
    _routeFor = _routeLayer = null;
    final pinned = closures.pinned;
    final ringColor = pinned ? Colors.teal : Colors.blueGrey;
    const radiusM = ClosuresController.pointRadiusKm * 1000;
    return [
      ValueListenableBuilder<LatLng?>(
        valueListenable: closures.riderPosition,
        builder: (context, _, _) {
          final center = closures.searchCenter;
          if (center == null) return const SizedBox.shrink();
          return CircleLayer(
            circles: [
              CircleMarker(
                point: center,
                radius: radiusM,
                useRadiusInMeter: true,
                color: Colors.transparent,
                borderColor: ringColor.withValues(alpha: 0.45),
                borderStrokeWidth: pinned ? 2.5 : 1.5,
              ),
            ],
          );
        },
      ),
      // While closures for the area are loading, the disc pulses. The pulse
      // animates the fill colour rather than a FadeTransition, which would be
      // an offscreen layer the size of the map (see _pulsingTile).
      AnimatedBuilder(
        animation: Listenable.merge([
          closures.pulseOpacity,
          closures.riderPosition,
        ]),
        builder: (context, _) {
          final alpha = closures.pulseOpacity.value;
          final center = closures.searchCenter;
          if (alpha == 0 || center == null) return const SizedBox.shrink();
          return CircleLayer(
            circles: [
              CircleMarker(
                point: center,
                radius: radiusM,
                useRadiusInMeter: true,
                color: ringColor.withValues(alpha: alpha),
              ),
            ],
          );
        },
      ),
    ];
  }

  /// Regulated road segments, closure markers, and the rider and pin markers.
  ///
  /// The closure layers are kept from the last build until the list changes
  /// or a scheduled closure opens, see [_shownFor] and [_nextFlip]. Their taps
  /// read [widget] when they fire, so a kept marker still calls the current
  /// callbacks.
  List<Widget> _closureLayers() {
    final closures = widget.closures;
    final shown = closures.shown;
    final now = DateTime.now();
    final flipped = _nextFlip != null && !now.isBefore(_nextFlip!);
    if (!identical(shown, _shownFor) || flipped) {
      _shownFor = shown;
      _scheduleFlip(shown, now);
      // Keyed, so that the route overlay coming or going above them, which
      // changes how many layers precede them, does not remount them.
      _closureLines = PolylineLayer(
        key: const ValueKey('closure-lines'),
        polylines: [
          for (final c in shown)
            for (final line in c.lines)
              if (line.length >= 2)
                Polyline(
                  points: line,
                  color: closureColor(c, now).withValues(alpha: 0.8),
                  strokeWidth: 5,
                ),
        ],
      );
      _closureMarkers = MarkerLayer(
        key: const ValueKey('closure-markers'),
        markers: [
          for (final c in shown)
            Marker(
              point: c.point,
              width: 36,
              height: 36,
              child: GestureDetector(
                onTap: () => widget.onShowDetail(c),
                child: Icon(
                  closureIcon(c),
                  color: closureColor(c, now),
                  size: c.isFullClosure ? 30 : 28,
                  shadows: const [Shadow(blurRadius: 4, color: Colors.white)],
                ),
              ),
            ),
        ],
      );
    }
    final pin = closures.pin;
    return [
      _closureLines!,
      _closureMarkers!,
      // The rider dot moves with every GPS fix, so it has a layer of its own
      // that rebuilds on the position alone.
      ValueListenableBuilder<LatLng?>(
        key: const ValueKey('rider'),
        valueListenable: closures.riderPosition,
        builder: (context, rider, _) {
          if (rider == null) return const SizedBox.shrink();
          return MarkerLayer(
            markers: [
              Marker(
                point: rider,
                // Twice the dot's size. The visible dot stays 22 px, because
                // it marks a position and a bigger one would claim precision
                // the fix does not have. But a 22 px tap target on a moving
                // bike is no target at all, so the transparent surround takes
                // the tap.
                width: 44,
                height: 44,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => widget.onShowPlace(rider, pinned: false),
                  child: Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: Container(
                        decoration: BoxDecoration(
                          color: Colors.blue.shade600,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 3),
                          boxShadow: const [BoxShadow(blurRadius: 6)],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
      if (pin != null)
        MarkerLayer(
          key: const ValueKey('pin'),
          markers: [
            Marker(
              point: pin,
              width: 44,
              height: 44,
              // Bottom tip of the glyph sits on the pinned spot.
              alignment: Alignment.topCenter,
              child: GestureDetector(
                onTap: () => widget.onShowPlace(pin, pinned: true),
                child: Icon(
                  Icons.place,
                  color: Colors.teal.shade700,
                  size: 44,
                  shadows: const [Shadow(blurRadius: 4, color: Colors.white)],
                ),
              ),
            ),
          ],
        ),
    ];
  }

  void _scheduleFlip(List<RoadClosure> shown, DateTime now) {
    DateTime? next;
    for (final c in shown) {
      final from = c.validFrom;
      if (from != null &&
          now.isBefore(from) &&
          (next == null || from.isBefore(next))) {
        next = from;
      }
    }
    _nextFlip = next;
    _flipTimer?.cancel();
    _flipTimer = next == null
        ? null
        // A second late, so that the build is past the boundary for certain.
        : Timer(next.difference(now) + const Duration(seconds: 1), () {
            if (mounted) setState(() {});
          });
  }

  /// The mandatory data credits: the standard low-key (i) in the corner, which
  /// opens a *centred* dialogue. flutter_map's RichAttributionWidget is not
  /// used, because its panel expands from the corner it lives in and slides
  /// underneath the button stack. A dialogue floats clear of everything. The
  /// styling mirrors that widget's collapsed state: a half-strength info
  /// icon, inside SafeArea.
  Widget _attribution(BuildContext context) => SafeArea(
    child: Align(
      alignment: Alignment.bottomRight,
      child: Padding(
        padding: const EdgeInsets.all(4),
        // Half-strength colour rather than an Opacity, which would be an
        // offscreen layer (see _pulsingTile).
        child: IconButton(
          tooltip: 'Map credits',
          icon: const Icon(Icons.info_outlined),
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.5),
          onPressed: () => _showAttribution(context),
        ),
      ),
    ),
  );

  void _showAttribution(BuildContext context) {
    final entries = [
      (
        'JMA Weather (processed)',
        Uri.parse('https://www.jma.go.jp/jma/en/copyright.html'),
      ),
      (
        '© OpenStreetMap contributors',
        Uri.parse('https://www.openstreetmap.org/copyright'),
      ),
      if (widget.closures.english)
        (
          // Esri's terms want the data providers credited, not just the
          // product. This is their standard string for World Street Map.
          'Esri - World Street Map. Sources: Esri, TomTom, Garmin, FAO, '
              'NOAA, USGS, © OpenStreetMap contributors, and the GIS User '
              'Community',
          Uri.parse(
            'https://www.esri.com/en-us/legal/terms/full-master-agreement',
          ),
        )
      else
        // OSM France donates the tile hosting. Their usage policy asks for
        // the hosting to be credited alongside the style.
        (
          'CyclOSM · tiles hosted by OpenStreetMap France',
          Uri.parse('https://www.cyclosm.org'),
        ),
      (widget.closures.attribution, widget.closures.attributionUrl),
    ];
    showDialog<void>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Map data'),
        children: [
          for (final (label, url) in entries)
            SimpleDialogOption(
              onPressed: () => widget.onOpenUrl(url),
              child: Text(label),
            ),
          const Divider(),
          // Same warning the rider acknowledged at first launch, kept
          // permanently readable here.
          Padding(
            // Matches SimpleDialogOption's horizontal inset.
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
            child: Text(
              disclaimerText,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}

/// The stacked radar frame layers, fetching at a *settled* JMA zoom.
///
/// JMA renders only even zooms, because odd levels come back as blank 200s.
/// See jma_api.dart. Each layer therefore pins its fetch to [jmaNativeZoom]
/// and scales the tiles to the camera. Changing that level means re-keying the
/// layers, which refetches every frame's whole grid. Doing that live while a
/// pinch sweeps z10→z6 would fire hundreds of requests for levels the gesture
/// leaves behind a moment later. The switch waits instead until the zoom has
/// held still for [RadarMapView._settleDelay]. Until then the current grid
/// keeps rendering, scaled by at most 2× per level: briefly blockier, never
/// blank.
class _RadarFrameLayers extends StatefulWidget {
  const _RadarFrameLayers({required this.view});

  final RadarMapView view;

  @override
  State<_RadarFrameLayers> createState() => _RadarFrameLayersState();
}

class _RadarFrameLayersState extends State<_RadarFrameLayers> {
  /// Pace of the staged frame mounting below. The next preload frame joins
  /// only after the previous one has had this long to drain its grid through
  /// the per-host connection queue.
  static const _preloadInterval = Duration(milliseconds: 1500);

  int? _native; // level the layers are keyed to (null until first build)
  double? _lastZoom;
  Timer? _settle;

  // Staged mounting state: which frames are mounted in the current
  // generation. A generation is one combination of epoch, level and frame set.
  final _mountedFrames = <String>{};
  String _generation = '';
  Timer? _preload;
  // The settle clock ran out, so the next build applies the level the camera
  // is *then* on. The timer deliberately carries no level itself. If the
  // camera slips back across the boundary just as the clock fires, a captured
  // value would re-key to a level the camera has already left.
  bool _settleElapsed = false;

  RadarFrameController get _radar => widget.view.radar;

  @override
  void initState() {
    super.initState();
    _radar.addListener(_onRadar);
  }

  @override
  void didUpdateWidget(_RadarFrameLayers old) {
    super.didUpdateWidget(old);
    if (old.view.radar != _radar) {
      old.view.radar.removeListener(_onRadar);
      _radar.addListener(_onRadar);
    }
  }

  void _onRadar() {
    if (mounted) setState(() {});
  }

  void _cancelSettle() {
    _settle?.cancel();
    _settle = null;
    _settleElapsed = false;
  }

  @override
  void dispose() {
    _radar.removeListener(_onRadar);
    _settle?.cancel();
    _preload?.cancel();
    super.dispose();
  }

  /// Mount the next frame that is not mounted yet. Stop the timer once every
  /// frame is in.
  void _mountNextFrame() {
    if (!mounted) return;
    final frames = _radar.frames;
    JmaFrame? next;
    for (final f in frames) {
      if (!_mountedFrames.contains(f.urlTemplate)) {
        next = f;
        break;
      }
    }
    if (next == null) {
      _preload?.cancel();
      _preload = null;
      return;
    }
    setState(() => _mountedFrames.add(next!.urlTemplate));
    if (frames.every((f) => _mountedFrames.contains(f.urlTemplate))) {
      _preload?.cancel();
      _preload = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    // MapCamera.of registers a dependency, so this rebuilds as the camera
    // moves and the settle logic below sees every zoom change.
    final zoom = MapCamera.of(context).zoom;
    final target = jmaNativeZoom(zoom);
    if (_native == null) {
      _native = target; // first build: nothing to settle from
    } else if (target == _native) {
      // Back on the level already shown, or never left it. Drop any pending
      // switch from a crossing that the gesture reversed out of.
      _cancelSettle();
    } else if (_settleElapsed) {
      _native = target; // the zoom held still long enough, so switch now
      _settleElapsed = false;
    } else if (zoom != _lastZoom || _settle == null) {
      // The zoom moved towards another level, so start the settle clock
      // again. A rebuild *without* a zoom change keeps the pending timer
      // rather than pushing the switch out forever. Such a rebuild comes from
      // a radar frame tick, every 750 ms, or from a parent setState.
      _settle?.cancel();
      _settle = Timer(RadarMapView._settleDelay, () {
        _settle = null;
        _settleElapsed = true;
        if (mounted) setState(() {});
      });
    }
    _lastZoom = zoom;

    final v = widget.view;
    final frames = _radar.frames;
    final active = _radar.activeFrame;
    // Staged mounting. A re-key, from an epoch bump, a level switch or a new
    // frame set, makes every mounted frame refetch its whole grid at once.
    // That is six frames' worth of tiles racing through the per-host
    // connection queue, with the *visible* frame's tiles stuck behind five
    // invisible preloads. Queue wait counts against the request deadline, see
    // tile_http_client.dart, so at wide viewports that flood timed the whole
    // radar out. Each generation therefore mounts the active frame first,
    // which puts rain on screen in seconds, and adds the others one at a time
    // for flicker-free playback. The set only grows within a generation, so
    // playback that moves the active frame never unmounts a layer that is
    // already fetching, and so never cancels one.
    final gen =
        '${v.tileEpoch}-z$_native-'
        '${frames.isEmpty ? '' : frames.first.urlTemplate}';
    if (gen != _generation) {
      _generation = gen;
      _mountedFrames.clear();
      _preload?.cancel();
      _preload = null;
    }
    if (active != null) _mountedFrames.add(active.urlTemplate);
    // Keep preloading while any frame is still unmounted. This is checked on
    // every build rather than only on a new generation, because a frame set
    // can grow without its first frame changing. When the forecast index
    // failed once, the set is just the observed frames. When it answers on a
    // later load, the forecast frames join behind the same first frame, so
    // the generation stays the same, and the timer had already stopped. They
    // would then mount only as playback reached them, each one fetching its
    // grid while it is on screen.
    if (_preload == null &&
        frames.any((f) => !_mountedFrames.contains(f.urlTemplate))) {
      _preload = Timer.periodic(_preloadInterval, (_) => _mountNextFrame());
    }

    // A plain Stack mirrors how FlutterMap lays out its own children, so
    // nesting the layers here changes nothing about their sizing.
    //
    // The 0.7 radar opacity goes on each tile's paint, not on an Opacity
    // around the layer, which would be an offscreen layer the size of the map
    // (see RadarMapView._pulsingTile). Per-tile opacity is safe here, because
    // each layer is pinned to one native zoom, so no two of its tiles ever
    // overlap. Opacity 1 and 0 add no layer: 1 paints the child as is, and 0
    // skips it.
    return Stack(
      children: [
        for (final f in frames)
          if (_mountedFrames.contains(f.urlTemplate))
            // The key goes on the Opacity, the Stack's direct child. Keyed
            // only on the TileLayer inside, the layers were matched by
            // position. A preload that mounted a frame *ahead of* the active
            // one then shifted the active layer down one slot, and Flutter
            // rebuilt it from scratch, which cancelled every tile it had in
            // flight.
            Opacity(
              key: ValueKey('${f.urlTemplate}-${v.tileEpoch}-z$_native'),
              opacity: identical(f, active) ? 1.0 : 0.0,
              child: TileLayer(
                tileDisplay: const TileDisplay.instantaneous(opacity: 0.7),
                key: ValueKey('${f.urlTemplate}-${v.tileEpoch}-z$_native'),
                urlTemplate: f.urlTemplate,
                tileProvider: v._tileProvider(),
                userAgentPackageName: RadarMapView._userAgent,
                minNativeZoom: _native!,
                maxNativeZoom: _native!,
                // A fresh instance per layer, see the base layer's note.
                tileUpdateTransformer: TileUpdateTransformers.debounce(
                  RadarMapView._settleDelay,
                ),
                // Rain-free tiles 404, which is expected. The monitor filters
                // those out.
                errorTileCallback: (t, e, st) =>
                    v.onTileError('radar', t, e, st),
              ),
            ),
      ],
    );
  }
}

/// Draws [image] to fill its box through [filter], faded by [opacity] (or by
/// [fixedOpacity] when there is no animation). See RadarMapView._greyTile for
/// why this paints the image itself rather than wrapping RawImage.
class _FilteredImagePainter extends CustomPainter {
  _FilteredImagePainter({
    required this.image,
    required this.opacity,
    required this.fixedOpacity,
    required this.filter,
  }) : super(repaint: opacity);

  final ui.Image? image;
  final Animation<double>? opacity;
  final double fixedOpacity;
  final ColorFilter filter;

  @override
  void paint(Canvas canvas, Size size) {
    final image = this.image;
    final alpha = opacity?.value ?? fixedOpacity;
    if (image == null || alpha <= 0) return;
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint()
        // RawImage's default, which flutter_map's own tiles use.
        ..filterQuality = FilterQuality.medium
        ..colorFilter = filter
        ..color = Color.fromRGBO(0, 0, 0, alpha),
    );
  }

  @override
  bool shouldRepaint(_FilteredImagePainter old) =>
      old.image != image ||
      old.opacity != opacity ||
      old.fixedOpacity != fixedOpacity ||
      old.filter != filter;
}
