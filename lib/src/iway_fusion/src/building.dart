/// Building model from the Iwayplus GeoJSON (pixel coords in `coordinnatesLocal`).
///
/// Per floor:
///   * [FloorGrid] — walkability bitmap (1 byte per cell). O(1) lookups,
///     wall-crossing tests by ray-marching, nearest-walkable search.
///   * [NavGraph]  — waypoint graph from `masterGraph`, bucket-indexed for
///     nearest-edge queries (snap + heading alignment).
///   * connectors  — lift / escalator / stair nodes (floor-change seeding).
///
/// Walkable = inside Boundary − obstacles (Wall, Piller, Non Walkable, Restricted)
///            + nav-graph edges carved in, then flood-filled from graph nodes.
///
/// Building the grid for a large venue takes a few hundred ms; in Flutter run
/// `BuildingMap.fromGeojson` in an isolate (e.g. `compute`) at venue load.
import 'dart:math' as math;
import 'dart:typed_data';

import 'config.dart';
import 'geometry.dart';
import 'types.dart';

class FloorGrid {
  final double x0, y0, res;
  final int w, h;
  final Uint8List data; // 1 = walkable

  FloorGrid(this.x0, this.y0, this.w, this.h, this.res) : data = Uint8List(w * h);

  int _cx(double x) => ((x - x0) / res).truncate();
  int _cy(double y) => ((y - y0) / res).truncate();

  int cellAt(int cx, int cy) =>
      (cx >= 0 && cx < w && cy >= 0 && cy < h) ? data[cy * w + cx] : 0;

  void setCell(int cx, int cy, int v) {
    if (cx >= 0 && cx < w && cy >= 0 && cy < h) data[cy * w + cx] = v;
  }

  bool isWalkable(double x, double y) => cellAt(_cx(x), _cy(y)) == 1;

  bool segmentClear(double ax, double ay, double bx, double by) {
    final n = (hypot(bx - ax, by - ay) / (0.5 * res)).truncate() + 1;
    for (var i = 0; i <= n; i++) {
      final t = i / n;
      if (!isWalkable(ax + (bx - ax) * t, ay + (by - ay) * t)) return false;
    }
    return true;
  }

  /// Furthest walkable point along a->b before the first blocked cell.
  List<double> lastClearPoint(double ax, double ay, double bx, double by) {
    final n = (hypot(bx - ax, by - ay) / (0.5 * res)).truncate() + 1;
    var px = ax, py = ay;
    for (var i = 1; i <= n; i++) {
      final t = i / n;
      final x = ax + (bx - ax) * t, y = ay + (by - ay) * t;
      if (!isWalkable(x, y)) break;
      px = x;
      py = y;
    }
    return [px, py];
  }

  List<double> nearestWalkable(double x, double y, [double maxRPx = 40.0]) {
    if (isWalkable(x, y)) return [x, y];
    final cx = _cx(x), cy = _cy(y);
    final rmax = (maxRPx / res).truncate();
    for (var r = 1; r <= rmax; r++) {
      int? bx, by;
      var bestD = 1e18;
      for (var dx = -r; dx <= r; dx++) {
        final dys = dx.abs() != r ? <int>[-r, r] : [for (var k = -r; k <= r; k++) k];
        for (final dy in dys) {
          if (cellAt(cx + dx, cy + dy) == 1) {
            final d = (dx * dx + dy * dy).toDouble();
            if (d < bestD) {
              bx = cx + dx;
              by = cy + dy;
              bestD = d;
            }
          }
        }
      }
      if (bx != null && by != null) {
        return [x0 + (bx + 0.5) * res, y0 + (by + 0.5) * res];
      }
    }
    return [x, y];
  }

  /// Scan-line fill at cell centres + outline, so thin walls stay closed.
  void fillPolygon(List<List<double>> ring, int v) {
    if (ring.length < 3) return;
    var ymin = double.infinity, ymax = -double.infinity;
    for (final p in ring) {
      ymin = math.min(ymin, p[1]);
      ymax = math.max(ymax, p[1]);
    }
    final cy0 = math.max(0, ((ymin - y0) / res).truncate());
    final cy1 = math.min(h - 1, ((ymax - y0) / res).truncate());
    final n = ring.length;
    for (var cy = cy0; cy <= cy1; cy++) {
      final yc = y0 + (cy + 0.5) * res;
      final xs = <double>[];
      for (var i = 0; i < n; i++) {
        final ax = ring[i][0], ay = ring[i][1];
        final bx = ring[(i + 1) % n][0], by = ring[(i + 1) % n][1];
        if ((ay <= yc && yc < by) || (by <= yc && yc < ay)) {
          xs.add(ax + (yc - ay) * (bx - ax) / (by - ay));
        }
      }
      xs.sort();
      for (var k = 0; k + 1 < xs.length; k += 2) {
        final c0 = math.max(0, ((xs[k] - x0) / res - 0.5).ceil());
        final c1 = math.min(w - 1, ((xs[k + 1] - x0) / res - 0.5).floor());
        final row = cy * w;
        for (var cx = c0; cx <= c1; cx++) {
          data[row + cx] = v;
        }
      }
    }
    for (var i = 0; i < n; i++) {
      drawLine(ring[i], ring[(i + 1) % n], v);
    }
  }

