/// EstimatorMode.graphEkf — EKF whose BLE measurement comes from a
/// graph-constrained localiser instead of the beacon centroid.
///
/// The centroid jumps when a beacon on the path is dead: the loudest working
/// beacon may be in a parallel corridor. The localiser keeps a probability over
/// candidate positions every ~1 m along the waypoint graph and, once per tick:
///   predict  moves probability along graph edges only (as far as the steps
///            taken, biased toward the heading; a small spread when standing),
///   measure  scores each candidate by path loss (phone level solved per
///            candidate, Student-t residuals) plus a bounded "near a loud
///            beacon" mixture term,
///   absence  penalises candidates next to beacons heard earlier (alive) but
///            silent now. Dead beacons are never heard, so they cost nothing.
/// Its local mean (kept near the previous estimate unless clearly beaten) is
/// the EKF measurement, with the noise level chosen from the localiser spread.
///
/// Line-for-line port of iway_fusion/graph_ekf.py.
import 'dart:math' as math;
import 'dart:typed_data';

import 'ble_core.dart';
import 'building.dart';
import 'config.dart';
import 'filters.dart';
import 'geometry.dart';
import 'network.dart';
import 'types.dart';

double _log10(double x) => math.log(x) / math.ln10;

/// Candidate positions along one floor's waypoint graph, with neighbour lists
/// (by path distance, up to glReachM) in CSR form: for state s the neighbours
/// are nbIdx[nbStart[s] .. nbStart[s+1]) (sorted by index).
class GraphFloorStates {
  final List<double> xs = [];
  final List<double> ys = [];
  late final int n;
  late final Int32List nbStart;
  late final Int32List nbIdx;
  late final Float64List nbDistM;
  late final Float64List nbDir;
  late final Uint8List nbLocal;
  int maxDegree = 0;
  final List<String> bnames = [];
  final Map<String, int> bindex = {};
  final List<double> bx = [];
  final List<double> by = [];
  late final List<List<int>> near;

  /// Segments of the subdivided graph: adj[s] = connected points, adjLen[s] = lengths (px).
  late final List<List<int>> adj;
  late final List<List<double>> adjLen;

  GraphFloorStates(FloorMap fm, Map<String, Beacon> beacons, FusionConfig cfg) {
    final net = FloorNetwork(fm, cfg);
    xs.addAll(net.xs);
    ys.addAll(net.ys);
    final adjV = net.adj, adjW = net.adjLen;
    n = xs.length;
    adj = adjV;
    adjLen = adjW;

    // Dijkstra from every state, bounded by reach.
    final reach = cfg.px(cfg.glReachM);
    final localPx = cfg.px(cfg.glLocalM);
    final mpp = cfg.mPerPx;
    final start = <int>[0];
    final idx = <int>[];
    final dist = <double>[];
    final dir = <double>[];
    final loc = <int>[];
    for (var s = 0; s < n; s++) {
      final best = <int, double>{s: 0.0};
      final heap = PairHeap()..push(0.0, s);
      while (!heap.isEmpty) {
        final d = heap.topD, u = heap.topV;
        heap.pop();
        if (d > best[u]!) continue;
        final nv = adjV[u], nw = adjW[u];
        for (var k = 0; k < nv.length; k++) {
          final v = nv[k];
          final nd = d + nw[k];
          if (nd <= reach && nd < (best[v] ?? 1e18)) {
            best[v] = nd;
            heap.push(nd, v);
          }
        }
      }
      final keys = best.keys.toList()..sort();
      for (final v in keys) {
        final d = best[v]!;
        idx.add(v);
        dist.add(d * mpp);
        dir.add(math.atan2(xs[v] - xs[s], -(ys[v] - ys[s])));
        loc.add(d <= localPx ? 1 : 0);
      }
      maxDegree = math.max(maxDegree, keys.length);
      start.add(idx.length);
    }
    nbStart = Int32List.fromList(start);
    nbIdx = Int32List.fromList(idx);
    nbDistM = Float64List.fromList(dist);
    nbDir = Float64List.fromList(dir);
    nbLocal = Uint8List.fromList(loc);

    // Beacons on this floor and which lie within the absence radius of each state.
    for (final b in beacons.values) {
      if (b.floor != fm.floor) continue;
      bindex[b.name] = bnames.length;
      bnames.add(b.name);
      bx.add(b.x);
      by.add(b.y);
    }
    final rAbs = cfg.px(cfg.glAbsenceRadiusM);
    final r2 = rAbs * rAbs;
    near = [for (var s = 0; s < n; s++) <int>[]];
    for (var k = 0; k < bnames.length; k++) {
      final bxk = bx[k], byk = by[k];
      for (var s = 0; s < n; s++) {
        final dx = xs[s] - bxk, dy = ys[s] - byk;
        if (dx * dx + dy * dy <= r2) near[s].add(k);
      }
    }
  }
}

