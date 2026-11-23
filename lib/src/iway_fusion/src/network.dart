/// Walkable-network output for every estimator (port of network.py).
///
/// People walk along the waypoint graph, so each estimator's position is
/// matched onto it once per tick by [NetworkMatcher], in real time:
///   reach    only graph positions within (walking speed x dt x slack + margin)
///            of the previous point, by path distance, are candidates: no jumps
///            to another corridor, no faster than the user walks (at least
///            nmWalkMinMps while walking, since pedometers under-count);
///   choose   lowest cost = distance to the raw estimate
///            + |moved - expected from speed| x weight
///            + a penalty for entering a short dead-end branch (door stub)
///              unless already on it;
///   correct  if a point elsewhere fits clearly better (nmCatchupGapM) for
///            nmCatchupTicks ticks, travel there along the network at nmCatchupMps;
///            if one fits far better (nmJumpGapM) for nmJumpTicks ticks: jump.
///            The first ticks after a start / floor change are free.
import 'dart:math' as math;

import 'building.dart';
import 'config.dart';
import 'geometry.dart';

/// Min-heap of (distance, node), ordered like Python tuples.
class PairHeap {
  final List<double> _d = [];
  final List<int> _v = [];

  bool get isEmpty => _d.isEmpty;
  double get topD => _d[0];
  int get topV => _v[0];

  bool _less(int i, int j) => _d[i] < _d[j] || (_d[i] == _d[j] && _v[i] < _v[j]);

  void _swap(int i, int j) {
    final td = _d[i], tv = _v[i];
    _d[i] = _d[j];
    _v[i] = _v[j];
    _d[j] = td;
    _v[j] = tv;
  }

  void push(double dist, int node) {
    _d.add(dist);
    _v.add(node);
    var i = _d.length - 1;
    while (i > 0) {
      final p = (i - 1) >> 1;
      if (!_less(i, p)) break;
      _swap(i, p);
      i = p;
    }
  }

  /// Removes the smallest entry; read it from [topD] / [topV] first.
  void pop() {
    final last = _d.length - 1;
    _swap(0, last);
    _d.removeLast();
    _v.removeLast();
    var i = 0;
    final n = _d.length;
    while (true) {
      final l = 2 * i + 1, r = l + 1;
      var m = i;
      if (l < n && _less(l, m)) m = l;
      if (r < n && _less(r, m)) m = r;
      if (m == i) break;
      _swap(i, m);
      i = m;
    }
  }
}

/// One floor's waypoint graph, subdivided every glSpacingM, with short
/// dead-end branches ("spurs") marked: spur[s] is a spur id or -1.
class FloorNetwork {
  final List<double> xs = [];
  final List<double> ys = [];
  final List<List<int>> adj = [];
  final List<List<double>> adjLen = [];
  late final List<int> spur;

  int get n => xs.length;

