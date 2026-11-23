/// BLE front-end shared by every estimator mode.
///
/// [BleCore] — rolling window -> floor vote (hysteresis + decayed memory) ->
///   spike-clipped per-beacon level -> spatial outlier rejection -> softmax
///   weighted centroid (top-N) -> motion-adaptive EMA -> confidence. Once per tick.
/// [CrossingDetector] — beacon pass-by events from RSSI alone (2 of 3 signals:
///   strong enough, rank <= 2, rising), time-stamped at the RSSI peak.
import 'dart:collection';
import 'dart:math' as math;

import 'config.dart';
import 'geometry.dart';
import 'transit.dart';
import 'types.dart';

double _percentile(List<double> vals, double q) {
  final v = List<double>.of(vals)..sort();
  final k = (v.length - 1) * q / 100.0;
  final lo = k.truncate();
  final hi = math.min(lo + 1, v.length - 1);
  return v[lo] + (v[hi] - v[lo]) * (k - lo);
}

/// Peak, but no more than [clipDb] above the second-highest reading.
double _clippedPeak(List<double> vals, double clipDb) {
  final v = List<double>.of(vals)..sort();
  final b = v[v.length - 1];
  final a = v.length >= 2 ? v[v.length - 2] : b;
  return math.min(b, a + clipDb);
}

class _Read {
  final double t;
  final String name;
  final double rssi;
  const _Read(this.t, this.name, this.rssi);
}

/// Per-beacon window summary.
class Agg {
  final double level; // peak (or spike-clipped peak)
  final int n; // reads in window
  final double recent; // recency-decayed level
  const Agg(this.level, this.n, this.recent);
}

class _Scored {
  final double score;
  final String name;
  final double pen;
  const _Scored(this.score, this.name, this.pen);
}

class BleCore {
  final Map<String, Beacon> db;
  final FusionConfig cfg;
  final Map<int, Set<String>> connectors;

  final ListQueue<_Read> _buf = ListQueue<_Read>();
  final ListQueue<_Read> _rateBuf = ListQueue<_Read>(); // (t, beacon) for the scan rate (adaptive window)
  late double win = cfg.windowS; // BLE window in use (s)
  final Map<String, List<double>> _lastSeen = {}; // name -> [t, rssi]
  List<double>? _ema;
  Set<String> _prevTop2 = {};
  List<double>? _prevRaw;
  final ListQueue<List<double>> _rawHist = ListQueue<List<double>>(); // [t, x, y]
  int? floor;
  int? _candFloor;
  int _candStreak = 0;
  double? _lastFloorChange;
  double? _lastReadT;
  bool inGap = false;

  /// A2: learned phone RSSI offset (dB).
  double deviceOffset = 0.0;
  final ListQueue<double> _crossPeaks = ListQueue<double>();

  /// Floor changes only via connectors (null: plain floor vote).
  final FloorTransit? transit;

  /// Total steps (the engine calls [onStep]).
  int steps = 0;
  List<double>? _seed;

  /// name -> position on the walkable network used for the centroid (side
  /// beacons in rooms / side passages count as their corridor point).
  final Map<String, List<double>> anchor = {};

  BleCore(this.db, this.cfg, [Map<int, Set<String>>? connectors, this.transit])
      : connectors = connectors ?? {};

  void onStep() => steps += 1;

  // ── input ─────────────────────────────────────────────────────────────────
  void add(String name, double rssi, double t) {
    if (!db.containsKey(name)) return;
    rssi = rssi + cfg.rssiOffset + deviceOffset;
    if (rssi <= cfg.rssiMin || rssi >= cfg.rssiMax) return;
    final lr = _lastReadT;
    if (lr == null || t > lr) _lastReadT = t;
    _buf.addLast(_Read(t, name, rssi));
    _rateBuf.addLast(_Read(t, name, rssi));
    final prev = _lastSeen[name];
    if (prev == null || t >= prev[0]) _lastSeen[name] = [t, rssi];
  }

  /// True once [name] has been heard this session (the beacon is alive).
  bool everHeard(String name) => _lastSeen.containsKey(name);