  void drawLine(List<double> a, List<double> b, int v, [int halfWidth = 0]) {
    final steps = (hypot(b[0] - a[0], b[1] - a[1]) / (0.5 * res)).truncate() + 1;
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      final cx = _cx(a[0] + (b[0] - a[0]) * t), cy = _cy(a[1] + (b[1] - a[1]) * t);
      for (var ox = -halfWidth; ox <= halfWidth; ox++) {
        for (var oy = -halfWidth; oy <= halfWidth; oy++) {
          setCell(cx + ox, cy + oy, v);
        }
      }
    }
  }

  /// Flood-fill from seeds; cells not reached become non-walkable.
  void keepReachable(List<List<double>> seeds) {
    final seen = Uint8List(w * h);
    final queue = Int32List(w * h);
    var head = 0, tail = 0;
    for (final s in seeds) {
      final cx = _cx(s[0]), cy = _cy(s[1]);
      if (cellAt(cx, cy) == 1 && seen[cy * w + cx] == 0) {
        seen[cy * w + cx] = 1;
        queue[tail++] = cy * w + cx;
      }
    }
    while (head < tail) {
      final i = queue[head++];
      final cx = i % w, cy = i ~/ w;
      void visit(int j) {
        if (seen[j] == 0 && data[j] == 1) {
          seen[j] = 1;
          queue[tail++] = j;
        }
      }

      if (cx + 1 < w) visit(i + 1);
      if (cx > 0) visit(i - 1);
      if (cy + 1 < h) visit(i + w);
      if (cy > 0) visit(i - w);
    }
    for (var i = 0; i < w * h; i++) {
      if (seen[i] == 0) data[i] = 0;
    }
  }
}

class NavGraph {
  static const double bucket = 16.0;
  final List<List<double>> nodes = [];
  List<List<int>> edges = [];
  final Map<String, int> _index = {};
  final Map<int, List<int>> _buckets = {};

  static int _key(int gx, int gy) => gx * 100003 + gy;

  int addNode(double x, double y) {
    final k = '${x.round()},${y.round()}';
    final existing = _index[k];
    if (existing != null) return existing;
    _index[k] = nodes.length;
    nodes.add([x, y]);
    return nodes.length - 1;
  }

  void addEdge(int i, int j) {
    if (i != j) edges.add([math.min(i, j), math.max(i, j)]);
  }

  void finalise() {
    final seen = <int>{};
    final uniq = <List<int>>[];
    for (final e in edges) {
      final k = e[0] * 1000003 + e[1];
      if (seen.add(k)) uniq.add(e);
    }
    uniq.sort((a, b) => a[0] != b[0] ? a[0].compareTo(b[0]) : a[1].compareTo(b[1]));
    edges = uniq;
    for (var ei = 0; ei < edges.length; ei++) {
      final a = nodes[edges[ei][0]], b = nodes[edges[ei][1]];
      final gx0 = (math.min(a[0], b[0]) / bucket).floor(), gx1 = (math.max(a[0], b[0]) / bucket).floor();
      final gy0 = (math.min(a[1], b[1]) / bucket).floor(), gy1 = (math.max(a[1], b[1]) / bucket).floor();
      for (var gx = gx0; gx <= gx1; gx++) {
        for (var gy = gy0; gy <= gy1; gy++) {
          (_buckets[_key(gx, gy)] ??= <int>[]).add(ei);
        }
      }
    }
  }

  Iterable<int> _near(double x, double y, double maxD) sync* {
    final r = (maxD / bucket).floor() + 1;
    final gx = (x / bucket).floor(), gy = (y / bucket).floor();
    final seen = <int>{};
    for (var ix = gx - r; ix <= gx + r; ix++) {
      for (var iy = gy - r; iy <= gy + r; iy++) {
        final l = _buckets[_key(ix, iy)];
        if (l == null) continue;
        for (final ei in l) {
          if (seen.add(ei)) yield ei;
        }
      }
    }
  }

