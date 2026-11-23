// iway_fusion_estimator.dart
// Indoor position from the iway_fusion engine (lib/src/iway_fusion), fed from
// this package's [Beacon] model and grouped scan data.
//
// iway_fusion places one building at a time: its beacons carry a floor but no
// building, and every floor is assumed to share one floor-plan grid. A venue
// here can have several buildings, each on its own grid, so this runs one
// iway_fusion engine per building and picks the building first.
//
// Usage:
//   final est = IwayFusionEstimator(beaconDb: localization.apibeaconmap,
//                                   buildingMaps: maps);
//   final fix = est.update(groupedReadings, now: DateTime.now());
//   if (fix != null) { x = fix.x; y = fix.y; }

import 'dart:collection';

import '../iway_fusion/iway_fusion.dart' as iw;
import '../network/model/beaconData.dart';

/// One position, as [IwayFusionEstimator.update] returns it.
class IwayFusionFix {
  /// Floor-plan coordinates in [building]'s grid.
  final double x, y;

  /// Building the position was resolved in.
  final String building;

  /// Floor the position was resolved on.
  final int floor;

  /// GPS position, fitted per floor from the beacons' latitude/longitude.
  /// Null when the floor has too few beacons with GPS.
  final double? latitude, longitude;

  /// True on the update that switched to a different building.
  final bool buildingChanged;

  /// True on the update that switched to a different floor in [building].
  final bool floorChanged;

  /// Strongest beacon on [floor] in the engine's current BLE window.
  final String? rank1Beacon;

  /// Its spike-clipped peak RSSI in dBm.
  final double? rank1Rssi;

  /// "high" | "medium" | "low"
  final String confidence;

  /// Estimated position error in metres, when the mode reports one.
  final double? sigmaM;

  /// Direction of travel, degrees clockwise from map up, when known.
  final double? headingDeg;

  /// Lift / escalator / stairs being ridden, else null. While set, the
  /// position is held at the connector and [floor] is the departure floor.
  final String? transit;

  /// The iway_fusion mode this position came from.
  final iw.EstimatorMode mode;

  const IwayFusionFix({
    required this.x,
    required this.y,
    required this.building,
    required this.floor,
    required this.latitude,
    required this.longitude,
    required this.buildingChanged,
    required this.floorChanged,
    required this.rank1Beacon,
    required this.rank1Rssi,
    required this.confidence,
    required this.sigmaM,
    required this.headingDeg,
    required this.transit,
    required this.mode,
  });

  @override
  String toString() => 'pos=(${x.toStringAsFixed(1)}, ${y.toStringAsFixed(1)}) '
      'bid=$building floor=$floor mode=${mode.name} conf=$confidence '
      'b1=$rank1Beacon${transit != null ? ' transit=$transit' : ''}'
      '${floorChanged ? ' FLOOR-SWITCH' : ''}'
      '${buildingChanged ? ' BUILDING-SWITCH' : ''}';
}

class _Heard {
  final double t;
  final String name;
  final String building;
  final double rssi;
  const _Heard(this.t, this.name, this.building, this.rssi);
}

/// Indoor positioning with iway_fusion, one engine per building.
class IwayFusionEstimator {
  /// Which iway_fusion estimate is reported. Graph EKF holds the path when
  /// beacons are dead and keeps the position on the waypoint graph; on a
  /// building with no map it behaves like the EKF.
  final iw.EstimatorMode mode;

  /// Force a building. Null picks it from the strongest beacons.
  final String? building;

  /// Settings for each building's engine. Called once per engine, because the
  /// engine writes its map scale into the config it is given.
  final iw.FusionConfig Function() _config;

  final Map<String, Map<String, iw.Beacon>> _beaconsByBuilding = {};
  final Map<String, String> _buildingOf = {};
  final Map<String, iw.BuildingMap> _maps;
  final Map<String, iw.RealtimeEstimator> _engines = {};

  final ListQueue<_Heard> _heard = ListQueue<_Heard>();
  String? _currBuilding;
  int? _lastFloor;

  /// How long readings count toward the building choice, and how long the
  /// chosen building may go unheard before [update] returns null. Matches
  /// iway_fusion's longest BLE window.
  static const double _windowS = 6.0;

  /// dB the strongest beacon of another building must beat the current one's
  /// by before switching. Stops flapping at a shared boundary.
  static const double _buildingSwitchMarginDb = 4.0;

  /// [beaconDb] maps beacon name to beacon; beacons without a building, floor
  /// or floor-plan position are ignored. [buildingMaps] gives each building's
  /// walls, waypoint graph and lifts / escalators (see
  /// `IwayVenueMaps`); a building without one is still positioned, without
  /// wall checks, network matching or connector-gated floor changes.
  IwayFusionEstimator({
    required Map<String, Beacon> beaconDb,
    Map<String, iw.BuildingMap> buildingMaps = const {},
    this.mode = iw.EstimatorMode.graphEkf,
    this.building,
    iw.FusionConfig Function()? config,
  })  : _maps = buildingMaps,
        _config = config ?? iw.FusionConfig.new {
    beaconDb.forEach((name, b) {
      final bid = b.buildingID;
      final x = b.coordinateX, y = b.coordinateY, floor = b.floor;
      if (bid == null || x == null || y == null || floor == null) return;
      final lat = double.tryParse(b.properties?.latitude ?? '');
      final lon = double.tryParse(b.properties?.longitude ?? '');
      (_beaconsByBuilding[bid] ??= {})[name] =
          iw.Beacon(name, x.toDouble(), y.toDouble(), floor, lat, lon);
      _buildingOf[name] = bid;
    });
  }