  // ── per-tick update ───────────────────────────────────────────────────────
  /// name -> level / count / recency-decayed level over the last [spanS].
  Map<String, Agg> window(double now, double spanS, [bool? robust]) {
    final rob = robust ?? cfg.robustRssi;
    final reads = <String, List<List<double>>>{};
    final cutoff = now - spanS;
    final decay = cfg.recencyDecayDbPerS;
    for (final r in _buf.toList().reversed) {
      if (r.t < cutoff) break;
      if (r.t > now) continue;
      (reads[r.name] ??= <List<double>>[]).add([r.rssi, r.rssi - decay * (now - r.t)]);
    }
    final agg = <String, Agg>{};
    reads.forEach((name, rs) {
      final a = [for (final x in rs) x[0]], b = [for (final x in rs) x[1]];
      if (rob && rs.length >= 2 && cfg.robustMode == 'clip') {
        agg[name] = Agg(_clippedPeak(a, cfg.spikeClipDb), rs.length, _clippedPeak(b, cfg.spikeClipDb));
      } else if (rob && rs.length > 2) {
        agg[name] = Agg(_percentile(a, cfg.robustPercentile), rs.length, _percentile(b, cfg.robustPercentile));
      } else {
        agg[name] = Agg(a.reduce(math.max), rs.length, b.reduce(math.max));
      }
    });
    return agg;
  }

  double _penalised(double base, int n) =>
      base - (n == 1 ? cfg.sparsePenalty1 : (n == 2 ? cfg.sparsePenalty2 : 0.0));

  List<_Scored> _scored(Map<String, Agg> agg, int floor, {bool recent = false}) {
    final out = <_Scored>[];
    agg.forEach((name, a) {
      if (db[name]!.floor != floor) return;
      final pen = _penalised(recent ? a.recent : a.level, a.n);
      final bonus = _prevTop2.contains(name) ? cfg.continuityBonus : 0.0;
      out.add(_Scored(pen + bonus, name, pen));
    });
    stableSort<_Scored>(out, (p, q) => q.score.compareTo(p.score));
    return out;
  }

  /// R2: keep only beacons near the main cluster. Seed = the top-3 beacon with
  /// the most top-5 neighbours within outlierRadiusM (ties -> stronger).
  List<_Scored> _spatialFilter(List<_Scored> scored) {
    if (!cfg.spatialOutlierReject || scored.length < 3) return scored;
    final r = cfg.px(cfg.outlierRadiusM);
    final cand = scored.sublist(0, math.min(5, scored.length));
    final pos = [for (final s in cand) db[s.name]!];
    final counts = <int>[];
    for (var i = 0; i < cand.length; i++) {
      var c = 0;
      for (var j = 0; j < cand.length; j++) {
        if (j != i && hypot(pos[i].x - pos[j].x, pos[i].y - pos[j].y) <= r) c++;
      }
      counts.add(c);
    }
    var seed = 0;
    for (var i = 1; i < math.min(3, cand.length); i++) {
      if (counts[i] > counts[seed]) seed = i;
    }
    final sx = pos[seed].x, sy = pos[seed].y;
    return [
      for (final s in scored)
        if (hypot(db[s.name]!.x - sx, db[s.name]!.y - sy) <= r) s
    ];
  }

  /// A2: nudge [deviceOffset] toward ref - median(crossing peaks).
  void observeCrossingPeak(double peak) {
    if (!cfg.autoDeviceOffset) return;
    _crossPeaks.addLast(peak - deviceOffset);
    while (_crossPeaks.length > 15) {
      _crossPeaks.removeFirst();
    }
    if (_crossPeaks.length < cfg.deviceOffsetMinCrossings) return;
    final s = _crossPeaks.toList()..sort();
    final med = s[s.length ~/ 2];
    final target =
        math.max(-cfg.deviceOffsetMaxDb, math.min(cfg.deviceOffsetMaxDb, cfg.deviceRefPeakDbm - med));
    deviceOffset += 0.3 * (target - deviceOffset);
  }

