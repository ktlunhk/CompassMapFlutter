import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'models.dart';

// Web Mercator helpers. World size at zoom z is 256 * 2^z pixels.
// labelScale multiplies how large tiles are drawn (Aa text size), exactly
// like the Java MapView: screen offset / labelScale = world-pixel offset.

double worldSize(double zoom) => 256 * math.pow(2, zoom).toDouble();

double lonToWorldX(double lon, double zoom) =>
    (lon + 180) / 360 * worldSize(zoom);

double latToWorldY(double lat, double zoom) {
  final clamped = lat.clamp(-85.05112878, 85.05112878);
  final s = math.sin(clamped * math.pi / 180);
  return (0.5 - math.log((1 + s) / (1 - s)) / (4 * math.pi)) * worldSize(zoom);
}

double worldXToLon(double x, double zoom) => x / worldSize(zoom) * 360 - 180;

double worldYToLat(double y, double zoom) {
  final n = math.pi - 2 * math.pi * y / worldSize(zoom);
  return 180 / math.pi * math.atan(0.5 * (math.exp(n) - math.exp(-n)));
}

class MapCamera {
  MapCamera({required this.lat, required this.lon, required this.zoom});
  double lat;
  double lon;
  double zoom;

  MapCamera copy() => MapCamera(lat: lat, lon: lon, zoom: zoom);
}

Offset project(
  double lat,
  double lon, {
  required Size size,
  required MapCamera cam,
  required double labelScale,
  required double centerOffsetY,
}) {
  final cx = lonToWorldX(cam.lon, cam.zoom);
  final cy = latToWorldY(cam.lat, cam.zoom);
  var dx = lonToWorldX(lon, cam.zoom) - cx;
  final world = worldSize(cam.zoom);
  if (dx > world / 2) dx -= world;
  if (dx < -world / 2) dx += world;
  final dy = latToWorldY(lat, cam.zoom) - cy;
  return Offset(
    dx * labelScale + size.width / 2,
    dy * labelScale + size.height / 2 + centerOffsetY,
  );
}

(double, double) unproject(
  Offset p, {
  required Size size,
  required MapCamera cam,
  required double labelScale,
  required double centerOffsetY,
}) {
  final cx =
      lonToWorldX(cam.lon, cam.zoom) + (p.dx - size.width / 2) / labelScale;
  final cy =
      latToWorldY(cam.lat, cam.zoom) +
      (p.dy - size.height / 2 - centerOffsetY) / labelScale;
  var lon = worldXToLon(cx, cam.zoom);
  while (lon > 180) {
    lon -= 360;
  }
  while (lon < -180) {
    lon += 360;
  }
  return (worldYToLat(cy, cam.zoom).clamp(-85.0, 85.0), lon);
}

/// OSM tile cache: memory LRU + on-disk cache in the app cache dir.
/// No bulk prefetch / "cache this area" (OSM tile usage policy) — only
/// tiles actually shown are fetched, with a proper User-Agent, a small
/// concurrency cap and 30 s failure backoff, mirroring Java v1.23.
class TileCache extends ChangeNotifier {
  static const String userAgent =
      'CompassMap/1.24 (+https://github.com/ktlunhk/CompassMap; '
      'contact ktlunhk@gmail.com)';
  static const int _maxMemoryTiles = 160;
  static const int _maxTileBytes = 512 * 1024;
  static const Duration _retryAfter = Duration(seconds: 30);
  static const Duration _maxAge = Duration(days: 14);

  final Map<String, ui.Image> _memory = <String, ui.Image>{};
  final Set<String> _loading = <String>{};
  final Map<String, DateTime> _failed = <String, DateTime>{};
  final List<String> _queue = <String>[];
  int _inFlight = 0;
  bool _pruned = false;
  final HttpClient _http = HttpClient()
    ..userAgent = userAgent
    ..connectionTimeout = const Duration(seconds: 10);

  /// Set from the native cacheDir at startup; systemTemp is only a
  /// fallback (on Android it should already be the app cache dir).
  String? cacheBasePath;

  Directory get _dir => Directory(
    '${cacheBasePath ?? Directory.systemTemp.path}/compassmap_tiles',
  );