/// The probability over graph candidates. Owned by [GraphEkfFilter].
class GraphLocalizer {
  final FusionConfig cfg;
  final BuildingMap? map;
  final BleCore core;
  final Map<String, Beacon> beacons;
  final Map<int, GraphFloorStates?> _floors = {};
  GraphFloorStates? fs;
  Float64List p = Float64List(0);
  int? floor;
  double x = 0, y = 0;
  double? sigPx;
  int? _sEst;
  int _steps = 0;
  double? _heading;
  double _hsig = math.pi;
  late double levelDbm; // phone RSSI at 1 m
  late double levelSigmaDb;
  final List<double> _peaks = [];
  Float64List _w = Float64List(0);

  GraphLocalizer(this.cfg, this.map, this.core, this.beacons) {
    levelDbm = cfg.glLevelDbm;
    levelSigmaDb = cfg.glLevelSigmaDb;
  }

  bool get active => fs != null;

  GraphFloorStates? _floorStates(int f) {
    if (!_floors.containsKey(f)) {
      final fm = map?.floor(f);
      _floors[f] = (fm != null && fm.graph.nodes.isNotEmpty) ? GraphFloorStates(fm, beacons, cfg) : null;
    }
    return _floors[f];
  }

  // ── events ────────────────────────────────────────────────────────────────
  void reset(double x, double y, int floor, double now) {
    this.floor = floor;
    _sEst = null;
    fs = _floorStates(floor);
    this.x = x;
    this.y = y;
    sigPx = null;
    final f = fs;
    if (f == null) return; // no graph on this floor: follow the BLE fix
    // prior around the BLE fix (after a floor change: the connector beacon), not
    // the whole floor, so the first estimate starts where the BLE core puts the user
    final q = _blob(x, y);
    final u = cfg.glInitUniform / f.n;
    p = Float64List(f.n);
    for (var s = 0; s < f.n; s++) {
      p[s] = (1.0 - cfg.glInitUniform) * q[s] + u;
    }
    if (_w.length < f.maxDegree) _w = Float64List(f.maxDegree);
    _measure(now);
    _estimate();
  }

  /// Normalised Gaussian (glInitSigmaM) over the states around (x, y).
  Float64List _blob(double x, double y) {
    final f = fs!;
    final inv = 1.0 / cfg.px(cfg.glInitSigmaM);
    final q = Float64List(f.n);
    var tot = 0.0;
    for (var s = 0; s < f.n; s++) {
      final dx = (f.xs[s] - x) * inv, dy = (f.ys[s] - y) * inv;
      final v = math.exp(-0.5 * (dx * dx + dy * dy));
      q[s] = v;
      tot += v;
    }
    if (tot <= 0.0) return q..fillRange(0, f.n, 1.0 / f.n);
    for (var s = 0; s < f.n; s++) {
      q[s] = q[s] / tot;
    }
    return q;
  }

  /// Mix a little probability around the BLE fix back in (recovers a wrong start
  /// or a lost track; weak enough that a dead-beacon jump of the fix needs evidence).
  void _inject(double x, double y, double w) {
    final q = _blob(x, y);
    for (var s = 0; s < fs!.n; s++) {
      p[s] = (1.0 - w) * p[s] + w * q[s];
    }
  }

  void onStep(double? heading, double sigma) {
    _steps += 1;
    if (heading != null) {
      _heading = heading;
      _hsig = sigma;
    } else {
      _hsig = math.pi; // heading unknown: don't bias motion
    }
  }