  List<double> _centroid(List<_Scored> scored) {
    final top = scored.sublist(0, math.min(cfg.topN, scored.length));
    final mx = top[0].pen;
    final ws = [for (final s in top) math.exp((s.pen - mx) / cfg.softmaxTemp)];
    var tot = 0.0;
    for (final w in ws) {
      tot += w;
    }
    var x = 0.0, y = 0.0;
    for (var i = 0; i < top.length; i++) {
      final p = anchor[top[i].name];
      final b = db[top[i].name]!;
      x += ws[i] * (p != null ? p[0] : b.x);
      y += ws[i] * (p != null ? p[1] : b.y);
    }
    return [x / tot, y / tot, ws[0] / tot];
  }

  int _pickFloor(Map<String, Agg> agg, double now) {
    final fixed = cfg.fixedFloor;
    if (fixed != null) {
      floor = fixed;
      return fixed;
    }
    final votes = <List<double>>[]; // [floor, rssi, weight]
    agg.forEach((name, a) {
      votes.add([db[name]!.floor.toDouble(), _penalised(a.level, a.n), 1.0]);
    });
    _lastSeen.forEach((name, seen) {
      final age = now - seen[0];
      if (agg.containsKey(name) || age > cfg.floorMemoryS) return;
      votes.add([db[name]!.floor.toDouble(), seen[1], math.exp(-age / cfg.floorMemoryTauS)]);
    });
    var mx = -double.infinity;
    for (final v in votes) {
      if (v[1] > mx) mx = v[1];
    }
    final score = <int, double>{};
    for (final v in votes) {
      final f = v[0].toInt();
      score[f] = (score[f] ?? 0.0) + v[2] * math.exp((v[1] - mx) / cfg.softmaxTemp);
    }
    var tot = 0.0;
    int? best;
    var bs = -double.infinity;
    score.forEach((f, s) {
      tot += s;
      if (s > bs) {
        bs = s;
        best = f;
      }
    });
    final b = best!;
    final bestC = bs / tot;
    final cur = floor;
    if (cur == null) {
      floor = b;
      _lastFloorChange = now;
      return b;
    }
    if (b == cur) {
      _candFloor = null;
      _candStreak = 0;
      return _decideFloor(b, false, agg, now);
    }
    final lfc = _lastFloorChange;
    final held = lfc == null || now - lfc >= cfg.floorHoldS;
    final margin = bestC - (score[cur] ?? 0.0) / tot;
    var confirmed = false;
    if (!held) {
      _candFloor = null;
      _candStreak = 0;
    } else if (bestC >= cfg.floorOverride) {
      confirmed = true;
    } else if (margin > cfg.floorMargin) {
      _candStreak = b == _candFloor ? _candStreak + 1 : 1;
      _candFloor = b;
      confirmed = _candStreak >= cfg.floorStreak;
    } else {
      _candStreak = 0;
    }
    return _decideFloor(b, confirmed, agg, now);
  }

  int _decideFloor(int best, bool confirmed, Map<String, Agg> agg, double now) {
    final tr = transit;
    if (tr == null || !tr.enabled) {
      if (confirmed && best != floor) _commitFloor(best, now);
      return floor!;
    }
    final d = tr.step(now, floor!, best, confirmed, agg, _prevRaw, steps);
    final f = d.floor;
    if (f != null && f != floor) {
      _commitFloor(f, now);
      _seed = d.seed;
    }
    return floor!;
  }

  void _commitFloor(int f, double now) {
    floor = f;
    _lastFloorChange = now;
    _candFloor = null;
    _candStreak = 0;
  }

  /// One tick. [walkingHint]: from the step detector when one is running;
  /// without it, motion is inferred from recent centroid displacement.
  /// Adaptive BLE window: long enough for [FusionConfig.windowTargetReads] reads
  /// of the most-heard beacon at this phone's scan rate, between windowMinS and
  /// windowS (a phone hearing its nearest beacon twice a second gets 3 s).
  double _windowLength(double now) {
    final c = cfg;
    while (_rateBuf.isNotEmpty && _rateBuf.first.t < now - c.windowRateS) {
      _rateBuf.removeFirst();
    }
    if (!c.adaptiveWindow || _rateBuf.isEmpty) return c.windowS;
    final span = math.max(5.0, math.min(c.windowRateS, now - _rateBuf.first.t));
    final counts = <String, int>{};
    var top = 0;
    for (final r in _rateBuf) {
      final k = (counts[r.name] ?? 0) + 1;
      counts[r.name] = k;
      if (k > top) top = k;
    }
    final rate = top / span;
    return math.max(c.windowMinS, math.min(c.windowS, c.windowTargetReads / rate));
  }

