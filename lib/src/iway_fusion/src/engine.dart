/// FusionEngine — one BLE core, one crossing detector, one heading tracker,
/// feeding any subset of the five back-ends in lock-step.
///
///     engine.pushBle(name, rssi, t);   // as scans arrive
///     engine.pushStep(t, magDeg);      // as steps arrive
///     final out = engine.tick(now);    // once per tick -> {mode: Estimate}
import 'dart:collection';
import 'dart:math' as math;

import 'ble_core.dart';
import 'building.dart';
import 'config.dart';
import 'filters.dart';
import 'geometry.dart';
import 'heading.dart';
import 'network.dart';
import 'transit.dart';
import 'types.dart';

const Map<String, double> _nominalBleSigmaM = {'high': 2.5, 'medium': 4.0, 'low': 6.5};

class _GpsFit {
  final Affine2D toGps;
  final double mPerPx;
  final double bearingUp;
  const _GpsFit(this.toGps, this.mPerPx, this.bearingUp);
}

_GpsFit? _fitGps(List<Beacon> pts) {
  if (pts.length < 3) return null;
  try {
    final src = [
      for (final b in pts) [b.x, b.y]
    ];
    final toGps = Affine2D.fit(src, [
      for (final b in pts) [b.lat!, b.lon!]
    ]);
    var lat0 = 0.0, lon0 = 0.0;
    for (final b in pts) {
      lat0 += b.lat!;
    }
    lat0 /= pts.length;
    for (final b in pts) {
      lon0 += b.lon!;
    }
    lon0 /= pts.length;
    final kx = 111320.0 * math.cos(radians(lat0));
    final enu = Affine2D.fit(src, [
      for (final b in pts) [(b.lon! - lon0) * kx, (b.lat! - lat0) * 110540.0]
    ]);
    final a = enu.cu[0], b = enu.cu[1], c = enu.cv[0], d = enu.cv[1];
    return _GpsFit(toGps, math.sqrt((a * d - b * c).abs()), math.atan2(-b, -d));
  } on StateError {
    return null;
  }
}

class EngineInputs {
  final Map<int?, Affine2D> gpsByFloor;
  final double? mPerPx;
  final double? bearingUp;
  const EngineInputs(this.gpsByFloor, this.mPerPx, this.bearingUp);
}

/// Each floor plan may have its own pixel origin, so every floor is fitted
/// separately. Returns per-floor pixel->GPS maps, median m/px and map-up bearing.
EngineInputs gpsFrames(Map<String, Beacon> beacons) {
  final withGps = [
    for (final b in beacons.values)
      if (b.lat != null && b.lon != null) b
  ];
  final byFloor = <int, List<Beacon>>{};
  for (final b in withGps) {
    (byFloor[b.floor] ??= <Beacon>[]).add(b);
  }
  final fits = <int, _GpsFit>{};
  byFloor.forEach((f, p) {
    final v = _fitGps(p);
    if (v != null && v.mPerPx > 0.02 && v.mPerPx < 5.0) fits[f] = v;
  });
  if (fits.isEmpty) {
    final g = _fitGps(withGps);
    if (g == null) return const EngineInputs({}, null, null);
    return EngineInputs({null: g.toGps}, g.mPerPx, g.bearingUp);
  }
  final scales = [for (final v in fits.values) v.mPerPx]..sort();
  var sn = 0.0, cs = 0.0;
  for (final v in fits.values) {
    sn += math.sin(v.bearingUp);
  }
  for (final v in fits.values) {
    cs += math.cos(v.bearingUp);
  }
  return EngineInputs({for (final e in fits.entries) e.key: e.value.toGps},
      scales[scales.length ~/ 2], math.atan2(sn, cs));
}

class FusionEngine {
  final FusionConfig cfg;
  final Map<String, Beacon> beacons;
  final BuildingMap? map;
  late final Map<int?, Affine2D> gpsByFloor;
  double? mapUpBearingDeg;
  late final BleCore core;