  ui.Image? tile(int z, int x, int y) {
    final key = '$z/$x/$y';
    final img = _memory.remove(key);
    if (img != null) {
      _memory[key] = img; // LRU touch
      return img;
    }
    _request(key, z, x, y);
    return null;
  }

  void _request(String key, int z, int x, int y) {
    if (_loading.contains(key) || _queue.contains(key)) return;
    final failedAt = _failed[key];
    if (failedAt != null && DateTime.now().difference(failedAt) < _retryAfter) {
      return;
    }
    _queue.add(key);
    _pump();
  }

  void _pump() {
    while (_inFlight < 4 && _queue.isNotEmpty) {
      final key = _queue.removeAt(0);
      _loading.add(key);
      _inFlight++;
      _load(key).whenComplete(() {
        _loading.remove(key);
        _inFlight--;
        _pump();
      });
    }
  }

  Future<void> _load(String key) async {
    try {
      final file = File('${_dir.path}/$key.png');
      List<int>? bytes;
      if (await file.exists()) {
        final stat = await file.stat();
        if (DateTime.now().difference(stat.modified) < _maxAge &&
            stat.size > 0 &&
            stat.size <= _maxTileBytes) {
          bytes = await file.readAsBytes();
        }
      }
      if (bytes == null) {
        final req = await _http.getUrl(
          Uri.parse('https://tile.openstreetmap.org/$key.png'),
        );
        req.headers.set(HttpHeaders.userAgentHeader, userAgent);
        final resp = await req.close();
        if (resp.statusCode != 200) {
          await resp.drain<void>();
          throw const HttpException('tile http error');
        }
        final chunks = <int>[];
        await for (final c in resp) {
          chunks.addAll(c);
          if (chunks.length > _maxTileBytes) {
            throw const HttpException('tile too large');
          }
        }
        bytes = chunks;
        try {
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes, flush: false);
          _maybePrune();
        } catch (_) {
          // Disk cache is best-effort.
        }
      }
      final codec = await ui.instantiateImageCodec(Uint8List.fromList(bytes));
      final frame = await codec.getNextFrame();
      _memory[key] = frame.image;
      while (_memory.length > _maxMemoryTiles) {
        _memory.remove(_memory.keys.first);
      }
      _failed.remove(key);
      notifyListeners();
    } catch (_) {
      _failed[key] = DateTime.now();
    }
  }

  void _maybePrune() {
    if (_pruned) return;
    _pruned = true;
    Future<void>(() async {
      try {
        if (!await _dir.exists()) return;
        final files = <File>[];
        var total = 0;
        await for (final e in _dir.list(recursive: true)) {
          if (e is File) {
            files.add(e);
            total += await e.length();
          }
        }
        const cap = 100 * 1024 * 1024;
        if (total <= cap) return;
        final stats = <File, DateTime>{};
        for (final f in files) {
          stats[f] = (await f.stat()).modified;
        }
        files.sort((a, b) => stats[a]!.compareTo(stats[b]!));
        for (final f in files) {
          if (total <= cap) break;
          total -= await f.length();
          await f.delete();
        }
      } catch (_) {}
    });
  }
}

class MapCanvas extends StatefulWidget {
  const MapCanvas({
    super.key,
    required this.camera,
    required this.labelScale,
    required this.centerOffsetY,
    required this.tiles,
    required this.spots,
    required this.selectedSpot,
    required this.fix,
    required this.headingDeg,
    required this.guideSpot,
    required this.attributionLifted,
    required this.onCameraChanged,
    required this.onUserGesture,
    required this.onTapSpot,
    required this.onLongPress,
  });

  final MapCamera camera;
  final double labelScale;
  final double centerOffsetY;
  final TileCache tiles;
  final List<Spot> spots;
  final int selectedSpot;
  final Fix? fix;
  final double? headingDeg; // true north
  final Spot? guideSpot;
  final bool attributionLifted;
  final ValueChanged<MapCamera> onCameraChanged;
  final VoidCallback onUserGesture;
  final ValueChanged<int> onTapSpot;
  final void Function(double lat, double lon) onLongPress;

