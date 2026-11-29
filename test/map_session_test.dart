import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:rindo/closures/closure_repository.dart';
import 'package:rindo/closures/seasonal_gates.dart';
import 'package:rindo/jma/jma_api.dart';
import 'package:rindo/net/asset_monitor.dart';
import 'package:rindo/screens/radar_map/location_controller.dart';
import 'package:rindo/screens/radar_map/map_banners.dart';
import 'package:rindo/screens/radar_map/map_session.dart';

/// Pins what the controllers do to each other: the recovery after an outage,
/// the retries, and the background. It lived untested in the screen before.

class _Location implements LocationSource {
  int streams = 0;
  int cancelled = 0;
  bool enabled = true;
  // ignore: close_sinks, the session under test cancels the subscription
  StreamController<LatLng>? stream;

  @override
  Future<bool> serviceEnabled() async => enabled;
  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.whileInUse;
  @override
  Future<LocationPermission> requestPermission() async =>
      LocationPermission.whileInUse;
  @override
  Future<LatLng?> lastKnown() async => null;
  @override
  Stream<LatLng> positions() {
    streams++;
    return (stream = StreamController<LatLng>(
      onCancel: () => cancelled++,
    )).stream;
  }
}

JmaFrame _frame(String validtime) =>
    JmaFrame(basetime: validtime, validtime: validtime, offsetMin: 0);

const _home = LatLng(36, 138);
const _tile = TileCoordinates(909, 403, 10);

class _Harness {
  _Harness({Directory? cacheDir}) {
    session = MapSession(
      vsync: const TestVSync(),
      onFix: (fix, {required first}) => fixes.add((fix, first)),
      // No disk, unless a test gives one.
      cacheDir: cacheDir == null
          ? Completer<Directory>().future
          : Future.value(cacheDir),
      english: false,
      tileTransport: MockClient((_) async => http.Response('nf', 404)),
      apiTransport: MockClient((req) async {
        if (req.url.path.endsWith('/target.json')) closureFetches++;
        if (apiDown) throw const SocketException('no route to host');
        if (req.url.path.endsWith('/target.json')) {
          return http.Response('{"target":"202607170900"}', 200);
        }
        if (req.url.path.contains('pcTukokisei_')) {
          return http.Response(
            '<script src="../backup/20260713225000/x/init.js">',
            200,
          );
        }
        if (req.url.path.contains('/landslide/')) {
          return http.Response('[]', 200);
        }
        return http.Response('nf', 404);
      }),
      loadFrames: () async {
        radarLoads++;
        if (radarDown) throw const SocketException('no route to host');
        return frames;
      },
      repository: (client) => ClosureRepository(
        client: client,
        seasonal: SeasonalGateSource(gates: const []),
      ),
      location: location,
      now: () => now,
      saveEnglish: (english) async => saved.add(english),
    );
  }

  late final MapSession session;
  final location = _Location();
  final fixes = <(LatLng, bool)>[];
  final saved = <bool>[];
  var frames = [_frame('20260717000000')];
  var apiDown = false;
  var radarDown = false;
  var now = DateTime(2026, 7, 17, 9);
  var radarLoads = 0;
  var closureFetches = 0;

  /// Enough socket-level tile failures to count as offline.
  void outage() {
    for (var x = 0; x < 3; x++) {
      session.recordTileError(
        'base',
        TileCoordinates(x, 0, 10),
        const SocketException('no route to host'),
      );
    }
  }
}

/// Runs [body] with a started session on a fake clock.
void _run(
  void Function(_Harness h, FakeAsync clock) body, {
  bool start = true,
}) {
  fakeAsync((clock) {
    final h = _Harness();
    if (start) {
      h.session.start();
      clock.flushMicrotasks();
    }
    body(h, clock);
    h.session.dispose();
    clock.flushMicrotasks();
    expect(clock.nonPeriodicTimerCount + clock.periodicTimerCount, 0);
  });
}

/// The same in real time, for the tests that fetch closures. A cancelled
/// response stream completes outside the fake clock's zone, so a fetch never
/// ends there.
Future<void> _runReal(Future<void> Function(_Harness h) body) async {
  final h = _Harness();
  h.session.start();
  await pumpEventQueue();
  await body(h);
  h.session.dispose();
}