  /// One tick; [fix] null = no BLE this tick (predict only).
  void update(double now, double dt, BleFix? fix) {
    if (fs == null) {
      if (fix != null) {
        x = fix.x;
        y = fix.y;
      }
      return;
    }
    _predict(dt);
    if (fix != null && cfg.glInject > 0.0) _inject(fix.x, fix.y, cfg.glInject);
    if (fix != null) _measure(now);
    _estimate();
  }

  /// At a crossing the phone is ~1 m (plus mounting height) from the beacon,
  /// so the median crossing peak gives the phone's level.
  void onCrossing(double peakRssi) {
    if (!cfg.glLearnLevel) return;
    _peaks.add(peakRssi);
    final from = math.max(0, _peaks.length - cfg.glLevelPeaks);
    final pk = _peaks.sublist(from)..sort();
    if (pk.length >= cfg.glLevelMinCrossings) {
      final d = math.sqrt(1.0 + cfg.glBeaconHeightM * cfg.glBeaconHeightM);
      levelDbm = pk[pk.length ~/ 2] + 10.0 * cfg.glPathLossN * _log10(d);
      levelSigmaDb = math.max(cfg.glLevelSigmaMinDb, cfg.glLevelSigmaDb - pk.length);
    }
  }

  // ── model ─────────────────────────────────────────────────────────────────
  void _predict(double dt) {
    final f = fs!;
    dt = math.max(dt, 1e-3);
    final steps = _steps;
    _steps = 0;
    final h = _heading;
    final useHeading = steps > 0 && h != null && _hsig < radians(cfg.glHeadingGateDeg);
    var ds = 0.0;
    double sig;
    if (steps > 0) {
      ds = steps * cfg.stepLengthM;
      sig = cfg.glMoveSigmaM + cfg.glMoveSigmaFrac * ds;
    } else {
      sig = cfg.glStillSigmaM + cfg.glStillSigmaPerS * dt;
    }
    final kappa = cfg.glHeadingKappa;
    final out = Float64List(f.n);
    final w = _w;
    for (var s = 0; s < f.n; s++) {
      final ps = p[s];
      if (ps == 0.0) continue;
      final a = f.nbStart[s], b = f.nbStart[s + 1];
      var tot = 0.0;
      for (var e = a; e < b; e++) {
        final d = f.nbDistM[e];
        double v;
        if (steps > 0) {
          final z = (d - ds) / sig;
          v = math.exp(-0.5 * z * z);
          if (useHeading && d > 1e-6) v *= math.exp(kappa * (math.cos(f.nbDir[e] - h!) - 1.0));
        } else {
          final z = d / sig;
          v = math.exp(-0.5 * z * z);
        }
        w[e - a] = v;
        tot += v;
      }
      if (tot <= 0.0) {
        out[s] += ps; // nothing reachable that far: stay
        continue;
      }
      final k = ps / tot;
      for (var e = a; e < b; e++) {
        out[f.nbIdx[e]] += w[e - a] * k;
      }
    }
    final eps = cfg.glRecovery;
    final u = eps / f.n;
    for (var s = 0; s < f.n; s++) {
      out[s] = (1.0 - eps) * out[s] + u;
    }
    p = out;
  }

