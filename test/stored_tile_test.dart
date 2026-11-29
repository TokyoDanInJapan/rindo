import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:rindo/closures/closure_repository.dart';
import 'package:rindo/closures/seasonal_gates.dart';
import 'package:rindo/net/tile_disk_cache.dart';
import 'package:rindo/screens/radar_map/closures_controller.dart';
import 'package:rindo/screens/radar_map/radar_frame_controller.dart';
import 'package:rindo/screens/radar_map/radar_map_view.dart';
import 'package:rindo/screens/radar_map/stored_tile.dart';

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    const Rect.fromLTWH(0, 0, 256, 256),
    Paint()..color = const Color(0xFF336699),
  );
  final image = await recorder.endRecording().toImage(256, 256);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  late Directory root;
  late TileDiskCache cache;
  late StoredTileImages images;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('stored_tile_test');
    cache = TileDiskCache(Future.value(root));
    images = StoredTileImages(cache);
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> store(int z, int x, int y) async => cache.write(
    CachingTileClient.keyOf(z, x, y),
    await _png(),
    expires: DateTime(2000), // long expired: a stand-in may still use it
    lifetime: const Duration(days: 1),
  );

  // The map of these tests is at 35N 137E, zoom 10: tile 10/901/406.
  var english = false;
  Future<void> pumpMap(
    WidgetTester t, {
    required Future<http.Response> Function(http.Request) answer,
    void Function(TileImage)? onTileError,
    VoidCallback? onRetry,
  }) async {
    final closures = ClosuresController(
      vsync: const TestVSync(),
      repository: ClosureRepository(
        client: MockClient((_) async => http.Response('nf', 404)),
        seasonal: SeasonalGateSource(gates: const []),
      ),
      english: english,
    );
    addTearDown(closures.dispose);
    final radar = RadarFrameController(
      loadFrames: () async => const [],
      onLoaded: () {},
      onFramesReplaced: () {},
    );
    addTearDown(radar.dispose);
    final client = CachingTileClient(MockClient(answer), cache);
    await t.pumpWidget(
      MaterialApp(
        home: RadarMapView(
          mapController: MapController(),
          closures: closures,
          httpClient: client,
          storedTiles: images,
          radar: radar,
          tileEpoch: 0,
          greyscale: true,
          initialCenter: const LatLng(35, 137),
          initialZoom: 10,
          onCameraGesture: () {},
          onLongPress: (_) {},
          onShowPlace: (_, {required pinned}) {},
          onShowDetail: (_) {},
          onOpenUrl: (_) {},
          onTileError: (_, tile, _, _) => onTileError?.call(tile),
          onRetryTiles: () => onRetry?.call(),
        ),
      ),
    );
  }

  // Lets the map's timers and the real disk and image work both make progress.
  Future<void> settle(WidgetTester t, {int steps = 15}) async {
    for (var i = 0; i < steps; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    await t.pump();
  }

  Iterable<StoredTilePainter> painted(WidgetTester t) => t
      .widgetList<CustomPaint>(find.byType(CustomPaint))
      .map((p) => p.painter)
      .whereType<StoredTilePainter>()
      .where((p) => p.parts.isNotEmpty);

  Future<http.Response> offline(http.Request _) async =>
      throw const SocketException('no route to host');

  setUp(() => english = false);

  test('a tile maps to the right part of the tiles above and below it', () {
    const at = TileCoordinates(909, 403, 10);
    final up = ancestorPart(at, 3);
    expect(up.key, 'cyclosm-7-113-50');
    expect(up.source, const Rect.fromLTWH(5 / 8, 3 / 8, 1 / 8, 1 / 8));
    expect(up.target, const Rect.fromLTWH(0, 0, 1, 1));

    final down = childParts(at);
    expect(down.map((p) => p.key), [
      'cyclosm-11-1818-806',
      'cyclosm-11-1819-806',
      'cyclosm-11-1818-807',
      'cyclosm-11-1819-807',
    ]);
    expect(down.last.target, const Rect.fromLTWH(0.5, 0.5, 0.5, 0.5));
  });

  testWidgets('a cold offline launch at zoom 10 draws the zoom 7 tile that is '
      'stored, and still reports the failures', (t) async {
    await t.runAsync(() => store(7, 112, 50));
    final failed = <TileImage>[];
    var retries = 0;
    await pumpMap(
      t,
      answer: offline,
      onTileError: failed.add,
      onRetry: () => retries++,
    );
    await settle(t);

    expect(painted(t), isNotEmpty);
    expect(painted(t).first.parts.single.$2.key, 'cyclosm-7-112-50');
    expect(painted(t).first.filter, isNotNull, reason: 'greyscale is on');
    expect(failed, isNotEmpty, reason: 'the warning must still come up');
    expect(images.length, greaterThan(0));
    // No compositing layers inside the map, see CLAUDE.md.
    for (final type in [Opacity, ColorFiltered, FadeTransition]) {
      expect(
        find.descendant(
          of: find.byType(StoredTile),
          matching: find.byType(type),
        ),
        findsNothing,
      );
    }
    await t.tapAt(t.getCenter(find.byType(FlutterMap)));
    await t.pump(const Duration(milliseconds: 400));
    expect(retries, 1, reason: 'a tap still retries');

    // Every decoded image is let go of with the tiles that showed it.
    await t.pumpWidget(const SizedBox());
    await settle(t, steps: 3);
    expect(images.length, 0);
  });

  testWidgets('the nearest zoom wins, and sharper tiles lie on top', (t) async {
    await t.runAsync(() async {
      await store(7, 112, 50);
      await store(9, 450, 203);
      await store(11, 1802, 812);
    });
    await pumpMap(t, answer: offline);
    await settle(t);
    final both = painted(t).singleWhere((p) => p.parts.length == 2);
    expect(both.parts.map((p) => p.$2.key), [
      'cyclosm-9-450-203',
      'cyclosm-11-1802-812',
    ]);
  });

  testWidgets('a tile that hangs gets a stand-in after 2 seconds', (t) async {
    await t.runAsync(() => store(7, 112, 50));
    await pumpMap(t, answer: (_) => Completer<http.Response>().future);
    await settle(t, steps: 12); // 1.2 s, and the map's own debounce
    expect(images.length, 0, reason: 'no disk is read for a normal load');
    await settle(t, steps: 20);
    expect(painted(t), isNotEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('English mode has no stand-ins', (t) async {
    english = true;
    await t.runAsync(() => store(7, 112, 50));
    await pumpMap(t, answer: offline);
    await settle(t);
    expect(find.byType(StoredTile), findsNothing);
  });

  testWidgets('a tile that fails with nothing stored shows the broken tile', (
    t,
  ) async {
    await pumpMap(t, answer: offline);
    await settle(t);
    expect(painted(t), isEmpty);
    expect(find.byIcon(Icons.refresh), findsWidgets);
  });
}