/// Lets a whole closures fetch run to its end.
Future<void> _settle(_Harness h) async {
  for (var i = 0; i < 200; i++) {
    await pumpEventQueue();
    if (!h.session.closures.loading) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('the closures fetch did not end');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a radar load after an outage refetches the tiles and clears the '
      'failures', () {
    _run((h, clock) {
      final epoch = h.session.connectivity.tileEpoch;
      h.outage();
      expect(h.session.connectivity.isOffline, isTrue);
      expect(h.session.tileStatus.failedCount, 3);

      unawaited(h.session.radar.load());
      clock.flushMicrotasks();
      expect(h.session.connectivity.isOffline, isFalse);
      expect(h.session.connectivity.tileEpoch, epoch + 1);
      expect(h.session.tileStatus.failedCount, 0);
    });
  });

  test('a radar load with no outage leaves the tiles alone', () {
    _run((h, clock) {
      final epoch = h.session.connectivity.tileEpoch;
      h.session.recordTileError('base', _tile, Exception('HTTP 500'));
      unawaited(h.session.radar.load());
      clock.flushMicrotasks();
      expect(h.session.connectivity.tileEpoch, epoch);
      expect(h.session.tileStatus.failedCount, 1);
    });
  });

  test('a new frame set clears the failures of the old one', () {
    _run((h, clock) {
      h.session.recordTileError('radar', _tile, Exception('HTTP 500'));
      h.frames = [_frame('20260717000500')];
      unawaited(h.session.radar.load());
      clock.flushMicrotasks();
      expect(h.session.tileStatus.failedCount, 0);
    });
  });

  test('a retry re-keys the tiles and resets the load dots', () {
    _run((h, clock) {
      final s = h.session;
      final url = Uri.parse(
        h.frames.single.urlTemplate
            .replaceFirst('{z}', '10')
            .replaceFirst('{x}', '909')
            .replaceFirst('{y}', '403'),
      );
      s.assets.fail(s.assets.begin(url), Exception('HTTP 500'));
      expect(s.assets.frameState('20260717000000', 10), FrameLoadState.failed);
      s.recordTileError('base', _tile, Exception('HTTP 500'));
      final epoch = s.connectivity.tileEpoch;

      s.retryTiles();
      expect(s.connectivity.tileEpoch, epoch + 1);
      expect(s.tileStatus.failedCount, 0);
      expect(s.assets.frameState('20260717000000', 10), FrameLoadState.pending);
    });
  });

  test('the refresh button reloads everything, even fresh closures', () async {
    await _runReal((h) async {
      h.location.stream!.add(_home);
      await _settle(h);
      final (radar, closures) = (h.radarLoads, h.closureFetches);
      final epoch = h.session.connectivity.tileEpoch;
      expect(closures, 1);

      h.session.refreshAll();
      await _settle(h);
      expect(h.radarLoads, radar + 1);
      expect(h.closureFetches, closures + 1);
      expect(h.session.connectivity.tileEpoch, epoch + 1);
    });
  });

  test('a radar reconnect attempt also asks for stale closures', () async {
    await _runReal((h) async {
      h.location.stream!.add(_home);
      await _settle(h);
      h.session.radar.onReconnect!();
      await _settle(h);
      expect(h.closureFetches, 1, reason: 'still fresh');
      h.now = h.now.add(const Duration(hours: 1));
      h.session.radar.onReconnect!();
      await _settle(h);
      expect(h.closureFetches, 2);
    });
  });

  test('the first GPS fix is marked as such, and loads the closures', () async {
    await _runReal((h) async {
      h.location.stream!.add(_home);
      await _settle(h);
      h.location.stream!.add(const LatLng(36.001, 138));
      await _settle(h);
      expect(h.fixes, [(_home, true), (const LatLng(36.001, 138), false)]);
      expect(h.session.closures.rider, const LatLng(36.001, 138));
      expect(h.closureFetches, 1, reason: 'the second fix is close by');
    });
  });

  test('the background stops the GPS and the radar, and the front restarts '
      'both', () {
    _run((h, clock) {
      h.session.suspend();
      clock.flushMicrotasks();
      expect(h.location.cancelled, 1);
      final loads = h.radarLoads;
      clock.elapse(const Duration(minutes: 30));
      expect(h.radarLoads, loads, reason: 'nothing runs in the background');

      h.session.resume();
      clock.elapse(const Duration(seconds: 1));
      expect(h.radarLoads, loads + 1);
      expect(h.location.streams, 2);
    });
  });

  test('coming back to the front refetches closures that are stale', () async {
    await _runReal((h) async {
      h.location.stream!.add(_home);
      await _settle(h);
      h.session.suspend();
      h.now = h.now.add(const Duration(hours: 1));
      await _settle(h);
      expect(h.closureFetches, 1);
      h.session.resume();
      await _settle(h);
      expect(h.closureFetches, 2);
      expect(h.fixes, hasLength(1), reason: 'no new fix asked for it');
    });
  });

  test('a closures error hides after 8 seconds, and a newer one gets its own '
      '8 seconds', () {
    _run((h, clock) {
      h.session.closures.reportError('first');
      clock.elapse(const Duration(seconds: 5));
      h.session.closures.reportError('second');
      clock.elapse(const Duration(seconds: 5));
      expect(h.session.closures.error, 'second');
      clock.elapse(const Duration(seconds: 4));
      expect(h.session.closures.error, isNull);
    });
  });

  test('each × clears its own banner', () {
    _run((h, clock) {
      final s = h.session;
      h.outage();
      s.dismissBanner(MapBanner.offline);
      expect(s.connectivity.offlineDismissed, isTrue);
      expect(s.connectivity.isOffline, isTrue, reason: 'recovery stays armed');
      expect(s.tileStatus.failedCount, 3);
      s.dismissBanner(MapBanner.tiles);
      expect(s.tileStatus.failedCount, 0);
      s.closures.reportError('x');
      s.dismissBanner(MapBanner.closures);
      expect(s.closures.error, isNull);
    });
  });

  test('the radar and location banners can be dismissed', () {
    _run((h, clock) {
      h.radarDown = true;
      h.location.enabled = false;
      h.session.start();
      clock.flushMicrotasks();
      expect(h.session.radar.radarError, isNotNull);
      expect(h.session.location.error, isNotNull);
      h.session.dismissBanner(MapBanner.radar);
      h.session.dismissBanner(MapBanner.location);
      expect(h.session.radar.radarError, isNull);
      expect(h.session.location.error, isNull);
    }, start: false);
  });

  test('a language toggle is saved, and repaints the screen', () {
    _run((h, clock) {
      var repaints = 0;
      h.session.repaint.addListener(() => repaints++);
      // No closures are loaded, so the translator is not asked for anything.
      h.session.toggleLanguage();
      expect(h.session.closures.english, isTrue);
      h.session.toggleLanguage();
      expect(h.saved, [true, false]);
      expect(repaints, greaterThan(0));
    });
  });

  test('connectivity and location each repaint the screen', () {
    _run((h, clock) {
      var repaints = 0;
      h.session.repaint.addListener(() => repaints++);
      h.outage();
      expect(repaints, 1, reason: 'the offline banner');
      h.location.stream!.addError(StateError('switched off'));
      clock.flushMicrotasks();
      expect(h.session.location.error, isNotNull);
      expect(repaints, 2, reason: 'the location banner');
      // Per-tile failures and the radar playback must not repaint the map.
      h.session.recordTileError('base', _tile, Exception('HTTP 500'));
      h.session.radar.togglePlay();
      expect(repaints, 2);
    });
  });

  test('a start tidies the tile cache of the last session', () async {
    final root = await Directory.systemTemp.createTemp('map_session_test');
    addTearDown(() => root.delete(recursive: true));
    final tiles = await Directory('${root.path}/tiles').create();
    final leftover = File('${tiles.path}/cyclosm-1-1-1.0-0.tmp')
      ..writeAsBytesSync([1]);
    await leftover.setLastModified(
      DateTime.now().subtract(const Duration(hours: 1)),
    );
    final h = _Harness(cacheDir: root);
    h.session.start();
    for (var i = 0; i < 500 && leftover.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(leftover.existsSync(), isFalse);
    h.session.dispose();
  });

  test('late failures and fixes after dispose do nothing', () {
    fakeAsync((clock) {
      final h = _Harness();
      h.session.start();
      clock.flushMicrotasks();
      // ignore: close_sinks
      final stream = h.location.stream!;
      h.session.closures.reportError('x');
      h.session.dispose();
      h.outage();
      stream.add(_home);
      clock.elapse(const Duration(minutes: 1));
      expect(h.fixes, isEmpty);
      expect(clock.nonPeriodicTimerCount, 0);
      expect(clock.periodicTimerCount, 0);
    });
  });
}