  BleFix? update(double now, [bool? walkingHint]) {
    while (_buf.isNotEmpty && _buf.first.t < now - cfg.windowS) {
      _buf.removeFirst();
    }
    win = _windowLength(now);
    final lr = _lastReadT;
    inGap = cfg.scanGapHold && (lr == null || now - lr > cfg.scanGapS);
    if (inGap) return null;
    final agg = window(now, win);
    if (agg.isEmpty) return null;

    final prevFloor = floor;
    final fl = _pickFloor(agg, now);
    final floorChanged = prevFloor != null && fl != prevFloor;
    final scored = _spatialFilter(_scored(agg, fl));
    if (scored.isEmpty) return null;

    final c0 = _centroid(scored);
    final x = c0[0], y = c0[1], w0 = c0[2];
    final recent = _spatialFilter(_scored(agg, fl, recent: true));
    final rc = _centroid(recent.isNotEmpty ? recent : scored);
    var rx = rc[0], ry = rc[1];

    final rank1 = scored[0].name;
    if (floorChanged) _rawHist.clear();
    _rawHist.addLast([now, rx, ry]);
    while (_rawHist.isNotEmpty && now - _rawHist.first[0] > cfg.motionWindowS) {
      _rawHist.removeFirst();
    }
    bool walking;
    if (walkingHint != null) {
      walking = walkingHint;
    } else {
      final h0 = _rawHist.first;
      walking = now - h0[0] >= 0.5 * cfg.motionWindowS &&
          hypot(rx - h0[1], ry - h0[2]) >= cfg.px(cfg.motionShiftM);
    }

    final ema = _ema;
    if (floorChanged || ema == null) {
      List<double>? seed;
      if (floorChanged) {
        seed = _seed ?? _connectorSeed(fl, now);
        _seed = null;
      }
      _ema = seed ?? [x, y];
      if (seed != null) {
        rx = seed[0];
        ry = seed[1];
      }
    } else {
      final alpha = walking ? cfg.emaAlphaWalking : cfg.emaAlphaStatic;
      final mj = cfg.px(walking ? cfg.maxJumpWalkingM : cfg.maxJumpStaticM);
      var dx = x - ema[0], dy = y - ema[1];
      final d = hypot(dx, dy);
      if (d > mj) {
        dx = dx * mj / d;
        dy = dy * mj / d;
      }
      _ema = [ema[0] + alpha * dx, ema[1] + alpha * dy];
    }

    _prevTop2 = {for (final s in scored.take(2)) s.name};
    _prevRaw = [x, y];

    var sc = w0 > 0.55 ? 3 : (w0 > 0.35 ? 2 : 1);
    sc += scored.length >= 5 ? 2 : (scored.length >= 3 ? 1 : 0);
    final bestPeak = agg[rank1]!.level;
    sc += bestPeak >= -75 ? 2 : (bestPeak >= -85 ? 1 : 0);
    final conf = sc >= 6 ? 'high' : (sc >= 4 ? 'medium' : 'low');

    final tr = transit;
    final hold = tr?.holdXy;
    if (tr != null && tr.active && hold != null) {
      // riding a lift / escalator / stair: hold at the connector, ignore other floors
      _ema = [hold[0], hold[1]];
      return BleFix(now, hold[0], hold[1], hold[0], hold[1], fl, false, conf, scored.length, rank1, bestPeak,
          walking, true);
    }
    return BleFix(now, _ema![0], _ema![1], rx, ry, fl, floorChanged, conf, scored.length,
        rank1, bestPeak, walking);
  }

  /// After a floor change, start at the strongest recently-heard connector beacon.
  List<double>? _connectorSeed(int fl, double now) {
    String? best;
    var bestR = -999.0;
    for (final name in connectors[fl] ?? const <String>{}) {
      final seen = _lastSeen[name];
      if (seen != null && now - seen[0] <= cfg.connectorRecentS && seen[1] > bestR) {
        best = name;
        bestR = seen[1];
      }
    }
    if (best == null) return null;
    return [db[best]!.x, db[best]!.y];
  }

  /// Last smoothed centroid (for debugging).
  List<double>? get previousCentroid => _prevRaw;
}