  /// Buildings that have a map.
  Iterable<String> get mappedBuildings => _maps.keys;

  /// Building of the last position, or null before the first.
  String? get currentBuilding => _currBuilding;

  /// Feed the readings that arrived since the previous call and get the
  /// position at [now] (default: the wall clock).
  ///
  /// [readings] maps beacon name to its (timestamp, RSSI) readings, as
  /// `groupByDevice` produces them. RSSI may be given with either sign.
  /// [stepCount] is a running pedometer total and [headingDeg] a compass
  /// reading (degrees from north); both are optional and only sharpen the
  /// estimate when present.
  ///
  /// Returns null until a known beacon is heard, and again once the chosen
  /// building has gone unheard for 6 s.
  IwayFusionFix? update(
    Map<String, List<MapEntry<DateTime, int>>> readings, {
    DateTime? now,
    int? stepCount,
    double? headingDeg,
  }) {
    final t = _seconds(now ?? DateTime.now());

    // ── 1. Split readings by building ──────────────────────────────────────
    final scans = <String, List<iw.BleScan>>{};
    readings.forEach((name, entries) {
      final bid = _buildingOf[name];
      if (bid == null) return;
      for (final e in entries) {
        final rssi = -e.value.abs().toDouble();
        final ts = _seconds(e.key);
        (scans[bid] ??= []).add(iw.BleScan(name, rssi, ts));
        _heard.addLast(_Heard(ts, name, bid, rssi));
      }
    });
    while (_heard.isNotEmpty && _heard.first.t < t - _windowS) {
      _heard.removeFirst();
    }

    // ── 2. Pick the building ───────────────────────────────────────────────
    final target = building ?? _selectBuilding();
    if (target == null || !_beaconsByBuilding.containsKey(target)) return null;
    final buildingChanged = _currBuilding != null && _currBuilding != target;
    if (buildingChanged) _lastFloor = null;
    _currBuilding = target;

    // ── 3. Tick every building heard this second, plus the chosen one ──────
    // Engines of other buildings keep running on their own beacons, so a
    // building switch lands on an engine that is already settled.
    Map<iw.EstimatorMode, iw.Estimate>? out;
    for (final bid in {...scans.keys, target}) {
      final r = _engine(bid).update(t,
          scans: scans[bid] ?? const [],
          stepCount: stepCount,
          headingDeg: headingDeg);
      if (bid == target) out = r;
    }

    // iway_fusion holds its last position through a scan gap indefinitely;
    // past the window that position is stale, not held.
    if (!_heard.any((h) => h.building == target)) return null;
    final est = out?[mode] ?? out?[iw.EstimatorMode.ble];
    if (est == null) return null;

    final floorChanged = _lastFloor != null && _lastFloor != est.floor;
    _lastFloor = est.floor;

    // ── 4. Strongest beacon on the estimate's floor ────────────────────────
    final engine = _engines[target]!.engine;
    final db = _beaconsByBuilding[target]!;
    String? rank1;
    double? rank1Rssi;
    engine.core.window(t, engine.core.win).forEach((name, agg) {
      if (db[name]?.floor != est.floor) return;
      if (rank1Rssi == null || agg.level > rank1Rssi!) {
        rank1 = name;
        rank1Rssi = agg.level;
      }
    });

    var lat = est.lat, lon = est.lon;
    if (lat == null || lon == null) {
      final b = rank1 == null ? null : db[rank1];
      lat = b?.lat;
      lon = b?.lon;
    }

    return IwayFusionFix(
      x: est.x,
      y: est.y,
      building: target,
      floor: est.floor,
      latitude: lat,
      longitude: lon,
      buildingChanged: buildingChanged,
      floorChanged: floorChanged,
      rank1Beacon: rank1,
      rank1Rssi: rank1Rssi,
      confidence: est.confidence,
      sigmaM: est.sigmaM,
      headingDeg: est.headingDeg,
      transit: est.transit,
      mode: est.mode,
    );
  }

  /// End of session: drops every engine and all buffered readings.
  void reset() {
    _engines.clear();
    _heard.clear();
    _currBuilding = null;
    _lastFloor = null;
  }

  iw.RealtimeEstimator _engine(String bid) =>
      _engines[bid] ??= iw.RealtimeEstimator(
        _beaconsByBuilding[bid]!,
        building: _maps[bid],
        config: _config(),
        // BLE only is cheap and is the fallback while [mode] is not ready.
        modes: {mode, iw.EstimatorMode.ble},
      );

  /// The building whose strongest beacon (mean RSSI over the window) is
  /// loudest, keeping the current one unless another beats it by
  /// [_buildingSwitchMarginDb].
  String? _selectBuilding() {
    final sum = <String, double>{}, n = <String, int>{};
    for (final h in _heard) {
      sum[h.name] = (sum[h.name] ?? 0) + h.rssi;
      n[h.name] = (n[h.name] ?? 0) + 1;
    }
    final best = <String, double>{};
    sum.forEach((name, s) {
      final mean = s / n[name]!;
      final bid = _buildingOf[name]!;
      if (mean > (best[bid] ?? -double.infinity)) best[bid] = mean;
    });
    if (best.isEmpty) return _currBuilding;
    final leader = best.entries.reduce((a, b) => a.value >= b.value ? a : b);
    final curr = _currBuilding;
    if (curr == null || !best.containsKey(curr)) return leader.key;
    return leader.value > best[curr]! + _buildingSwitchMarginDb ? leader.key : curr;
  }

  static double _seconds(DateTime d) => d.microsecondsSinceEpoch / 1e6;
}