  FloorNetwork(FloorMap fm, FusionConfig cfg) {
    final g = fm.graph;
    final spacing = cfg.px(cfg.glSpacingM);
    for (final p in g.nodes) {
      xs.add(p[0]);
      ys.add(p[1]);
      adj.add(<int>[]);
      adjLen.add(<double>[]);
    }
    void link(int a, int b, double d) {
      adj[a].add(b);
      adjLen[a].add(d);
      adj[b].add(a);
      adjLen[b].add(d);
    }

    for (final e in g.edges) {
      final i = e[0], j = e[1];
      final ax = g.nodes[i][0], ay = g.nodes[i][1];
      final bx = g.nodes[j][0], by = g.nodes[j][1];
      final len = math.sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay));
      final nseg = math.max(1, (len / spacing + 0.5).floor());
      final seg = len / nseg;
      var prev = i;
      for (var k = 1; k < nseg; k++) {
        final t = k / nseg;
        xs.add(ax + (bx - ax) * t);
        ys.add(ay + (by - ay) * t);
        adj.add(<int>[]);
        adjLen.add(<double>[]);
        final cur = xs.length - 1;
        link(prev, cur, seg);
        prev = cur;
      }
      link(prev, j, seg);
    }

    // spurs: from a dead end through degree-2 points to a junction, short enough
    spur = List<int>.filled(xs.length, -1);
    final maxPx = cfg.px(cfg.nmSpurMaxM);
    var sid = 0;
    for (var s = 0; s < xs.length; s++) {
      if (adj[s].length != 1) continue;
      final chain = <int>[s];
      var prev = s, cur = adj[s][0];
      var length = adjLen[s][0];
      while (adj[cur].length == 2 && length <= maxPx) {
        chain.add(cur);
        final k = adj[cur][0] != prev ? 0 : 1;
        length += adjLen[cur][k];
        prev = cur;
        cur = adj[cur][k];
      }
      if (adj[cur].length >= 3 && length <= maxPx) {
        for (final v in chain) {
          spur[v] = sid;
        }
        sid += 1;
      }
    }
  }

  int segSpur(int a, int b) => spur[a] >= 0 ? spur[a] : spur[b];

  /// Nearest point to (x, y) on a non-spur segment (a corridor, not a door
  /// stub), if within [maxPx]; else null.
  List<double>? anchor(double x, double y, double maxPx) {
    var bestD = maxPx * maxPx;
    List<double>? best;
    for (var u = 0; u < n; u++) {
      final ax = xs[u], ay = ys[u];
      for (final v in adj[u]) {
        if (v < u || segSpur(u, v) >= 0) continue;
        final dx = xs[v] - ax, dy = ys[v] - ay;
        final l2 = dx * dx + dy * dy;
        final t = l2 <= 0.0 ? 0.0 : math.max(0.0, math.min(1.0, ((x - ax) * dx + (y - ay) * dy) / l2));
        final qx = ax + t * dx, qy = ay + t * dy;
        final d2 = (x - qx) * (x - qx) + (y - qy) * (y - qy);
        if (d2 <= bestD) {
          bestD = d2;
          best = [qx, qy];
        }
      }
    }
    return best;
  }
}

class _Cand {
  double cost = 0, t = 0, qx = 0, qy = 0, d = 0;
  int u = -1, v = -1;
}

/// Keeps one estimator's output on the walkable network (see the library doc).
class NetworkMatcher {
  final FusionConfig cfg;
  final BuildingMap? map;
  final Map<int, FloorNetwork?> nets; // shared FloorNetwork cache
  int? floor;
  FloorNetwork? net;
  int a = -1, b = -1; // current segment (a, b) and fraction f from a
  double f = 0.0;
  double x = 0.0, y = 0.0;
  int _free = 0;
  int _far = 0; // ticks a point elsewhere fit clearly better (catch-up)
  int _jfar = 0; // ... far better (jump)

  NetworkMatcher(this.cfg, this.map, [Map<int, FloorNetwork?>? nets]) : nets = nets ?? {};

  void reset() {
    floor = null;
    net = null;
    a = -1;
    b = -1;
    f = 0.0;
    x = 0.0;
    y = 0.0;
    _free = 0;
    _far = 0;
    _jfar = 0;
  }

  FloorNetwork? network(int fl) {
    if (!nets.containsKey(fl)) {
      final fm = map?.floor(fl);
      nets[fl] = (fm != null && fm.graph.nodes.isNotEmpty) ? FloorNetwork(fm, cfg) : null;
    }
    return nets[fl];
  }

  // projection result (avoids allocating per candidate)
  double _pt = 0, _pqx = 0, _pqy = 0, _pd = 0;

  void _proj(int u, int v, double px, double py, double tlo, double thi) {
    final n = net!;
    final ax = n.xs[u], ay = n.ys[u];
    final dx = n.xs[v] - ax, dy = n.ys[v] - ay;
    final l2 = dx * dx + dy * dy;
    var t = l2 <= 0.0 ? 0.0 : ((px - ax) * dx + (py - ay) * dy) / l2;
    t = math.max(tlo, math.min(thi, t));
    final qx = ax + t * dx, qy = ay + t * dy;
    final ex = px - qx, ey = py - qy;
    _pt = t;
    _pqx = qx;
    _pqy = qy;
    _pd = math.sqrt(ex * ex + ey * ey);
  }