  /// [qx, qy, distance, edgeHeading] or null.
  List<double>? nearestEdge(double x, double y, double maxD) {
    List<double>? best;
    for (final ei in _near(x, y, maxD)) {
      final a = nodes[edges[ei][0]], b = nodes[edges[ei][1]];
      final q = projectOnSegment(x, y, a[0], a[1], b[0], b[1]);
      if (q[2] <= maxD && (best == null || q[2] < best[2])) {
        best = [q[0], q[1], q[2], headingOf(b[0] - a[0], b[1] - a[1])];
      }
    }
    return best;
  }

  /// [[distance, edgeHeading], ...] for edges within maxD.
  List<List<double>> edgesNear(double x, double y, double maxD) {
    final out = <List<double>>[];
    for (final ei in _near(x, y, maxD)) {
      final a = nodes[edges[ei][0]], b = nodes[edges[ei][1]];
      if (hypot(b[0] - a[0], b[1] - a[1]) < 1.0) continue;
      final d = projectOnSegment(x, y, a[0], a[1], b[0], b[1])[2];
      if (d <= maxD) out.add([d, headingOf(b[0] - a[0], b[1] - a[1])]);
    }
    return out;
  }
}

class Connector {
  final double x, y;
  final String name, kind;
  const Connector(this.x, this.y, this.name, this.kind);
}

class FloorMap {
  final int floor;
  FloorGrid? grid;
  final NavGraph graph = NavGraph();
  final List<Connector> connectors = [];
  double? peakValley;
  final List<List<List<double>>> obstacles = [];
  final List<List<List<double>>> boundary = [];
  final List<List<List<double>>> rooms = [];

  FloorMap(this.floor);
}

List<List<double>>? _outerRing(Object? local) {
  if (local is! List || local.isEmpty) return null;
  final first = local[0];
  final List ring = (first is List && first.isNotEmpty && first[0] is List) ? first : local;
  if (ring.length < 3 || ring[0] is! List) return null;
  return [
    for (final p in ring) [toDouble((p as List)[0]), toDouble(p[1])]
  ];
}

class BuildingMap {
  final Map<int, FloorMap> floors = {};

  FloorMap? floor(int f) => floors[f];

  bool isWalkable(double x, double y, int f) {
    final g = floors[f]?.grid;
    return g == null ? true : g.isWalkable(x, y);
  }

  bool segmentClear(double x0, double y0, double x1, double y1, int f) {
    final g = floors[f]?.grid;
    return g == null ? true : g.segmentClear(x0, y0, x1, y1);
  }

  /// Stop a step at the wall instead of walking through it.
  List<double> constrainStep(double x0, double y0, double x1, double y1, int f) {
    final g = floors[f]?.grid;
    if (g == null || g.segmentClear(x0, y0, x1, y1)) return [x1, y1];
    if (!g.isWalkable(x0, y0)) return g.nearestWalkable(x1, y1);
    return g.lastClearPoint(x0, y0, x1, y1);
  }

  List<double> nearestWalkable(double x, double y, int f, [double maxRPx = 40.0]) {
    final g = floors[f]?.grid;
    return g == null ? [x, y] : g.nearestWalkable(x, y, maxRPx);
  }

  List<double>? snap(double x, double y, int f, double maxDPx) {
    final fm = floors[f];
    if (fm == null) return null;
    final e = fm.graph.nearestEdge(x, y, maxDPx);
    return e == null ? null : [e[0], e[1]];
  }

  /// Pull heading toward the closest-in-angle nearby corridor direction.
  double alignHeading(double x, double y, int f, double h, double radiusPx, double maxRad,
      double weight) {
    final fm = floors[f];
    if (fm == null) return h;
    double? best;
    var bestErr = maxRad;
    for (final e in fm.graph.edgesNear(x, y, radiusPx)) {
      for (final cand in [e[1], e[1] + math.pi]) {
        final err = wrapPi(cand - h).abs();
        if (err < bestErr) {
          best = cand;
          bestErr = err;
        }
      }
    }
    return best == null ? h : wrapPi(h + weight * wrapPi(best - h));
  }

  /// floor -> names of beacons near any lift / escalator / stair node.
  Map<int, Set<String>> connectorBeacons(Map<String, Beacon> beacons, double radiusPx) {
    final out = <int, Set<String>>{};
    for (final b in beacons.values) {
      final fm = floors[b.floor];
      if (fm == null) continue;
      for (final c in fm.connectors) {
        if (hypot(b.x - c.x, b.y - c.y) <= radiusPx) {
          (out[b.floor] ??= <String>{}).add(b.name);
          break;
        }
      }
    }
    return out;
  }