  /// Floor changes only via lifts / escalators / stairs.
  late final FloorTransit transit;
  late final CrossingDetector crossingDetector;
  final Map<EstimatorMode, EstimatorFilter> filters = {};
  late final HeadingTracker heading;
  late final HeadingTracker bleHeading;
  int stepCount = 0;
  int? _arrivalSteps; // step count at the last floor change
  double? _tFirst; // first tick (pedometer-absence test)
  List<double>? _trackXy; // last matched [x, y, floor] of the heading-track mode
  double? _compassT, _compassRad; // smoothed compass from pushCompass
  double? _lastStepT;
  double? _lastTick;
  BleFix? _lastFix;
  final Map<EstimatorMode, ListQueue<List<double>>> _history = {}; // [t, x, y, floor]
  final Map<String, List<double>> _crossSteps = {}; // beacon -> [stepCount, crossedAt]
  final Map<EstimatorMode, NetworkMatcher> matchers = {};
  final ListQueue<double> _stepTimes = ListQueue<double>(); // recent steps, for walking speed
  double _tickDt = 0.0;

  /// [config] is used directly (its mPerPx is set from the beacon GPS fit when
  /// [autoScale] is true). Pass a fresh FusionConfig per engine.
  FusionEngine(this.beacons,
      {this.map,
      FusionConfig? config,
      Iterable<EstimatorMode> modes = EstimatorMode.values,
      bool autoScale = true})
      : cfg = config ?? FusionConfig() {
    final g = gpsFrames(beacons);
    gpsByFloor = g.gpsByFloor;
    final mpp = g.mPerPx;
    if (autoScale && mpp != null && mpp > 0.05 && mpp < 2.0) cfg.mPerPx = mpp;
    final bearing = g.bearingUp;
    mapUpBearingDeg = bearing == null ? null : degrees(bearing) % 360.0;

    final m = map;
    final connectors = m == null ? <int, Set<String>>{} : m.connectorBeacons(beacons, cfg.px(cfg.connectorRadiusM));
    final thresholds = <int, double>{};
    if (m != null) {
      m.floors.forEach((f, fm) {
        final pv = fm.peakValley;
        if (pv != null) thresholds[f] = pv;
      });
    }
    transit = FloorTransit(cfg, m, beacons);
    core = BleCore(beacons, cfg, connectors, transit);
    if (m != null && cfg.bleAnchorToNetwork) {
      // the BLE centroid uses each beacon's nearest corridor point
      final lim = cfg.px(cfg.bleAnchorMaxM);
      final netsA = <int, FloorNetwork>{};
      for (final b in beacons.values) {
        final fm = m.floor(b.floor);
        if (fm == null || fm.graph.nodes.isEmpty) continue;
        final net = netsA.putIfAbsent(b.floor, () => FloorNetwork(fm, cfg));
        final p = net.anchor(b.x, b.y, lim);
        if (p != null) core.anchor[b.name] = p;
      }
    }
    crossingDetector = CrossingDetector(beacons, cfg, thresholds);
    for (final mode in modes) {
      filters[mode] = EstimatorFilter.create(mode, cfg, map, core, beacons);
      _history[mode] = ListQueue<List<double>>();
    }
    heading = HeadingTracker(cfg, cfg.useMagnetometer, bearing == null ? null : -bearing);
    bleHeading = HeadingTracker(cfg, false);
    if (m != null && cfg.networkOutput) {
      final nets = <int, FloorNetwork?>{}; // shared FloorNetwork cache
      for (final mode in filters.keys) {
        matchers[mode] = cfg.nmMethod == 'mht' ? MultiMatcher(cfg, m, nets) : NetworkMatcher(cfg, m, nets);
      }
    }
  }

  // ── inputs ────────────────────────────────────────────────────────────────
  void pushBle(String name, double rssi, double t) => core.add(name, rssi, t);

  /// A compass reading between steps (any rate). Shown as the heading only
  /// while standing still, once its offset to the map has been learned.
  void pushCompass(double t, double magDeg) {
    final a = radians(magDeg);
    final ct = _compassT, cr = _compassRad;
    if (ct == null || cr == null || t - ct > cfg.compassMaxAgeS) {
      _compassRad = a;
    } else {
      _compassRad = wrapPi(cr + cfg.compassAlpha * wrapPi(a - cr));
    }
    _compassT = t;
  }