  /// Best point anywhere on the floor (distance + spur penalty).
  _Cand _global(double px, double py) {
    final n = net!;
    final pen = cfg.px(cfg.nmSpurPenaltyM);
    final best = _Cand();
    var have = false;
    for (var u = 0; u < n.n; u++) {
      for (final v in n.adj[u]) {
        if (v < u) continue;
        _proj(u, v, px, py, 0.0, 1.0);
        final cost = _pd + (n.segSpur(u, v) >= 0 ? pen : 0.0);
        if (!have || cost < best.cost) {
          have = true;
          best
            ..cost = cost
            ..u = u
            ..v = v
            ..t = _pt
            ..qx = _pqx
            ..qy = _pqy
            ..d = _pd;
        }
      }
    }
    return best;
  }

  void _set(_Cand c) {
    a = c.u;
    b = c.v;
    f = c.t;
    x = c.qx;
    y = c.qy;
  }

  /// Raw estimator position (px) -> position on the network (px).
  /// [speedMps]: walking speed from recent steps; [walking]: a step came recently.
  List<double> match(double rx, double ry, int fl, double speedMps, double dt, bool walking,
      [bool arriving = false]) {
    final c = cfg;
    if (fl != floor) {
      floor = fl;
      net = network(fl);
      a = -1;
    }
    final n = net;
    if (n == null) {
      x = rx;
      y = ry;
      return [rx, ry];
    }
    if (a < 0) {
      // start / floor change
      _set(_global(rx, ry));
      _free = c.nmFreeTicks;
      _far = 0;
      _jfar = 0;
      return [x, y];
    }
    if (_free > 0) {
      // still settling: no reach bound
      _free -= 1;
      _set(_global(rx, ry));
      return [x, y];
    }

    dt = math.max(dt, 1e-3);
    double stepPx, reach, w;
    if (walking) {
      stepPx = c.px(speedMps * dt);
      reach = math.max(stepPx * c.nmStepSlack, c.px(c.nmWalkMinMps * dt)) + c.px(c.nmMarginM);
      w = c.nmMotionWeight;
    } else {
      // standing: ignore small wobble
      final ex = rx - x, ey = ry - y;
      final db = c.px(c.nmStillDeadbandM);
      if (ex * ex + ey * ey <= db * db) {
        _far = 0;
        _jfar = 0;
        return [x, y];
      }
      stepPx = 0.0;
      reach = c.px(c.nmStillReachM);
      w = c.nmStillWeight;
    }
    reach = math.min(reach, c.px(c.nmMaxSpeedMps * dt + c.nmMarginM));
    if (_far >= c.nmCatchupTicks) reach = math.max(reach, c.px(c.nmCatchupMps * dt + c.nmMarginM));
    final pen = c.px(c.nmSpurPenaltyM);
    final curSpur = n.segSpur(a, b);
    // just off a lift / escalator (direction unknown): keep to the corridor
    var turnPen = 0.0, cdx = 0.0, cdy = 0.0, cl = 0.0;
    if (arriving && curSpur < 0 && _far < c.nmCatchupTicks) {
      turnPen = c.px(c.nmArrivalTurnPenaltyM);
      cdx = n.xs[b] - n.xs[a];
      cdy = n.ys[b] - n.ys[a];
      cl = math.sqrt(cdx * cdx + cdy * cdy);
      if (cl <= 0.0) turnPen = 0.0;
    }

    // bounded Dijkstra from the current point (on segment a-b at fraction f)
    final sa = a, sb = b;
    var lab = 0.0;
    for (var k = 0; k < n.adj[sa].length; k++) {
      if (n.adj[sa][k] == sb) lab = n.adjLen[sa][k];
    }
    final bestD = <int, double>{sa: f * lab};
    bestD[sb] = (1.0 - f) * lab;
    final heap = PairHeap()
      ..push(bestD[sa]!, sa)
      ..push(bestD[sb]!, sb);
    final done = <int>[];
    while (!heap.isEmpty) {
      final d = heap.topD, u = heap.topV;
      heap.pop();
      if (d > bestD[u]! || d > reach) continue;
      done.add(u);
      for (var k = 0; k < n.adj[u].length; k++) {
        final v = n.adj[u][k];
        final nd = d + n.adjLen[u][k];
        if (nd <= reach && nd < (bestD[v] ?? 1e18)) {
          bestD[v] = nd;
          heap.push(nd, v);
        }
      }
    }

    // candidates: the current segment, then every segment leaving a reached point
    final best = _Cand();
    var have = false;
    void consider(int u, int v, double moved) {
      final sp = n.segSpur(u, v);
      var cost = _pd + ((sp >= 0 && sp != curSpur) ? pen : 0.0) + w * (moved - stepPx).abs();
      if (turnPen > 0.0) {
        final ux = n.xs[v] - n.xs[u], uy = n.ys[v] - n.ys[u];
        final ul = math.sqrt(ux * ux + uy * uy);
        if (ul > 0.0 && (ux * cdx + uy * cdy).abs() < 0.7071 * ul * cl) cost += turnPen;
      }
      if (!have || cost < best.cost) {
        have = true;
        best
          ..cost = cost
          ..u = u
          ..v = v
          ..t = _pt
          ..qx = _pqx
          ..qy = _pqy
          ..d = _pd;
      }
    }

    if (lab > 0.0) {
      final span = reach / lab;
      _proj(sa, sb, rx, ry, math.max(0.0, f - span), math.min(1.0, f + span));
      consider(sa, sb, (_pt - f).abs() * lab);
    }
    for (final u in done) {
      final du = bestD[u]!;
      for (var k = 0; k < n.adj[u].length; k++) {
        final v = n.adj[u][k];
        if ((u == sa && v == sb) || (u == sb && v == sa)) continue;
        final l = n.adjLen[u][k];
        if (l <= 0.0) continue;
        final thi = math.min(1.0, (reach - du) / l);
        _proj(u, v, rx, ry, 0.0, thi);
        consider(u, v, du + _pt * l);
      }
    }

    // the reachable network can't explain the estimate: travel there fast after
    // nmJumpTicks ticks, jump after twice as many
    final gapC = c.px(c.nmCatchupGapM), gapJ = c.px(c.nmJumpGapM);
    if (best.d > gapC) {
      final g = _global(rx, ry);
      final diff = best.d - g.cost;
      _far = diff > gapC ? _far + 1 : 0;
      _jfar = diff > gapJ ? _jfar + 1 : 0;
      if (_jfar >= c.nmJumpTicks) {
        _far = 0;
        _jfar = 0;
        _set(g);
        return [x, y];
      }
    } else {
      _far = 0;
      _jfar = 0;
    }
    _set(best);
    return [x, y];
  }
}

