/// The estimator back-ends behind one interface (graphEkf lives in graph_ekf.dart):
///
///     reset(x, y, floor, heading)          (re)initialise at a position
///     predictStep(heading, sigma)          one detected step
///     updateBle(fix, dt, walking)          one BLE fix per tick
///     state() -> [x, y, heading?, sigmaPx?]
import 'dart:math' as math;
import 'dart:typed_data';

import 'ble_core.dart';
import 'building.dart';
import 'config.dart';
import 'geometry.dart';
import 'graph_ekf.dart';
import 'types.dart';

/// x, y (px), heading (rad, null = unknown), sigma (px, null = n/a).
class FilterState {
  final double x, y;
  final double? heading, sigmaPx;
  const FilterState(this.x, this.y, this.heading, this.sigmaPx);
}

abstract class EstimatorFilter {
  final FusionConfig cfg;
  final BuildingMap? map;
  bool ready = false;
  int floor = 0;
  bool noPdr = false; // set by the engine: the phone reports no steps at all

  EstimatorFilter(this.cfg, this.map);

  void reset(double x, double y, int floor, double? heading);
  void predictStep(double? heading, double sigma);
  void updateBle(BleFix fix, double dt, bool walking);
  FilterState state();

  /// Called at the start of every tick (before reset / updateBle).
  void beginTick(double now) {}

  /// Position the engine matches onto the walkable network.
  List<double> networkInput() {
    final st = state();
    return [st.x, st.y];
  }

  /// Continue from this (network-matched) position. Default: ignore.
  void setPosition(double x, double y) {}

  /// A tick without a BLE fix (scan gap).
  void onNoFix(double now, double dt, bool walking) {}

  /// A beacon crossing was detected with this peak RSSI.
  void onCrossing(double peakRssi) {}

  /// [x, y, hit] where hit = 1 if the step was stopped at a wall.
  List<double> constrain(double x0, double y0, double x1, double y1) {
    final m = map;
    if (m == null) return [x1, y1, 0.0];
    final p = m.constrainStep(x0, y0, x1, y1, floor);
    return [p[0], p[1], (p[0] != x1 || p[1] != y1) ? 1.0 : 0.0];
  }

  static EstimatorFilter create(EstimatorMode mode, FusionConfig cfg, BuildingMap? map,
      BleCore core, Map<String, Beacon> beacons) {
    if (mode == EstimatorMode.graphEkf) return GraphEkfFilter(cfg, map, core, beacons);
    if (mode == EstimatorMode.ble) return BleOnlyFilter(cfg, map);
    if (mode == EstimatorMode.fused) return ComplementaryFilter(cfg, map);
    if (mode == EstimatorMode.ekf) return EkfFilter(cfg, map);
    return ParticleFilter(cfg, map);
  }
}

// ── BLE only ─────────────────────────────────────────────────────────────────

class BleOnlyFilter extends EstimatorFilter {
  double x = 0, y = 0;
  BleOnlyFilter(super.cfg, super.map);

  @override
  void reset(double x, double y, int floor, double? heading) {
    this.x = x;
    this.y = y;
    this.floor = floor;
    ready = true;
  }

  @override
  void predictStep(double? heading, double sigma) {}

  @override
  void updateBle(BleFix fix, double dt, bool walking) {
    x = fix.x;
    y = fix.y;
    floor = fix.floor;
  }

  @override
  FilterState state() => FilterState(x, y, null, null);
}

// ── Complementary (BLE-anchored PDR) ─────────────────────────────────────────

class ComplementaryFilter extends EstimatorFilter {
  double x = 0, y = 0, t = 0;
  double? h;
  BleFix? _anchor;
  ComplementaryFilter(super.cfg, super.map);

  @override
  void setPosition(double x, double y) {
    this.x = x;
    this.y = y;
  }

  @override
  void reset(double x, double y, int floor, double? heading) {
    this.x = x;
    this.y = y;
    this.floor = floor;
    h = heading;
    _anchor = null;
    t = 0.0;
    ready = true;
  }