  void _measure(double now) {
    final f = fs!;
    final agg = core.window(now, core.win);
    final names = <String>[];
    final levels = <double>[];
    final ranging = <double>[];
    final order = <int>[];
    agg.forEach((name, a) {
      if (!f.bindex.containsKey(name)) return;
      order.add(names.length);
      names.add(name);
      levels.add(a.recent); // recency-decayed level: ranks fresh beacons first
      ranging.add(cfg.glRangeWithDecayed ? a.recent : a.level); // decay is for ranking, not distance
    });
    stableSort<int>(order, (i, j) => levels[j].compareTo(levels[i]));
    final kk = math.min(order.length, cfg.glTopK);
    if (kk == 0) return;
    final bxs = Float64List(kk), bys = Float64List(kk), o = Float64List(kk);
    for (var j = 0; j < kk; j++) {
      final bk = f.bindex[names[order[j]]]!;
      bxs[j] = f.bx[bk];
      bys[j] = f.by[bk];
      o[j] = ranging[order[j]];
    }
    final mpp = cfg.mPerPx;
    final h2 = cfg.glBeaconHeightM * cfg.glBeaconHeightM;
    final usePl = cfg.glModel == 'pathloss' || cfg.glModel == 'both';
    final useMix = cfg.glModel == 'mixture' || cfg.glModel == 'both';

    // path loss: per-beacon noise (weaker = noisier) and weights
    final n10 = 10.0 * cfg.glPathLossN;
    final sb = Float64List(kk), wb = Float64List(kk);
    var swb = 0.0;
    for (var j = 0; j < kk; j++) {
      sb[j] = cfg.glSigmaDb + cfg.glSigmaWeakSlope * math.max(0.0, cfg.glSigmaWeakFromDbm - o[j]);
      wb[j] = 1.0 / (sb[j] * sb[j]);
      swb += wb[j];
    }
    final a0 = levelDbm;
    final wA = 1.0 / (levelSigmaDb * levelSigmaDb);
    final nu = cfg.glStudentNu;
    final halfNu1 = 0.5 * (nu + 1.0);
    // mixture: softmax over levels
    var om = o[0];
    for (var j = 0; j < kk; j++) {
      om = math.max(om, o[j]);
    }
    final mw = Float64List(kk);
    var msum = 0.0;
    for (var j = 0; j < kk; j++) {
      mw[j] = math.exp((o[j] - om) / cfg.glMixTempDb);
      msum += mw[j];
    }
    for (var j = 0; j < kk; j++) {
      mw[j] = mw[j] / msum;
    }
    final invMs = 1.0 / cfg.glMixSigmaM;
    final fl = cfg.glMixFloor;

    // absence: alive (heard this session) beacons on this floor, silent in the window
    final silent = List<bool>.filled(f.bnames.length, false);
    var anySilent = false;
    for (var k = 0; k < f.bnames.length; k++) {
      final nm = f.bnames[k];
      if (core.everHeard(nm) && !agg.containsKey(nm)) {
        silent[k] = true;
        anySilent = true;
      }
    }
    // silence only means something when scans are frequent: scale by reads in the window
    var reads = 0;
    for (final a in agg.values) {
      reads += a.n;
    }
    final nats = cfg.glAbsenceNats * math.min(1.0, reads / cfg.glAbsenceFullReads);

    final temper = cfg.glTemper;
    final lp = Float64List(f.n);
    final resid = Float64List(kk), dh = Float64List(kk);
    var best = -1e300;
    for (var s = 0; s < f.n; s++) {
      final sx = f.xs[s], sy = f.ys[s];
      for (var j = 0; j < kk; j++) {
        final dx = sx - bxs[j], dy = sy - bys[j];
        dh[j] = math.sqrt(dx * dx + dy * dy) * mpp;
      }
      var ll = 0.0;
      if (usePl) {
        var num = a0 * wA;
        for (var j = 0; j < kk; j++) {
          final r = o[j] + n10 * _log10(math.sqrt(dh[j] * dh[j] + h2));
          resid[j] = r;
          num += r * wb[j];
        }
        final aS = num / (swb + wA);
        var rho = 0.0;
        for (var j = 0; j < kk; j++) {
          final u = (resid[j] - aS) / sb[j];
          rho += halfNu1 * math.log(1.0 + u * u / nu);
        }
        ll -= rho + 0.5 * (aS - a0) * (aS - a0) * wA;
      }
      if (useMix) {
        var l = 0.0;
        for (var j = 0; j < kk; j++) {
          final z = dh[j] * invMs;
          l += mw[j] * math.exp(-0.5 * z * z);
        }
        ll += math.log((1.0 - fl) * l + fl);
      }
      if (anySilent) {
        var cnt = 0;
        for (final k in f.near[s]) {
          if (silent[k]) cnt += 1;
        }
        ll -= nats * cnt;
      }
      final v = math.log(p[s] + 1e-300) + temper * ll;
      lp[s] = v;
      if (v > best) best = v;
    }
    var tot = 0.0;
    for (var s = 0; s < f.n; s++) {
      final v = math.exp(lp[s] - best);
      lp[s] = v;
      tot += v;
    }
    for (var s = 0; s < f.n; s++) {
      lp[s] = lp[s] / tot;
    }
    p = lp;
  }