class _Hyp {
  int a, b, hid, spur;
  double f, x, y, j;
  _Hyp(this.a, this.b, this.f, this.x, this.y, this.j, this.hid, this.spur);
}

class _Search {
  final Map<int, double> dist;
  final Map<int, int> prev;
  final List<int> done;
  final double lab;
  _Search(this.dist, this.prev, this.done, this.lab);
}

/// Multi-hypothesis map matching, real time (`nmMethod == 'mht'`); port of
/// network.py MultiMatcher. Keeps up to nmHyp positions on the network (both
/// corridors after a fork, two parallel corridors), each with a running cost in
/// nats (position, motion, branch penalties) that fades by nmForget per tick.
/// The best point anywhere on the floor joins as a new hypothesis at
/// nmGlobalNats extra cost. The output follows a target hypothesis with
/// hysteresis (nmSwitchNats) and travels to a new one along the network at
/// nmCatchupMps; only an unconnected corridor is crossed directly, and only
/// when nmJumpNats better.
class MultiMatcher extends NetworkMatcher {
  List<_Hyp> hyps = [];
  int _dispId = -1;
  int _nextId = 0;
  double _sinceJump = 1e9; // seconds since the last unconnected crossing
  double _mlo = 0.0, _mhi = 0.0;

  MultiMatcher(FusionConfig cfg, BuildingMap? map, [Map<int, FloorNetwork?>? nets]) : super(cfg, map, nets);

  @override
  void reset() {
    super.reset();
    hyps = [];
    _dispId = -1;
    _nextId = 0;
    _sinceJump = 1e9;
  }

  int _newId() => ++_nextId;