  @override
  void predictStep(double? heading, double sigma) {
    if (heading != null) h = heading;
    final hh = h;
    if (hh == null) return;
    final len = cfg.px(cfg.stepLengthM);
    final dx = math.sin(hh) * len, dy = -math.cos(hh) * len;
    final p = constrain(x, y, x + dx, y + dy);
    var px = p[0], py = p[1];
    final a = _anchor;
    if (a != null) {
      final age = t - a.t;
      if (age <= cfg.cfAnchorMaxAgeS) {
        final scale = a.confidence == 'high' ? 1.0 : (a.confidence == 'medium' ? 0.6 : 0.3);
        final alpha = cfg.cfPullAlpha * scale * (1.0 - age / cfg.cfAnchorMaxAgeS);
        var vx = a.x - px, vy = a.y - py;
        final d = hypot(vx, vy);
        final cap = cfg.px(cfg.cfMaxPullM);
        if (d > cap) {
          vx = vx * cap / d;
          vy = vy * cap / d;
        }
        px = px + alpha * vx;
        py = py + alpha * vy;
      }
    }
    x = px;
    y = py;
  }

  @override
  void updateBle(BleFix fix, double dt, bool walking) {
    t = fix.t;
    _anchor = fix;
    final far = cfg.px(cfg.reanchorDriftM);
    if (hypot(fix.x - x, fix.y - y) > far && hypot(fix.rawX - x, fix.rawY - y) > far) {
      x = walking ? fix.rawX : fix.x;
      y = walking ? fix.rawY : fix.y;
    } else if (!walking) {
      final a = noPdr ? cfg.cfPullAlpha : cfg.cfStaticAlpha; // no pedometer: BLE carries the motion
      x += a * (fix.x - x);
      y += a * (fix.y - y);
    }
  }

  @override
  FilterState state() => FilterState(x, y, h, null);
}

// ── EKF ──────────────────────────────────────────────────────────────────────

/// x ** 2 the way Python computes it (C pow), so results match the reference.
double sq(double x) => math.pow(x, 2).toDouble();

List<List<double>> _matmul(List<List<double>> a, List<List<double>> b) {
  final n = a.length, m = b[0].length, k = b.length;
  final out = <List<double>>[];
  for (var i = 0; i < n; i++) {
    final row = List<double>.filled(m, 0.0);
    for (var j = 0; j < m; j++) {
      var acc = 0.0;
      for (var q = 0; q < k; q++) {
        acc += a[i][q] * b[q][j];
      }
      row[j] = acc;
    }
    out.add(row);
  }
  return out;
}

List<List<double>> _t(List<List<double>> a) => [
      for (var j = 0; j < a[0].length; j++) [for (var i = 0; i < a.length; i++) a[i][j]]
    ];

class EkfFilter extends EstimatorFilter {
  /// State [x, y, heading, stepScale].
  List<double> s = [0, 0, 0, 1];
  List<List<double>> P = [];
  bool hasHeading = false;
  int _outliers = 0;
  EkfFilter(super.cfg, super.map);

  @override
  void setPosition(double x, double y) {
    s[0] = x;
    s[1] = y;
  }

  @override
  void reset(double x, double y, int floor, double? heading) {
    final s2 = sq(cfg.px(cfg.ekfBleSigmaM));
    final h0 = heading != null ? math.pi / 4 : math.pi;
    s = [x, y, heading ?? 0.0, 1.0];
    P = [
      [s2, 0, 0, 0],
      [0, s2, 0, 0],
      [0, 0, sq(h0), 0],
      [0, 0, 0, sq(0.15)],
    ];
    hasHeading = heading != null;
    this.floor = floor;
    ready = true;
    _outliers = 0;
  }

  void _update(List<List<double>> H, List<double> innov, List<List<double>> R) {
    final hp = _matmul(H, P);
    var S = _matmul(hp, _t(H));
    S = [
      for (var i = 0; i < R.length; i++) [for (var j = 0; j < R.length; j++) S[i][j] + R[i][j]]
    ];
    List<List<double>> si;
    if (S.length == 1) {
      si = [
        [1.0 / S[0][0]]
      ];
    } else {
      final det = S[0][0] * S[1][1] - S[0][1] * S[1][0];
      si = [
        [S[1][1] / det, -S[0][1] / det],
        [-S[1][0] / det, S[0][0] / det],
      ];
    }
    final K = _matmul(_matmul(P, _t(H)), si); // 4 x m
    final ns = List<double>.filled(4, 0.0);
    for (var i = 0; i < 4; i++) {
      var acc = 0.0;
      for (var j = 0; j < innov.length; j++) {
        acc += K[i][j] * innov[j];
      }
      ns[i] = s[i] + acc;
    }
    s = ns;
    final kh = _matmul(K, H);
    final ikh = [
      for (var i = 0; i < 4; i++) [for (var j = 0; j < 4; j++) (i == j ? 1.0 : 0.0) - kh[i][j]]
    ];
    final a = _matmul(_matmul(ikh, P), _t(ikh));
    final b = _matmul(_matmul(K, R), _t(K));
    P = [
      for (var i = 0; i < 4; i++) [for (var j = 0; j < 4; j++) a[i][j] + b[i][j]]
    ]; // Joseph form
    s[2] = wrapPi(s[2]);
    s[3] = math.min(cfg.ekfScaleMax, math.max(cfg.ekfScaleMin, s[3]));
  }