  @override
  State<MapCanvas> createState() => _MapCanvasState();
}

class _MapCanvasState extends State<MapCanvas> {
  double _startZoom = 16;
  (double, double) _focalLatLon = (0, 0);
  Offset _doubleTapPos = Offset.zero;

  void _applyZoomAt(Offset focal, double newZoom, Size size) {
    final zoom = newZoom.clamp(3.0, 19.0);
    final (flat, flon) = _focalLatLon;
    final cx =
        lonToWorldX(flon, zoom) -
        (focal.dx - size.width / 2) / widget.labelScale;
    final cy =
        latToWorldY(flat, zoom) -
        (focal.dy - size.height / 2 - widget.centerOffsetY) / widget.labelScale;
    var lon = worldXToLon(cx, zoom);
    while (lon > 180) {
      lon -= 360;
    }
    while (lon < -180) {
      lon += 360;
    }
    widget.onCameraChanged(
      MapCamera(
        lat: worldYToLat(cy, zoom).clamp(-85.0, 85.0),
        lon: lon,
        zoom: zoom,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onScaleStart: (d) {
            widget.onUserGesture();
            _startZoom = widget.camera.zoom;
            _focalLatLon = unproject(
              d.localFocalPoint,
              size: size,
              cam: widget.camera,
              labelScale: widget.labelScale,
              centerOffsetY: widget.centerOffsetY,
            );
          },
          onScaleUpdate: (d) {
            final newZoom = _startZoom + math.log(d.scale) / math.ln2;
            _applyZoomAt(d.localFocalPoint, newZoom, size);
          },
          onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
          onDoubleTap: () {
            widget.onUserGesture();
            _focalLatLon = unproject(
              _doubleTapPos,
              size: size,
              cam: widget.camera,
              labelScale: widget.labelScale,
              centerOffsetY: widget.centerOffsetY,
            );
            _applyZoomAt(_doubleTapPos, widget.camera.zoom + 1, size);
          },
          onTapUp: (d) {
            var best = -1;
            var bestDist = 30.0;
            for (var i = 0; i < widget.spots.length; i++) {
              final s = widget.spots[i];
              final p = project(
                s.lat,
                s.lon,
                size: size,
                cam: widget.camera,
                labelScale: widget.labelScale,
                centerOffsetY: widget.centerOffsetY,
              );
              final dist = (p - Offset(0, 14) - d.localPosition).distance;
              if (dist < bestDist) {
                bestDist = dist;
                best = i;
              }
            }
            if (best >= 0) widget.onTapSpot(best);
          },
          onLongPressStart: (d) {
            final (lat, lon) = unproject(
              d.localPosition,
              size: size,
              cam: widget.camera,
              labelScale: widget.labelScale,
              centerOffsetY: widget.centerOffsetY,
            );
            widget.onLongPress(lat, lon);
          },
          child: CustomPaint(size: size, painter: _MapPainter(widget)),
        );
      },
    );
  }
}

class _MapPainter extends CustomPainter {
  _MapPainter(this.w) : super(repaint: w.tiles);
  final MapCanvas w;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(const Color(0xFFE8E0D6), BlendMode.src);
    final cam = w.camera;
    final tz = cam.zoom.round().clamp(0, 19);
    final scale = math.pow(2, cam.zoom - tz).toDouble() * w.labelScale;
    final tileSize = 256 * scale;
    // Centre in tile-zoom world pixels.
    final cx = lonToWorldX(cam.lon, tz.toDouble());
    final cy = latToWorldY(cam.lat, tz.toDouble());
    final centerY = size.height / 2 + w.centerOffsetY;
    final leftWorld = cx - size.width / (2 * scale);
    final rightWorld = cx + size.width / (2 * scale);
    final topWorld = cy - centerY / scale;
    final bottomWorld = cy + (size.height - centerY) / scale;
    final tilesPerSide = 1 << tz;
    final txStart = (leftWorld / 256).floor();
    final txEnd = (rightWorld / 256).floor();
    var tyStart = (topWorld / 256).floor();
    var tyEnd = (bottomWorld / 256).floor();
    if (tyStart < 0) tyStart = 0;
    if (tyEnd > tilesPerSide - 1) tyEnd = tilesPerSide - 1;