  void _setP(int sa, int sb, double sf, double sx, double sy) {
    a = sa;
    b = sb;
    f = sf;
    x = sx;
    y = sy;
  }

  double _obs(double dPx) {
    final z = dPx * cfg.mPerPx / cfg.nmObsSigmaM;
    return z <= 2.0 ? 0.5 * z * z : 2.0 * z - 2.0;
  }

  double _mot(double movedPx) {
    final e = movedPx < _mlo ? _mlo - movedPx : (movedPx > _mhi ? movedPx - _mhi : 0.0);
    final z = e * cfg.mPerPx / cfg.nmMoveSigmaM;
    return 0.5 * z * z;
  }

  _Search _dijkstra(int sa, int sb, double sf, double limit) {
    final n = net!;
    var lab = 0.0;
    for (var k = 0; k < n.adj[sa].length; k++) {
      if (n.adj[sa][k] == sb) lab = n.adjLen[sa][k];
    }
    final dist = <int, double>{sa: sf * lab};
    dist[sb] = (1.0 - sf) * lab;
    final prev = <int, int>{sa: -1};
    prev[sb] = -1;
    final h = PairHeap()
      ..push(dist[sa]!, sa)
      ..push(dist[sb]!, sb);
    final done = <int>[];
    while (!h.isEmpty) {
      final d = h.topD, u = h.topV;
      h.pop();
      if (d > dist[u]! || d > limit) continue;
      done.add(u);
      for (var k = 0; k < n.adj[u].length; k++) {
        final v = n.adj[u][k];
        final nd = d + n.adjLen[u][k];
        if (nd <= limit && nd < (dist[v] ?? 1e18)) {
          dist[v] = nd;
          prev[v] = u;
          h.push(nd, v);
        }
      }
    }
    return _Search(dist, prev, done, lab);
  }

  void _start(double px, double py) {
    final n = net!;
    final pts = <List<double>>[]; // [d, u, v, t, qx, qy]
    for (var u = 0; u < n.n; u++) {
      for (final v in n.adj[u]) {
        if (v < u) continue;
        _proj(u, v, px, py, 0.0, 1.0);
        pts.add([_pd, u.toDouble(), v.toDouble(), _pt, _pqx, _pqy]);
      }
    }
    stableSort<List<double>>(pts, (p, q) => p[0].compareTo(q[0]));
    final span = cfg.px(cfg.nmStartSpanM), merge = cfg.px(cfg.nmMergeM);
    final out = <List<double>>[];
    for (final p in pts) {
      if (p[0] > pts[0][0] + span || out.length >= cfg.nmHyp) break;
      var ok = true;
      for (final q in out) {
        final dx = p[4] - q[4], dy = p[5] - q[5];
        if (dx * dx + dy * dy < merge * merge) {
          ok = false;
          break;
        }
      }
      if (ok) out.add(p);
    }
    hyps = [
      for (final p in out)
        _Hyp(p[1].toInt(), p[2].toInt(), p[3], p[4], p[5], _obs(p[0]), _newId(),
            n.segSpur(p[1].toInt(), p[2].toInt()))
    ];
    final h0 = hyps[0];
    _dispId = h0.hid;
    _setP(h0.a, h0.b, h0.f, h0.x, h0.y);
  }