  void pushStep(double t, [double? magDeg]) {
    stepCount += 1;
    core.onStep();
    _lastStepT = t;
    _stepTimes.addLast(t);
    if (magDeg != null) pushCompass(t, magDeg);
    final hs = heading.onStep(t, magDeg);
    final h = hs.heading, sig = hs.sigma;
    if (transit.active) return; // riding a lift / escalator / stair: hold
    filters.forEach((mode, f) {
      if (mode == EstimatorMode.ble || !f.ready) return;
      var hh = h;
      final m = map;
      if (h != null && cfg.graphHeadingAlign && m != null) {
        final st = f.state();
        hh = m.alignHeading(st.x, st.y, f.floor, h, cfg.px(cfg.graphAlignRadiusM),
            radians(cfg.graphAlignMaxDeg), cfg.graphAlignWeight);
      }
      f.predictStep(hh, sig);
    });
  }

  bool walking(double now) {
    final ls = _lastStepT;
    return ls != null && now - ls <= cfg.walkingRecentS;
  }

  // ── tick ──────────────────────────────────────────────────────────────────
  Map<EstimatorMode, Estimate> tick(double now) {
    final lt = _lastTick;
    final dt = lt == null ? 0.0 : math.max(0.0, now - lt);
    _lastTick = now;
    _tickDt = dt;
    _tFirst ??= now;
    final noPdr = stepCount == 0 && now - _tFirst! >= cfg.pdrAbsentS;
    for (final f in filters.values) {
      f.noPdr = noPdr;
      f.beginTick(now);
    }
    final fix = core.update(now, stepCount > 0 ? walking(now) : null);
    final isWalking = walking(now);
    if (fix != null) {
      _lastFix = fix;
      if (fix.floorChanged) {
        heading.resetTrack();
        bleHeading.resetTrack();
        heading.holdMag(now + cfg.transitMagHoldoffS);
        _arrivalSteps = stepCount;
      }
      final tx = _trackXy;
      if (cfg.headingTrack != 'matched' || tx == null || tx[2] != fix.floor.toDouble()) {
        heading.observePosition(now, fix.x, fix.y, isWalking);
      }
      bleHeading.observePosition(now, fix.x, fix.y, fix.walking);
      for (final f in filters.values) {
        if (!f.ready || fix.floorChanged || f.floor != fix.floor) {
          f.reset(fix.x, fix.y, fix.floor, heading.heading);
        } else if (!fix.transit) {
          // (riding: hold every estimate where it is)
          f.updateBle(fix, dt, isWalking);
        }
      }
    } else {
      for (final f in filters.values) {
        if (f.ready) f.onNoFix(now, dt, isWalking);
      }
    }
    final peaks = <String, double>{
      for (final e in core.window(now, 2.0, false).entries) e.key: e.value.level
    };
    final newCrossings = _dedupe(crossingDetector.update(now, peaks));
    for (final e in newCrossings) {
      core.observeCrossingPeak(e.peakRssi);
      for (final f in filters.values) {
        f.onCrossing(e.peakRssi);
      }
    }
    return _assemble(now, newCrossings, crossingDetector.nearby());
  }

  /// You can't pass the same beacon twice without walking: drop repeats of a
  /// beacon when no step was taken since its last crossing (2-minute memory).
  List<Crossing> _dedupe(List<Crossing> evs) {
    final out = <Crossing>[];
    for (final e in evs) {
      final prev = _crossSteps[e.beacon];
      if (prev != null && prev[0] == stepCount && e.crossedAt - prev[1] < 120.0) continue;
      _crossSteps[e.beacon] = [stepCount.toDouble(), e.crossedAt];
      out.add(e);
    }
    return out;
  }

  /// End of session: close beacon visits that are still open.
  Map<EstimatorMode, List<Crossing>> finish(double now) {
    final evs = _dedupe(crossingDetector.flush(now));
    return {
      for (final mode in filters.keys) mode: [for (final e in evs) _attach(mode, e)]
    };
  }

  // ── output ────────────────────────────────────────────────────────────────
  Crossing _attach(EstimatorMode mode, Crossing ev) {
    double? best;
    for (final h in _history[mode]!) {
      if (h[3].toInt() == ev.floor && h[0] >= ev.crossedAt - 5.0) {
        final d = hypot(h[1] - ev.x, h[2] - ev.y);
        best = best == null ? d : math.min(best, d);
      }
    }
    final dm = best == null ? null : best * cfg.mPerPx;
    return ev.withTrack(dm, dm != null && dm <= cfg.crossConfirmRadiusM);
  }