// ── Beacon crossings ─────────────────────────────────────────────────────────

class _Visit {
  double peak, peakT, lastT;
  int reads = 1;
  _Visit(double t, double rssi)
      : peak = rssi,
        peakT = t,
        lastT = t;
}

class CrossingDetector {
  final Map<String, Beacon> db;
  final FusionConfig cfg;
  final Map<int, double> floorThreshold;
  final Map<String, ListQueue<List<double>>> _hist = {}; // name -> [t, rssi] per tick
  final Map<String, _Visit> _visits = {};
  final Map<String, double> _lastEmit = {};

  CrossingDetector(this.db, this.cfg, [Map<int, double>? floorThreshold])
      : floorThreshold = floorThreshold ?? {};

  double _threshold(String name) {
    if (cfg.useFloorPeakValley) {
      final v = floorThreshold[db[name]!.floor];
      if (v != null) return v;
    }
    return cfg.crossThresholdDbm;
  }

  /// [tickPeaks]: name -> strongest RSSI in the last 2 s.
  List<Crossing> update(double now, Map<String, double> tickPeaks) {
    tickPeaks.forEach((name, rssi) {
      (_hist[name] ??= ListQueue<List<double>>()).addLast([now, rssi]);
    });
    for (final name in _hist.keys.toList()) {
      final h = _hist[name]!;
      while (h.isNotEmpty && now - h.first[0] > cfg.crossTrendS + 0.5) {
        h.removeFirst();
      }
      if (h.isEmpty) _hist.remove(name);
    }

    final ranked = tickPeaks.entries.toList();
    stableSort<MapEntry<String, double>>(ranked, (a, b) => b.value.compareTo(a.value));
    final rank = <String, int>{};
    for (var i = 0; i < ranked.length; i++) {
      rank[ranked[i].key] = i + 1;
    }
    final events = <Crossing>[];

    tickPeaks.forEach((name, rssi) {
      final h = _hist[name]!;
      final rising = h.length >= 2 && rssi - h.first[1] >= cfg.crossTrendDb;
      final signals = (rssi >= _threshold(name) ? 1 : 0) +
          (rank[name]! <= cfg.crossMaxRank ? 1 : 0) +
          (rising ? 1 : 0);
      final v = _visits[name];
      if (v == null) {
        if (signals >= 2) _visits[name] = _Visit(now, rssi);
        return;
      }
      v.reads += 1;
      v.lastT = now;
      if (rssi > v.peak) {
        v.peak = rssi;
        v.peakT = now;
      } else if (v.peak - rssi >= cfg.crossDropDb && now - v.peakT >= 1.5) {
        final ev = _close(name, v, now);
        if (ev != null) events.add(ev);
      }
    });

    for (final name in _visits.keys.toList()) {
      final v = _visits[name]!;
      if (now - v.lastT >= cfg.crossGapS) {
        final ev = _close(name, v, now);
        if (ev != null) events.add(ev);
      }
    }
    stableSort<Crossing>(events, (a, b) => a.crossedAt.compareTo(b.crossedAt));
    return events;
  }

  Crossing? _close(String name, _Visit v, double now) {
    _visits.remove(name);
    if (v.reads < cfg.crossMinReads || v.peak < _threshold(name) - 3.0) return null;
    final last = _lastEmit[name];
    if (last != null && v.peakT - last < cfg.crossRefractoryS) return null;
    _lastEmit[name] = v.peakT;
    final b = db[name]!;
    return Crossing(name, b.floor, b.x, b.y, v.peak, v.peakT, now);
  }

  /// Beacons with an open visit, strongest first.
  List<String> nearby() {
    final names = _visits.keys.toList();
    stableSort<String>(names, (a, b) => _visits[b]!.peak.compareTo(_visits[a]!.peak));
    return names;
  }

  /// Close every open visit (end of session).
  List<Crossing> flush(double now) {
    final out = <Crossing>[];
    for (final name in _visits.keys.toList()) {
      final ev = _close(name, _visits[name]!, now);
      if (ev != null) out.add(ev);
    }
    stableSort<Crossing>(out, (a, b) => a.crossedAt.compareTo(b.crossedAt));
    return out;
  }
}