  @override
  List<double> match(double rx, double ry, int fl, double speedMps, double dt, bool walking,
      [bool arriving = false]) {
    final c = cfg;
    if (fl != floor) {
      floor = fl;
      net = network(fl);
      a = -1;
    }
    final n = net;
    if (n == null) {
      x = rx;
      y = ry;
      return [rx, ry];
    }
    if (a < 0) {
      _start(rx, ry); // start / floor change
      _free = c.nmFreeTicks;
      return [x, y];
    }
    if (_free > 0) {
      _free -= 1; // still settling: no reach bound
      _start(rx, ry);
      return [x, y];
    }
    dt = math.max(dt, 1e-3);
    _sinceJump += dt;
    double stepPx, reach;
    if (walking) {
      stepPx = c.px(speedMps * dt);
      reach = math.max(stepPx * c.nmStepSlack, c.px(c.nmWalkMinMps * dt)) + c.px(c.nmMarginM);
    } else {
      final ex = rx - x, ey = ry - y, db = c.px(c.nmStillDeadbandM);
      if (ex * ex + ey * ey <= db * db) return [x, y]; // standing: ignore small wobble
      stepPx = 0.0;
      reach = c.px(c.nmStillReachM);
    }
    reach = math.min(reach, c.px(c.nmMaxSpeedMps * dt + c.nmMarginM));
    if (walking) {
      _mlo = stepPx * c.nmMoveLo;
      _mhi = math.max(stepPx * c.nmStepSlack, c.px(c.nmWalkMinMps * dt));
    } else {
      _mlo = 0.0;
      _mhi = 0.0;
    }

    // 1. every hypothesis moves within reach
    final kids = <_Hyp>[];
    for (final h in hyps) {
      final s = _dijkstra(h.a, h.b, h.f, reach);
      var turnPen = 0.0, cdx = 0.0, cdy = 0.0, cl = 0.0;
      if (arriving && h.spur < 0) {
        cdx = n.xs[h.b] - n.xs[h.a];
        cdy = n.ys[h.b] - n.ys[h.a];
        cl = math.sqrt(cdx * cdx + cdy * cdy);
        if (cl > 0.0) turnPen = c.nmArrivalNats;
      }
      final base = h.j * c.nmForget;
      if (s.lab > 0.0) {
        final span = reach / s.lab;
        _proj(h.a, h.b, rx, ry, math.max(0.0, h.f - span), math.min(1.0, h.f + span));
        kids.add(_Hyp(h.a, h.b, _pt, _pqx, _pqy, base + _obs(_pd) + _mot((_pt - h.f).abs() * s.lab), h.hid,
            h.spur));
      }
      for (final u in s.done) {
        final du = s.dist[u]!;
        for (var k = 0; k < n.adj[u].length; k++) {
          final v = n.adj[u][k];
          if ((u == h.a && v == h.b) || (u == h.b && v == h.a)) continue;
          final len = n.adjLen[u][k];
          if (len <= 0.0) continue;
          _proj(u, v, rx, ry, 0.0, math.min(1.0, (reach - du) / len));
          final sp = n.segSpur(u, v);
          var j = base + _obs(_pd) + _mot(du + _pt * len);
          if (sp >= 0 && sp != h.spur) j += c.nmSpurNats;
          if (turnPen > 0.0) {
            final ux = n.xs[v] - n.xs[u], uy = n.ys[v] - n.ys[u];
            final ul = math.sqrt(ux * ux + uy * uy);
            if (ul > 0.0 && (ux * cdx + uy * cdy).abs() < 0.7071 * ul * cl) j += turnPen;
          }
          kids.add(_Hyp(u, v, _pt, _pqx, _pqy, j, h.hid, sp));
        }
      }
    }

    // 2. the best point anywhere on the floor, as a new hypothesis
    var jmin = double.infinity;
    for (final k in kids) {
      if (k.j < jmin) jmin = k.j;
    }
    final g = _global(rx, ry);
    final gsp = n.segSpur(g.u, g.v);
    kids.add(_Hyp(g.u, g.v, g.t, g.qx, g.qy,
        jmin + c.nmGlobalNats + _obs(g.cost - (gsp >= 0 ? c.px(c.nmSpurPenaltyM) : 0.0)), _newId(), gsp));

    // 3. merge nearby, keep the best nmHyp
    stableSort<_Hyp>(kids, (p, q) => p.j.compareTo(q.j));
    final merge = c.px(c.nmMergeM);
    final keep = <_Hyp>[];
    for (final k in kids) {
      var ok = true;
      for (final q in keep) {
        final dx = k.x - q.x, dy = k.y - q.y;
        if (dx * dx + dy * dy < merge * merge) {
          ok = false;
          break;
        }
      }
      if (ok) {
        keep.add(k);
        if (keep.length >= c.nmHyp) break;
      }
    }
    final j0 = keep[0].j;
    hyps = keep.where((k) => k.j - j0 <= c.nmPruneNats).toList();
    for (final k in hyps) {
      k.j -= j0;
    }

    // 4. output follows a target hypothesis (hysteresis), along the network
    final best0 = hyps[0];
    _Hyp? cur;
    for (final k in hyps) {
      if (k.hid == _dispId) {
        cur = k;
        break;
      }
    }
    var tgt = (cur != null && cur.j - best0.j < c.nmSwitchNats) ? cur : best0;
    final ex = tgt.x - x, ey = tgt.y - y;
    final euclid = math.sqrt(ex * ex + ey * ey);
    final limit = 3.0 * euclid + c.px(5.0);
    final s = _dijkstra(a, b, f, limit);
    var lb = 0.0;
    for (var k = 0; k < n.adj[tgt.a].length; k++) {
      if (n.adj[tgt.a][k] == tgt.b) lb = n.adjLen[tgt.a][k];
    }
    double? total;
    var end = -2;
    void opt(double d, int e) {
      if (total == null || d < total! || (d == total && e < end)) {
        total = d;
        end = e;
      }
    }

    if (tgt.a == a && tgt.b == b) {
      opt((tgt.f - f).abs() * s.lab, -2);
    } else if (tgt.a == b && tgt.b == a) {
      opt(((1.0 - tgt.f) - f).abs() * s.lab, -2);
    }
    final da = s.dist[tgt.a], dbb = s.dist[tgt.b];
    if (da != null) opt(da + tgt.f * lb, tgt.a);
    if (dbb != null) opt(dbb + (1.0 - tgt.f) * lb, tgt.b);
    if (total == null || total! > limit) {
      // another corridor, not connected nearby: cross only when sure
      final cu = cur;
      final need = c.nmJumpNats * (_sinceJump < c.nmRejumpS ? c.nmRejumpFactor : 1.0); // no flip-flop
      if (cu != null && !identical(tgt, cu) && cu.j - best0.j < need) {
        final fx = cu.x - x, fy = cu.y - y, lim = c.px(c.nmMaxSpeedMps * dt + c.nmMarginM);
        if (fx * fx + fy * fy <= lim * lim) _setP(cu.a, cu.b, cu.f, cu.x, cu.y);
        return [x, y];
      }
      _dispId = tgt.hid;
      _sinceJump = 0.0;
      _setP(tgt.a, tgt.b, tgt.f, tgt.x, tgt.y);
      return [x, y];
    }
    _dispId = tgt.hid;
    final move = math.max(reach, c.px(c.nmCatchupMps * dt + c.nmMarginM));
    if (total! <= move) {
      _setP(tgt.a, tgt.b, tgt.f, tgt.x, tgt.y);
      return [x, y];
    }
    // walk `move` along: current point -> ... -> end node -> target
    final nodes = <int>[];
    if (end >= 0) {
      var u = end;
      while (u != -1) {
        nodes.add(u);
        u = s.prev[u] ?? -1;
      }
    }
    final rev = nodes.reversed.toList();
    final pts = <List<double>>[
      [x, y, a.toDouble(), b.toDouble()]
    ];
    for (final u in rev) {
      pts.add([n.xs[u], n.ys[u], u.toDouble(), u.toDouble()]);
    }
    pts.add([tgt.x, tgt.y, tgt.a.toDouble(), tgt.b.toDouble()]);
    var left = move;
    for (var i = 1; i < pts.length; i++) {
      final x0 = pts[i - 1][0], y0 = pts[i - 1][1], x1 = pts[i][0], y1 = pts[i][1];
      final seg = math.sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
      if (seg >= left && seg > 0.0) {
        final r = left / seg;
        final nx = x0 + (x1 - x0) * r, ny = y0 + (y1 - y0) * r;
        int sa, sb;
        if (i == 1) {
          sa = a;
          sb = b;
        } else if (i == pts.length - 1) {
          sa = tgt.a;
          sb = tgt.b;
        } else {
          sa = pts[i - 1][2].toInt();
          sb = pts[i][2].toInt();
        }
        _proj(sa, sb, nx, ny, 0.0, 1.0);
        _setP(sa, sb, _pt, _pqx, _pqy);
        return [x, y];
      }
      left -= seg;
    }
    _setP(tgt.a, tgt.b, tgt.f, tgt.x, tgt.y);
    return [x, y];
  }
}