  @override
  void predictStep(double? heading, double sigma) {
    if (heading != null) {
      if (!hasHeading) {
        s[2] = heading;
        P[2][2] = sq(sigma);
        hasHeading = true;
      } else {
        _update([
          [0, 0, 1, 0]
        ], [
          wrapPi(heading - s[2])
        ], [
          [sq(sigma)]
        ]);
      }
    }
    final qp = sq(cfg.px(cfg.ekfQPosM));
    if (!hasHeading) {
      P[0][0] += qp * 4;
      P[1][1] += qp * 4;
      return;
    }
    final x = s[0], y = s[1], h = s[2], sc = s[3];
    final l0 = cfg.px(cfg.stepLengthM);
    final dx = math.sin(h) * (sc * l0), dy = -math.cos(h) * (sc * l0);
    final c = constrain(x, y, x + dx, y + dy);
    final hit = c[2] == 1.0;
    s[0] = c[0];
    s[1] = c[1];
    final F = [
      [1.0, 0.0, math.cos(h) * sc * l0, math.sin(h) * l0],
      [0.0, 1.0, math.sin(h) * sc * l0, -math.cos(h) * l0],
      [0.0, 0.0, 1.0, 0.0],
      [0.0, 0.0, 0.0, 1.0],
    ];
    final k = hit ? 4.0 : 1.0;
    final qh = radians(cfg.ekfQHdgDeg);
    final Q = [
      [qp * k, 0.0, 0.0, 0.0],
      [0.0, qp * k, 0.0, 0.0],
      [0.0, 0.0, sq(qh), 0.0],
      [0.0, 0.0, 0.0, sq(cfg.ekfQScale)],
    ];
    final fp = _matmul(_matmul(F, P), _t(F));
    P = [
      for (var i = 0; i < 4; i++) [for (var j = 0; j < 4; j++) fp[i][j] + Q[i][j]]
    ];
  }

  @override
  void updateBle(BleFix fix, double dt, bool walking) {
    if (!walking && dt > 0) {
      final q = sq(cfg.px(noPdr ? cfg.nopdrSpeedMps : cfg.ekfQStaticM)) * dt;
      P[0][0] += q;
      P[1][1] += q;
    }
    var r = sq(cfg.px(cfg.ekfBleSigmaM)) * cfg.confVar(fix.confidence);
    final innov = [fix.rawX - s[0], fix.rawY - s[1]];
    final sxx = P[0][0] + r, syy = P[1][1] + r, sxy = P[0][1];
    final det = sxx * syy - sxy * sxy;
    final d2 = (sq(innov[0]) * syy - 2 * innov[0] * innov[1] * sxy + sq(innov[1]) * sxx) / det;
    // re-anchor only when BOTH BLE positions (smoothed and recent) disagree
    final far = cfg.px(cfg.reanchorDriftM);
    final smoothOff = hypot(fix.x - s[0], fix.y - s[1]);
    final rawOff = hypot(innov[0], innov[1]);
    if (smoothOff > far && rawOff > far) {
      _reanchor(fix, walking);
      return;
    }
    if (d2 > cfg.ekfGateChi2) {
      _outliers += 1;
      if (_outliers >= 4 && math.min(smoothOff, rawOff) > 2 * cfg.px(cfg.ekfBleSigmaM)) {
        _reanchor(fix, walking);
        return;
      }
      r *= d2 / cfg.ekfGateChi2; // soft gate
    } else {
      _outliers = 0;
    }
    _update([
      [1, 0, 0, 0],
      [0, 1, 0, 0]
    ], innov, [
      [r, 0],
      [0, r]
    ]);
    final m = map;
    if (m != null && !m.isWalkable(s[0], s[1], floor)) {
      final p = m.nearestWalkable(s[0], s[1], floor);
      s[0] = p[0];
      s[1] = p[1];
    }
  }

  void _reanchor(BleFix fix, bool walking) {
    final h = hasHeading ? s[2] : null;
    final sc = s[3];
    reset(walking ? fix.rawX : fix.x, walking ? fix.rawY : fix.y, fix.floor, h);
    s[3] = sc;
  }

