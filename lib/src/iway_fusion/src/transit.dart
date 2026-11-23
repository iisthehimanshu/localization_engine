/// Floor changes only through a lift, escalator, stair or ramp (port of transit.py).
///
/// While riding an escalator the phone hears the next floor's corridor beacons
/// beside it (or the floor below on the way down) long before the user steps
/// off; the floor vote alone then puts the user in that parallel corridor.
/// [FloorTransit] gates every floor change:
///   floor    "at a connector" = one of its beacons among the strongest
///            (>= transitNearDbm) or the BLE position within transitNearM.
///            Steps stopping at a connector (<= transitBoardMaxSteps in
///            transitBoardStillS; after walking transitRearmSteps since the start
///            or last arrival) starts TRANSIT at once: escalators and lifts carry
///            you, so the pedometer goes quiet before other floors are heard.
///            A vote for another floor starts TRANSIT only if the user was at a
///            connector recently and has hardly walked since (riding / waiting);
///            away from connectors it is refused (accepted only after
///            floorUnconnectedS of a persistent vote: a wrong first floor).
///   transit  floor stays the departure floor, position held at the connector.
///            Arrival on floor g when an exit beacon of a connector on g is among
///            the strongest (>= transitExitDbm), or the vote wants g and the user
///            walked transitArriveSteps since boarding; the position starts at
///            that exit connector (paired by name when possible). Vote back on the
///            departure floor + transitAbortSteps steps: didn't board.
/// Connectors come from the GeoJSON lift/escalator/stairs/ramp nodes, their
/// beacons are those within connectorRadiusM: no per-venue setup.
import 'building.dart';
import 'ble_core.dart';
import 'config.dart';
import 'geometry.dart';
import 'types.dart';

class TransitConnector {
  final String name, kind;
  final int floor;
  final double x, y;
  final Set<String> beacons;
  TransitConnector(this.name, this.kind, this.floor, this.x, this.y, this.beacons);
}

class FloorTransit {
  final FusionConfig cfg;
  final Map<int, List<TransitConnector>> conns = {};
  late final bool enabled;
  bool _transit = false;
  List<TransitConnector> _near = [];
  double? _nearT;
  int _nearSteps = 0;
  List<TransitConnector> entry = [];
  int? _fromFloor;
  double _tEnter = 0.0;
  int _stepsEnter = 0;
  double? _unconnectedSince;
  List<double>? holdXy;
  final List<double> _histT = []; // (t, total steps) for the step-pause test
  final List<int> _histS = [];
  int _armedSteps = 0; // step-pause boarding needs walking since the start / last arrival

  FloorTransit(this.cfg, BuildingMap? building, Map<String, Beacon> beacons) {
    final r = cfg.px(cfg.connectorRadiusM);
    if (building != null) {
      final floors = building.floors.keys.toList()..sort();
      for (final f in floors) {
        for (final cn in building.floors[f]!.connectors) {
          final bs = <String>{};
          for (final b in beacons.values) {
            if (b.floor != f) continue;
            final dx = b.x - cn.x, dy = b.y - cn.y;
            if (dx * dx + dy * dy <= r * r) bs.add(b.name);
          }
          conns.putIfAbsent(f, () => []).add(TransitConnector(cn.name, cn.kind, f, cn.x, cn.y, bs));
        }
      }
    }
    enabled = cfg.transitGate && conns.values.any((v) => v.isNotEmpty);
  }

  bool get active => _transit;

  List<MapEntry<double, String>> _ranked(Map<String, Agg> agg) {
    final r = <MapEntry<double, String>>[];
    agg.forEach((n, a) => r.add(MapEntry(a.level, n)));
    stableSort<MapEntry<double, String>>(r, (a, b) => b.key.compareTo(a.key));
    return r;
  }

  List<TransitConnector> _atConnectors(int fl, List<MapEntry<double, String>> ranked, List<double>? pos) {
    final top = ranked.take(cfg.transitNearRank);
    final lim = cfg.px(cfg.transitNearM);
    final out = <TransitConnector>[];
    for (final cn in conns[fl] ?? const <TransitConnector>[]) {
      var hit = false;
      for (final e in top) {
        if (e.key >= cfg.transitNearDbm && cn.beacons.contains(e.value)) {
          hit = true;
          break;
        }
      }
      if (!hit && pos != null) {
        final dx = pos[0] - cn.x, dy = pos[1] - cn.y;
        hit = dx * dx + dy * dy <= lim * lim;
      }
      if (hit) out.add(cn);
    }
    return out;
  }