    final placeholder = Paint()..color = const Color(0xFFEDE6DA);
    final placeholderLine = Paint()
      ..color = const Color(0xFFD8CDBB)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final tilePaint = Paint()..filterQuality = FilterQuality.medium;

    for (var tx = txStart; tx <= txEnd; tx++) {
      final wrappedX = ((tx % tilesPerSide) + tilesPerSide) % tilesPerSide;
      for (var ty = tyStart; ty <= tyEnd; ty++) {
        final left = (tx * 256 - cx) * scale + size.width / 2;
        final top = (ty * 256 - cy) * scale + centerY;
        final dest = Rect.fromLTWH(left, top, tileSize + 1, tileSize + 1);
        final img = w.tiles.tile(tz, wrappedX, ty);
        if (img != null) {
          canvas.drawImageRect(
            img,
            Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
            dest,
            tilePaint,
          );
        } else if (tz > 0 &&
            _drawParent(canvas, tz, wrappedX, ty, dest, tilePaint)) {
          // Blurry parent quadrant while the exact tile loads.
        } else {
          canvas.drawRect(dest, placeholder);
          canvas.drawRect(dest, placeholderLine);
        }
      }
    }

    Offset proj(double lat, double lon) => project(
      lat,
      lon,
      size: size,
      cam: cam,
      labelScale: w.labelScale,
      centerOffsetY: w.centerOffsetY,
    );

