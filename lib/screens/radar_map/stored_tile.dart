import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart' show TileCoordinates;

import '../../net/tile_disk_cache.dart';

/// One piece of a stand-in picture: [source] of the stored tile [key], drawn
/// over [target]. Both are fractions, where (0, 0, 1, 1) is the whole tile.
typedef StoredPart = ({String key, Rect source, Rect target});

/// How many zoom levels up to look for a stored tile. Three levels enlarge it
/// 8 times, which still shows the main roads, the coast and the place names.
/// More than that is a blur.
const storedTileMaxUp = 3;

/// The part of the tile [up] levels above [at] that covers the same ground.
StoredPart ancestorPart(TileCoordinates at, int up) {
  final n = 1 << up;
  final size = 1 / n;
  return (
    key: CachingTileClient.keyOf(at.z - up, at.x ~/ n, at.y ~/ n),
    source: Rect.fromLTWH((at.x % n) * size, (at.y % n) * size, size, size),
    target: const Rect.fromLTWH(0, 0, 1, 1),
  );
}

/// The four tiles one level below [at], each covering a quarter of it.
List<StoredPart> childParts(TileCoordinates at) => [
  for (var dy = 0; dy < 2; dy++)
    for (var dx = 0; dx < 2; dx++)
      (
        key: CachingTileClient.keyOf(at.z + 1, at.x * 2 + dx, at.y * 2 + dy),
        source: const Rect.fromLTWH(0, 0, 1, 1),
        target: Rect.fromLTWH(dx / 2, dy / 2, 0.5, 0.5),
      ),
];

/// Decoded stored tiles, shared between the [StoredTile]s on screen. One tile
/// three levels up stands in for 64 tiles, and decoding it for each of them
/// would cost 64 textures. An image lives for as long as a tile shows it.
class StoredTileImages {
  StoredTileImages(this._cache);

  final TileDiskCache _cache;
  final _entries = <String, _Entry>{};

  @visibleForTesting
  int get length => _entries.length;

  /// The image of [key], or null if it is not stored. Every call needs one
  /// [release], whatever the result.
  Future<ui.Image?> acquire(String key) {
    final entry = _entries.putIfAbsent(key, () => _Entry(_load(key)));
    entry.users++;
    return entry.image;
  }

  void release(String key) {
    final entry = _entries[key];
    if (entry == null || --entry.users > 0) return;
    _entries.remove(key);
    unawaited(entry.image.then((image) => image?.dispose()));
  }

  Future<ui.Image?> _load(String key) async {
    try {
      final tile = await _cache.read(key);
      if (tile == null) return null;
      _cache.touch(key);
      final codec = await ui.instantiateImageCodec(tile.bytes);
      final image = (await codec.getNextFrame()).image;
      codec.dispose();
      return image;
    } catch (_) {
      return null; // an undecodable file is the same as no file
    }
  }
}

class _Entry {
  _Entry(this.image);
  final Future<ui.Image?> image;
  int users = 0;
}

/// A stand-in for a base-map tile that has not arrived: the same ground from
/// stored tiles of nearby zoom levels, enlarged or reduced to fit. It draws
/// nothing where nothing is stored. It never uses the network.
///
/// It is drawn with image paint, with no compositing layer, see
/// RadarMapView's tile builder.
class StoredTile extends StatefulWidget {
  const StoredTile({
    super.key,
    required this.images,
    required this.at,
    required this.delay,
    this.filter,
  });

  final StoredTileImages images;
  final TileCoordinates at;

  /// How long to wait before looking. A tile that is merely loading usually
  /// arrives first, and then no disk is read at all.
  final Duration delay;
  final ColorFilter? filter;

  @override
  State<StoredTile> createState() => _StoredTileState();
}

class _StoredTileState extends State<StoredTile> {
  final _held = <String>[];
  List<(ui.Image, StoredPart)> _parts = const [];
  Timer? _timer;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(StoredTile old) {
    super.didUpdateWidget(old);
    // The load failed while the timer was still running.
    if (!_started && widget.delay < old.delay) _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    if (widget.delay == Duration.zero) {
      unawaited(_find());
    } else {
      _timer = Timer(widget.delay, () => unawaited(_find()));
    }
  }

  Future<(ui.Image, StoredPart)?> _take(StoredPart part) async {
    _held.add(part.key);
    final image = await widget.images.acquire(part.key);
    return image == null ? null : (image, part);
  }

  Future<void> _find() async {
    _started = true;
    final found = <(ui.Image, StoredPart)>[];
    for (var up = 1; up <= min(storedTileMaxUp, widget.at.z); up++) {
      final part = await _take(ancestorPart(widget.at, up));
      if (!mounted) return;
      if (part != null) {
        found.add(part);
        break;
      }
    }
    // Sharper than any tile from above, so on top of it.
    final below = await Future.wait(childParts(widget.at).map(_take));
    if (!mounted) return;
    found.addAll(below.nonNulls);
    if (found.isNotEmpty) setState(() => _parts = found);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _held.forEach(widget.images.release);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.infinite,
    painter: StoredTilePainter(_parts, widget.filter),
  );
}

@visibleForTesting
class StoredTilePainter extends CustomPainter {
  StoredTilePainter(this.parts, this.filter);

  final List<(ui.Image, StoredPart)> parts;
  final ColorFilter? filter;

  static Rect _scale(Rect r, double w, double h) =>
      Rect.fromLTRB(r.left * w, r.top * h, r.right * w, r.bottom * h);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..filterQuality = FilterQuality.medium
      ..colorFilter = filter;
    for (final (image, part) in parts) {
      canvas.drawImageRect(
        image,
        _scale(part.source, image.width.toDouble(), image.height.toDouble()),
        _scale(part.target, size.width, size.height),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(StoredTilePainter old) =>
      old.parts != parts || old.filter != filter;
}