  TransitConnector? _exit(int fl, List<MapEntry<double, String>> ranked) {
    for (final e in ranked.take(cfg.transitExitRank)) {
      if (e.key < cfg.transitExitDbm) continue;
      TransitConnector? best;
      for (final cn in conns[fl] ?? const <TransitConnector>[]) {
        if (cn.beacons.contains(e.value)) {
          if (entry.any((x) => x.name == cn.name)) return cn; // the connector boarded
          best ??= cn;
        }
      }
      if (best != null) return best;
    }
    return null;
  }

  TransitConnector? _paired(int fl) {
    for (final cn in conns[fl] ?? const <TransitConnector>[]) {
      if (entry.any((x) => x.name == cn.name)) return cn;
    }
    return null;
  }

  void _enter(double now, int cur, int steps) {
    _transit = true;
    entry = List.of(_near);
    _fromFloor = cur;
    _tEnter = now;
    _stepsEnter = steps;
    holdXy = [_near[0].x, _near[0].y];
    _unconnectedSince = null;
  }

  void _toFloorState() {
    _transit = false;
    holdXy = null;
  }

  /// [cur]: current floor; [best]: the vote's floor; [confirmed]: the vote would
  /// change floor now; [pos]: BLE position on cur; [steps]: total steps.
  /// Returns the floor to commit (or null) and its start position (or null).
  TransitDecision step(double now, int cur, int best, bool confirmed, Map<String, Agg> agg,
      List<double>? pos, int steps) {
    final ranked = _ranked(agg);
    _histT.add(now);
    _histS.add(steps);
    while (_histT.length > 1 && _histT[1] <= now - cfg.transitBoardStillS) {
      _histT.removeAt(0);
      _histS.removeAt(0);
    }
    final still = _histT[0] <= now - cfg.transitBoardStillS && steps - _histS[0] <= cfg.transitBoardMaxSteps;
    if (!_transit) {
      final at = _atConnectors(cur, ranked, pos);
      if (at.isNotEmpty) {
        _near = at;
        _nearT = now;
        _nearSteps = steps;
      }
      final nt0 = _nearT;
      final boarded = still &&
          nt0 != null &&
          now - nt0 <= cfg.transitBoardNearS &&
          steps - _nearSteps <= cfg.transitBoardMaxSteps &&
          steps - _armedSteps >= cfg.transitRearmSteps;
      if (boarded) {
        // steps stopped at a lift / escalator: riding
        _enter(now, cur, steps);
        return const TransitDecision(null, null);
      }
      if (best == cur || !confirmed) {
        if (best == cur) _unconnectedSince = null;
        return const TransitDecision(null, null);
      }
      final nt = _nearT;
      final recent = nt != null && now - nt <= cfg.transitRecentS && steps - _nearSteps <= cfg.transitMaxSteps;
      if (!recent) {
        // not at a lift / escalator / stair: refuse, unless it persists
        _unconnectedSince ??= now;
        if (now - _unconnectedSince! >= cfg.floorUnconnectedS) {
          _unconnectedSince = null;
          return TransitDecision(best, null);
        }
        return const TransitDecision(null, null);
      }
      _enter(now, cur, steps);
      // fall through: may arrive in the same tick
    }

    if (best != _fromFloor) {
      var ex = _exit(best, ranked);
      final walked = steps - _stepsEnter >= cfg.transitArriveSteps;
      if (ex != null || (walked && confirmed)) {
        ex ??= _paired(best);
        _toFloorState();
        _near = [];
        _nearT = null;
        _armedSteps = steps; // standing at the exit is not boarding again
        return TransitDecision(best, ex == null ? null : [ex.x, ex.y]);
      }
    } else if (steps - _stepsEnter >= cfg.transitAbortSteps) {
      _toFloorState(); // didn't board: walked on
      _near = [];
      _nearT = null;
      return const TransitDecision(null, null);
    }
    if (now - _tEnter > cfg.transitMaxS) {
      _toFloorState();
      return TransitDecision(best != _fromFloor ? best : null, null);
    }
    return const TransitDecision(null, null);
  }
}

class TransitDecision {
  final int? floor;
  final List<double>? seed;
  const TransitDecision(this.floor, this.seed);
}