  double _regionMass(int s) {
    final f = fs!;
    var m = 0.0;
    for (var e = f.nbStart[s]; e < f.nbStart[s + 1]; e++) {
      if (f.nbLocal[e] == 1) m += p[f.nbIdx[e]];
    }
    return m;
  }

  void _estimate() {
    final f = fs!;
    var s = 0;
    for (var i = 1; i < f.n; i++) {
      if (p[i] > p[s]) s = i;
    }
    final prev = _sEst;
    if (prev != null && prev < f.n && cfg.glSticky > 0) {
      final a = f.nbStart[prev], b = f.nbStart[prev + 1];
      var sLoc = f.nbIdx[a];
      for (var e = a + 1; e < b; e++) {
        if (p[f.nbIdx[e]] > p[sLoc]) sLoc = f.nbIdx[e];
      }
      if (_regionMass(sLoc) >= cfg.glSticky * _regionMass(s)) s = sLoc;
    }
    _sEst = s;
    var sw = 0.0, sx = 0.0, sy = 0.0;
    for (var e = f.nbStart[s]; e < f.nbStart[s + 1]; e++) {
      if (f.nbLocal[e] == 1) {
        final v = f.nbIdx[e];
        sw += p[v];
        sx += p[v] * f.xs[v];
        sy += p[v] * f.ys[v];
      }
    }
    if (sw > 0) {
      x = sx / sw;
      y = sy / sw;
    } else {
      x = f.xs[s];
      y = f.ys[s];
    }
    var v2 = 0.0;
    for (var i = 0; i < f.n; i++) {
      final dx = f.xs[i] - x, dy = f.ys[i] - y;
      v2 += p[i] * (dx * dx + dy * dy);
    }
    sigPx = math.sqrt(v2);
  }
}

/// Steps + heading EKF, measured by the graph localiser. The engine matches its
/// position onto the walkable network (network.dart) and the EKF continues from
/// the matched point.
class GraphEkfFilter extends EkfFilter {
  final GraphLocalizer graph;
  double _now = 0.0;

  GraphEkfFilter(FusionConfig cfg, BuildingMap? map, BleCore core, Map<String, Beacon> beacons)
      : graph = GraphLocalizer(cfg, map, core, beacons),
        super(cfg, map);

  /// Position to match onto the network: the localiser's estimate
  /// (or the EKF with glMatchInput == 'ekf').
  @override
  List<double> networkInput() {
    if (graph.active && cfg.glMatchInput == 'graph') return [graph.x, graph.y];
    return [s[0], s[1]];
  }

  BleFix _pseudoFix(BleFix fix) {
    String conf;
    final sp = graph.sigPx;
    if (sp == null) {
      conf = 'medium';
    } else {
      final sigM = sp * cfg.mPerPx;
      conf = sigM < cfg.glSigmaHighM ? 'high' : (sigM < cfg.glSigmaMediumM ? 'medium' : 'low');
    }
    return BleFix(fix.t, graph.x, graph.y, graph.x, graph.y, fix.floor, fix.floorChanged, conf,
        fix.nBeacons, fix.topBeacon, fix.topRssi, fix.walking);
  }

  @override
  void beginTick(double now) => _now = now;

  @override
  void reset(double x, double y, int floor, double? heading) {
    graph.reset(x, y, floor, _now);
    super.reset(graph.x, graph.y, floor, heading);
  }

  @override
  void predictStep(double? heading, double sigma) {
    graph.onStep(heading, sigma);
    super.predictStep(heading, sigma);
  }

  @override
  void updateBle(BleFix fix, double dt, bool walking) {
    graph.update(fix.t, dt, fix);
    super.updateBle(graph.active ? _pseudoFix(fix) : fix, dt, walking);
  }

  @override
  void onNoFix(double now, double dt, bool walking) => graph.update(now, dt, null);

  @override
  void onCrossing(double peakRssi) => graph.onCrossing(peakRssi);
}