  @override
  FilterState state() {
    final a = P[0][0], b = P[1][1], d = P[0][1];
    final lam = 0.5 * (a + b) + math.sqrt(math.max(0.0, 0.25 * sq(a - b) + d * d));
    return FilterState(s[0], s[1], hasHeading ? s[2] : null, math.sqrt(lam));
  }
}

// ── Particle filter ──────────────────────────────────────────────────────────

class ParticleFilter extends EstimatorFilter {
  final Rng rng;
  final int n;
  Float64List px = Float64List(0), py = Float64List(0), ph = Float64List(0), ps = Float64List(0);
  Float64List w = Float64List(0);
  bool hasHeading = false;

  ParticleFilter(FusionConfig cfg, BuildingMap? map)
      : rng = Rng(cfg.randomSeed),
        n = cfg.pfParticles,
        super(cfg, map);

  List<double> _sampleNear(double x, double y, double spread) {
    for (var k = 0; k < 10; k++) {
      final sx = x + spread * rng.gauss(), sy = y + spread * rng.gauss();
      if (map == null || map!.isWalkable(sx, sy, floor)) return [sx, sy];
    }
    return map == null ? [x, y] : map!.nearestWalkable(x, y, floor);
  }

  double _randomHeading() => (rng.uniform() * 2 - 1) * math.pi;

  @override
  void reset(double x, double y, int floor, double? heading) {
    this.floor = floor;
    final spread = cfg.px(cfg.pfInitSpreadM);
    px = Float64List(n);
    py = Float64List(n);
    ph = Float64List(n);
    ps = Float64List(n);
    for (var i = 0; i < n; i++) {
      final p = _sampleNear(x, y, spread);
      px[i] = p[0];
      py[i] = p[1];
      ph[i] = heading != null ? wrapPi(heading + 0.4 * rng.gauss()) : _randomHeading();
      ps[i] = 1.0 + 0.08 * rng.gauss();
    }
    w = Float64List(n)..fillRange(0, n, 1.0 / n);
    hasHeading = heading != null;
    ready = true;
  }

  @override
  void predictStep(double? heading, double sigma) {
    final l0 = cfg.px(cfg.stepLengthM);
    final sp = cfg.px(cfg.pfSigmaPosM);
    final sh = radians(cfg.pfSigmaHdgDeg);
    final pull = heading != null ? cfg.pfHeadingPull : 0.0;
    for (var i = 0; i < n; i++) {
      if (pull != 0.0) ph[i] += pull * wrapPi(heading! - ph[i]);
      ph[i] = wrapPi(ph[i] + sh * rng.gauss());
      ps[i] = math.min(1.6, math.max(0.6, ps[i] + cfg.pfSigmaScale * rng.gauss()));
      final len = ps[i] * l0;
      final nx = px[i] + math.sin(ph[i]) * len + sp * rng.gauss();
      final ny = py[i] - math.cos(ph[i]) * len + sp * rng.gauss();
      if (map != null && !map!.segmentClear(px[i], py[i], nx, ny, floor)) {
        w[i] *= cfg.pfWallWeight;
      }
      px[i] = nx;
      py[i] = ny;
    }
    if (heading != null) hasHeading = true;
    _normaliseOrRecover(null);
  }

  @override
  void updateBle(BleFix fix, double dt, bool walking) {
    if (!walking && dt > 0) {
      // keep diversity at rest
      final j = cfg.px(cfg.ekfQStaticM) * math.sqrt(dt);
      for (var i = 0; i < n; i++) {
        final nx = px[i] + j * rng.gauss(), ny = py[i] + j * rng.gauss();
        if (map == null || map!.isWalkable(nx, ny, floor)) {
          px[i] = nx;
          py[i] = ny;
        }
      }
    }
    final m = _mean(false);
    final far = cfg.px(cfg.reanchorDriftM);
    if (hypot(fix.x - m[0], fix.y - m[1]) > far && hypot(fix.rawX - m[0], fix.rawY - m[1]) > far) {
      final h = hasHeading ? m[2] : null;
      reset(walking ? fix.rawX : fix.x, walking ? fix.rawY : fix.y, fix.floor, h);
      return;
    }
    var v = sq(cfg.px(cfg.pfBleSigmaM)) * cfg.confVar(fix.confidence);
    final sig2 = m[3] * m[3];
    final d2 = ((fix.rawX - m[0]) * (fix.rawX - m[0]) + (fix.rawY - m[1]) * (fix.rawY - m[1])) / (v + sig2);
    if (d2 > cfg.ekfGateChi2) {
      v *= d2 / cfg.ekfGateChi2; // implausible fix: soften, don't re-seed
    } else if (fix.confidence != 'low') {
      _inject(fix);
    }
    final lw = Float64List(n);
    var mx = -double.infinity;
    for (var i = 0; i < n; i++) {
      final ddx = px[i] - fix.rawX, ddy = py[i] - fix.rawY;
      lw[i] = -0.5 * (ddx * ddx + ddy * ddy) / v;
      if (lw[i] > mx) mx = lw[i];
    }
    for (var i = 0; i < n; i++) {
      w[i] *= math.exp(lw[i] - mx);
    }
    _normaliseOrRecover(fix);
  }