    // Guide line under pins/dot.
    final fix = w.fix;
    final guide = w.guideSpot;
    if (fix != null && guide != null) {
      final from = proj(fix.lat, fix.lon);
      final to = proj(guide.lat, guide.lon);
      canvas.drawLine(
        from,
        to,
        Paint()
          ..color = Colors.white.withValues(alpha: 0.85)
          ..strokeWidth = 7
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawLine(
        from,
        to,
        Paint()
          ..color = const Color(0xFFF97316)
          ..strokeWidth = 4
          ..strokeCap = StrokeCap.round,
      );
    }

    // Saved spot pins + labels.
    for (var i = 0; i < w.spots.length; i++) {
      final s = w.spots[i];
      final p = proj(s.lat, s.lon);
      if (p.dx < -40 ||
          p.dx > size.width + 40 ||
          p.dy < -40 ||
          p.dy > size.height + 40) {
        continue;
      }
      _drawPin(canvas, p, i == w.selectedSpot);
      if (cam.zoom >= 12 || i == w.selectedSpot) {
        var label = s.name;
        if (label.length > 18) label = '${label.substring(0, 17)}…';
        final tp = TextPainter(
          text: TextSpan(
            text: label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: Color(0xFF1E293B),
              shadows: <Shadow>[
                Shadow(color: Colors.white, blurRadius: 3),
                Shadow(color: Colors.white, blurRadius: 3),
              ],
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        var lx = p.dx + 12;
        if (lx + tp.width > size.width - 84) lx = p.dx - 12 - tp.width;
        lx = lx.clamp(4, math.max(4, size.width - 4 - tp.width));
        var ly = p.dy - 26;
        if (ly < 16) ly = p.dy + 10;
        ly = ly.clamp(4, math.max(4, size.height - 20));
        tp.paint(canvas, Offset(lx, ly));
      }
    }

    // Current location: accuracy circle, heading cone, blue dot.
    if (fix != null) {
      final stale = fix.isStale || fix.isLastKnown;
      final p = proj(fix.lat, fix.lon);
      if (fix.accuracy > 0) {
        final mpp =
            156543.03392 *
            math.cos(fix.lat * math.pi / 180) /
            math.pow(2, cam.zoom);
        final radius = fix.accuracy / mpp * w.labelScale;
        if (radius > 10) {
          canvas.drawCircle(
            p,
            radius,
            Paint()
              ..color = const Color(0xFF2563EB)
                  .withValues(alpha: stale ? 0.07 : 0.14),
          );
          canvas.drawCircle(
            p,
            radius,
            Paint()
              ..color = const Color(0xFF2563EB)
                  .withValues(alpha: stale ? 0.24 : 0.47)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.5,
          );
        }
      }
      final heading = w.headingDeg;
      if (heading != null) {
        final a1 = (heading - 28) * math.pi / 180;
        final a2 = (heading + 28) * math.pi / 180;
        const len = 34.0;
        final path = Path()
          ..moveTo(p.dx, p.dy)
          ..lineTo(p.dx + math.sin(a1) * len, p.dy - math.cos(a1) * len)
          ..lineTo(p.dx + math.sin(a2) * len, p.dy - math.cos(a2) * len)
          ..close();
        canvas.drawPath(
          path,
          Paint()
            ..color = const Color(0xFF2563EB)
                .withValues(alpha: stale ? 0.14 : 0.27),
        );
      }
      canvas.drawCircle(
        p + const Offset(0, 1.5),
        9,
        Paint()..color = Colors.black26,
      );
      canvas.drawCircle(p, 9, Paint()..color = Colors.white);
      canvas.drawCircle(
        p,
        6.5,
        Paint()
          ..color = const Color(0xFF2563EB).withValues(alpha: stale ? 0.43 : 1),
      );
    }

    // Centre crosshair.
    final cc = Offset(size.width / 2, centerY);
    final cross = Paint()
      ..color = const Color(0xFF475569).withValues(alpha: 0.55)
      ..strokeWidth = 1.5;
    canvas.drawLine(cc + const Offset(-8, 0), cc + const Offset(8, 0), cross);
    canvas.drawLine(cc + const Offset(0, -8), cc + const Offset(0, 8), cross);

    // Required OpenStreetMap attribution pill, lifted clear of the
    // undo pill while that is shown.
    const text = '© OpenStreetMap contributors';
    final tp = TextPainter(
      text: const TextSpan(
        text: text,
        style: TextStyle(fontSize: 10.5, color: Color(0xFF334155)),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final bottom = size.height - (w.attributionLifted ? 148 : 80);
    final pill = RRect.fromRectAndRadius(
      Rect.fromLTWH(12, bottom - 20, tp.width + 16, 20),
      const Radius.circular(10),
    );
    canvas.drawRRect(
      pill,
      Paint()..color = Colors.white.withValues(alpha: 0.82),
    );
    tp.paint(canvas, Offset(20, bottom - 20 + (20 - tp.height) / 2));
  }

  bool _drawParent(
    Canvas canvas,
    int tz,
    int x,
    int y,
    Rect dest,
    Paint paint,
  ) {
    for (var up = 1; up <= 3 && tz - up >= 0; up++) {
      final pz = tz - up;
      final px = x >> up;
      final py = y >> up;
      final img = w.tiles.tile(pz, px, py);
      if (img == null) continue;
      final div = (1 << up).toDouble();
      final srcSize = img.width / div;
      final src = Rect.fromLTWH(
        (x - (px << up)) * srcSize,
        (y - (py << up)) * srcSize,
        srcSize,
        srcSize,
      );
      canvas.drawImageRect(img, src, dest, paint);
      return true;
    }
    return false;
  }

  void _drawPin(Canvas canvas, Offset p, bool selected) {
    canvas.drawOval(
      Rect.fromCenter(center: p, width: 14, height: 6),
      Paint()..color = Colors.black26,
    );
    if (selected) {
      canvas.drawCircle(
        p + const Offset(0, -14),
        15,
        Paint()
          ..color = const Color(0xFFF97316)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5,
      );
    }
    final path = Path()
      ..moveTo(p.dx, p.dy)
      ..quadraticBezierTo(p.dx - 10, p.dy - 12, p.dx - 10, p.dy - 18)
      ..arcToPoint(
        Offset(p.dx + 10, p.dy - 18),
        radius: const Radius.circular(10),
        clockwise: true,
      )
      ..quadraticBezierTo(p.dx + 10, p.dy - 12, p.dx, p.dy)
      ..close();
    canvas.drawPath(path, Paint()..color = const Color(0xFFDC2626));
    canvas.drawCircle(
      p + const Offset(0, -18),
      4,
      Paint()..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(_MapPainter old) => true;
}