  Map<EstimatorMode, Estimate> _assemble(double now, List<Crossing> crossings, List<String> nearby) {
    final fix = _lastFix;
    final out = <EstimatorMode, Estimate>{};
    final isWalking = walking(now);
    while (_stepTimes.isNotEmpty && _stepTimes.first < now - cfg.nmSpeedWindowS) {
      _stepTimes.removeFirst();
    }
    final speed = _stepTimes.length * cfg.stepLengthM / cfg.nmSpeedWindowS;
    final arr = _arrivalSteps;
    final arriving = arr != null && stepCount - arr < cfg.nmArrivalSteps;
    final tf = _tFirst;
    final noPdr = stepCount == 0 && tf != null && now - tf >= cfg.pdrAbsentS;
    double? stillH;
    final ct = _compassT, cr = _compassRad, off = heading.magOffset;
    if (!isWalking && ct != null && cr != null && now - ct <= cfg.compassMaxAgeS && heading.magCalibrated &&
        off != null && !transit.active) {
      stillH = wrapPi(cr + off);
    }
    final inTransit = transit.active;
    final transitName = inTransit && transit.entry.isNotEmpty ? transit.entry[0].name : null;
    filters.forEach((mode, f) {
      if (!f.ready) return;
      final st0 = f.state();
      var st = st0;
      final nm = matchers[mode];
      if (nm != null && inTransit && nm.a >= 0) {
        st = FilterState(nm.x, nm.y, st0.heading, st0.sigmaPx); // riding: hold the last network point
      } else if (nm != null) {
        // onto the walkable network
        final raw = f.networkInput();
        final q = nm.match(raw[0], raw[1], f.floor, speed, _tickDt, isWalking || noPdr, arriving);
        // continue from the matched point, unless the matcher had to hold it far
        // from the filter's own estimate (then the filter keeps converging)
        final fx = q[0] - raw[0], fy = q[1] - raw[1];
        final lim = cfg.px(cfg.networkFeedbackMaxM);
        if (cfg.networkFeedback && (isWalking || !cfg.networkFeedbackWalkingOnly) && fx * fx + fy * fy <= lim * lim) {
          f.setPosition(q[0], q[1]);
        }
        if (mode.name == cfg.headingTrackMode && cfg.headingTrack == 'matched') {
          _trackXy = [q[0], q[1], f.floor.toDouble()];
          heading.observePosition(now, q[0], q[1], isWalking);
        }
        st = FilterState(q[0], q[1], st0.heading, st0.sigmaPx);
      }
      double? h = st.heading;
      if (mode == EstimatorMode.ble) {
        h = bleHeading.bleHeading;
      } else if (h == null || !cfg.magWhenWalking) {
        h = heading.heading; // the direction-of-travel heading, as the filters were given
      }
      if (stillH != null) h = stillH; // standing: the phone's compass, offset to the map
      final hist = _history[mode]!;
      hist.addLast([now, st.x, st.y, f.floor.toDouble()]);
      while (hist.isNotEmpty && now - hist.first[0] > cfg.historyS) {
        hist.removeFirst();
      }
      final m = map;
      final snap = m?.snap(st.x, st.y, f.floor, cfg.px(cfg.snapRadiusM));
      final toGps = gpsByFloor[f.floor] ?? gpsByFloor[null];
      final ll = toGps?.apply(st.x, st.y);
      final conf = fix?.confidence ?? 'low';
      final sig = st.sigmaPx;
      out[mode] = Estimate(
        mode: mode,
        t: now,
        x: st.x,
        y: st.y,
        floor: f.floor,
        headingDeg: h == null ? null : toDeg360(h),
        confidence: conf,
        sigmaM: sig != null ? sig * cfg.mPerPx : _nominalBleSigmaM[conf],
        snapX: snap?[0],
        snapY: snap?[1],
        lat: ll?[0],
        lon: ll?[1],
        stepCount: stepCount,
        crossings: [for (final e in crossings) _attach(mode, e)],
        nearby: nearby,
        transit: transitName,
      );
    });
    return out;
  }
}