  /// Build from the decoded Iwayplus building JSON (`jsonDecode(geojsonString)`).
  static BuildingMap fromGeojson(Map<String, dynamic> data, [FusionConfig? config]) {
    final cfg = config ?? FusionConfig();
    final bm = BuildingMap();
    final obstacleTypes = cfg.obstacleTypes.toSet();
    FloorMap fmFor(Object? level) {
      final lv = toInt(level);
      return bm.floors[lv] ??= FloorMap(lv);
    }

    final elements = (data['mappingElements'] ?? data['features'] ?? const []) as List;
    for (final feat in elements) {
      if (feat is! Map) continue;
      final props = (feat['properties'] ?? const {}) as Map;
      final geom = (feat['geometry'] ?? const {}) as Map;
      if (props['level'] == null || geom['type'] != 'Polygon') continue;
      final ring = _outerRing(geom['coordinnatesLocal'] ?? geom['coordinatesLocal']);
      if (ring == null) continue;
      final fm = fmFor(props['level']);
      final typ = props['type'];
      if (typ == 'Boundary') {
        fm.boundary.add(ring);
      } else if (obstacleTypes.contains(typ) || props['shapeType'] == 'Wall') {
        fm.obstacles.add(ring);
      } else if (typ == 'Room' || typ == 'Corridor') {
        fm.rooms.add(ring);
      }
    }

    final mg = (data['masterGraph'] ?? const {}) as Map;
    mg.forEach((key, nbrs) {
      final p = (key as String).split(',');
      if (p.length < 4) return;
      final x = double.parse(p[1]), y = double.parse(p[2]);
      final f = int.parse(p[3]);
      final fm = fmFor(f);
      final i = fm.graph.addNode(x, y);
      for (final nk in (nbrs as List? ?? const [])) {
        final q = (nk as String).split(',');
        if (q.length >= 4 && int.parse(q[3]) == f) {
          fm.graph.addEdge(i, fm.graph.addNode(double.parse(q[1]), double.parse(q[2])));
        }
      }
    });

    for (final k in const ['liftNodes', 'escalatorNodes', 'stairsNodes', 'rampNodes']) {
      for (final s in (data[k] as List? ?? const [])) {
        final p = s.toString().split(',');
        if (p.length >= 4) {
          fmFor(int.parse(p[3])).connectors.add(
              Connector(double.parse(p[1]), double.parse(p[2]), p.length > 6 ? p[6] : k, k));
        }
      }
    }

    for (final fc in (data['floorConfigs'] as List? ?? const [])) {
      if (fc is Map && fc['floorNumber'] != null && fc['peakValley'] != null) {
        fmFor(fc['floorNumber']).peakValley = toDouble(fc['peakValley']);
      }
    }

    for (final fm in bm.floors.values) {
      fm.graph.finalise();
      _buildGrid(fm, cfg.gridResPx);
    }
    return bm;
  }

  static void _buildGrid(FloorMap fm, double res) {
    final pts = <List<double>>[
      for (final r in [...fm.boundary, ...fm.obstacles]) ...r,
      ...fm.graph.nodes,
    ];
    if (pts.isEmpty) return;
    var minX = double.infinity, minY = double.infinity;
    var maxX = -double.infinity, maxY = -double.infinity;
    for (final p in pts) {
      minX = math.min(minX, p[0]);
      minY = math.min(minY, p[1]);
      maxX = math.max(maxX, p[0]);
      maxY = math.max(maxY, p[1]);
    }
    final x0 = minX - 4, y0 = minY - 4;
    final w = ((maxX + 4 - x0) / res).truncate() + 1;
    final h = ((maxY + 4 - y0) / res).truncate() + 1;
    final g = FloorGrid(x0, y0, w, h, res);
    if (fm.boundary.isNotEmpty) {
      for (final ring in fm.boundary) {
        g.fillPolygon(ring, 1);
      }
    } else {
      g.data.fillRange(0, g.data.length, 1);
    }
    for (final ring in fm.obstacles) {
      g.fillPolygon(ring, 0);
    }
    for (final e in fm.graph.edges) {
      g.drawLine(fm.graph.nodes[e[0]], fm.graph.nodes[e[1]], 1, 1);
    }
    if (fm.graph.nodes.isNotEmpty) g.keepReachable(fm.graph.nodes);
    fm.grid = g;
  }
}