  /// Sensor-resetting: replace the lowest-weight particles with samples
  /// around the BLE fix so the cloud can recover from drift.
  void _inject(BleFix fix) {
    final k = (cfg.pfInjectFrac * n).truncate();
    if (k <= 0) return;
    final order = List<int>.generate(n, (i) => i);
    stableSort<int>(order, (a, b) => w[a].compareTo(w[b]));
    final spread = cfg.px(cfg.pfBleSigmaM);
    final h = hasHeading ? _mean(false)[2] : null;
    for (final i in order.take(k)) {
      final p = _sampleNear(fix.rawX, fix.rawY, spread);
      px[i] = p[0];
      py[i] = p[1];
      ph[i] = h != null ? wrapPi(h + 0.3 * rng.gauss()) : _randomHeading();
      ps[i] = 1.0;
      w[i] = 1.0 / n;
    }
  }

  void _normaliseOrRecover(BleFix? fix) {
    var tot = 0.0;
    for (var i = 0; i < n; i++) {
      tot += w[i];
    }
    if (tot <= 1e-300) {
      final m = _mean(true);
      final x = fix != null ? fix.x : m[0], y = fix != null ? fix.y : m[1];
      reset(x, y, floor, hasHeading ? m[2] : null);
      return;
    }
    var ss = 0.0;
    for (var i = 0; i < n; i++) {
      w[i] /= tot;
      ss += w[i] * w[i];
    }
    if (1.0 / ss < cfg.pfResampleEss * n) _resample();
  }

  void _resample() {
    final u0 = rng.uniform() / n;
    final out = Int32List(n);
    var j = 0;
    var cum = w[0];
    for (var k = 0; k < n; k++) {
      final u = u0 + k / n;
      while (u > cum && j < n - 1) {
        j += 1;
        cum += w[j];
      }
      out[k] = j;
    }
    final nx = Float64List(n), ny = Float64List(n), nh = Float64List(n), ns = Float64List(n);
    for (var k = 0; k < n; k++) {
      final i = out[k];
      var x = px[i] + 0.5 * rng.gauss(), y = py[i] + 0.5 * rng.gauss();
      if (map != null && !map!.isWalkable(x, y, floor)) {
        x = px[i];
        y = py[i];
      }
      nx[k] = x;
      ny[k] = y;
      nh[k] = wrapPi(ph[i] + 0.02 * rng.gauss());
      ns[k] = ps[i];
    }
    px = nx;
    py = ny;
    ph = nh;
    ps = ns;
    w = Float64List(n)..fillRange(0, n, 1.0 / n);
  }

  /// [meanX, meanY, circularMeanHeading, sigmaPx].
  List<double> _mean(bool uniform) {
    var mx = 0.0, my = 0.0, sh = 0.0, ch = 0.0;
    for (var i = 0; i < n; i++) {
      final wi = uniform ? 1.0 / n : w[i];
      mx += wi * px[i];
      my += wi * py[i];
      sh += wi * math.sin(ph[i]);
      ch += wi * math.cos(ph[i]);
    }
    var v = 0.0;
    for (var i = 0; i < n; i++) {
      final wi = uniform ? 1.0 / n : w[i];
      final dx = px[i] - mx, dy = py[i] - my;
      v += wi * (dx * dx + dy * dy);
    }
    return [mx, my, math.atan2(sh, ch), math.sqrt(v / 2.0)];
  }

  @override
  FilterState state() {
    final m = _mean(false);
    var mx = m[0], my = m[1];
    final mp = map;
    if (mp != null && !mp.isWalkable(mx, my, floor)) {
      final p = mp.nearestWalkable(mx, my, floor);
      mx = p[0];
      my = p[1];
    }
    return FilterState(mx, my, hasHeading ? m[2] : null, m[3]);
  }

  /// Particle cloud for drawing: [x, y, weight] per particle.
  List<List<double>> particles() => [
        for (var i = 0; i < n; i++) [px[i], py[i], w[i]]
      ];
}
