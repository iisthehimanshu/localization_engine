/// Real-time API — call [RealtimeEstimator.update] once per second with
/// whatever arrived in that second.
///
/// ```dart
/// final rt = RealtimeEstimator.fromSources(
///   beaconsCsv: await rootBundle.loadString('assets/beacons.csv'),
///   building: jsonDecode(await rootBundle.loadString('assets/venue.geojson')),
/// );
/// Timer.periodic(const Duration(seconds: 1), (_) {
///   final now = DateTime.now().microsecondsSinceEpoch / 1e6;
///   final out = rt.update(now, scans: drainScans(), stepCount: pedometerTotal,
///                         headingDeg: compassDeg);
///   final ekf = out[EstimatorMode.ekf];
///   // ekf.x, ekf.y, ekf.floor, ekf.headingDeg, ekf.crossings ...
/// });
/// ```
///
/// The BLE window is a rolling buffer inside the engine (3-6 s, adapted to
/// the phone's scan rate: `adaptiveWindow`), so pass only the scans that are
/// new since the previous call. `stepCount` is
/// the cumulative step-counter value; the delta since the previous call is
/// spread evenly over the interval (a counter reset just re-baselines).
import 'beacons.dart';
import 'building.dart';
import 'config.dart';
import 'engine.dart';
import 'types.dart';

class RealtimeEstimator {
  FusionEngine engine;
  double? _lastT;
  int? _lastCount;
  Map<EstimatorMode, Estimate> latest = {};

  RealtimeEstimator(Map<String, Beacon> beacons,
      {BuildingMap? building,
      FusionConfig? config,
      Iterable<EstimatorMode> modes = EstimatorMode.values})
      : engine = FusionEngine(beacons, map: building, config: config, modes: modes);

  /// Build from the beacon CSV text and the decoded building JSON.
  /// For a large venue, build the [BuildingMap] in an isolate instead and use
  /// the main constructor.
  factory RealtimeEstimator.fromSources(
      {required String beaconsCsv,
      Map<String, dynamic>? building,
      FusionConfig? config,
      Iterable<EstimatorMode> modes = EstimatorMode.values}) {
    final cfg = config ?? FusionConfig();
    final map = building == null ? null : BuildingMap.fromGeojson(building, cfg);
    return RealtimeEstimator(loadBeaconsCsv(beaconsCsv), building: map, config: cfg, modes: modes);
  }

  FusionConfig get config => engine.cfg;

  /// Feed one interval of data and get every mode's estimate at [now]
  /// (epoch seconds). [steps] may carry explicit step timestamps instead of,
  /// or in addition to, [stepCount].
  Map<EstimatorMode, Estimate> update(double now,
      {Iterable<BleScan> scans = const [],
      int? stepCount,
      double? headingDeg,
      List<double>? steps}) {
    for (final s in scans) {
      engine.pushBle(s.name, s.rssi, s.t ?? now);
    }
    final stepTimes = <double>[...?steps]..sort();
    if (stepCount != null) {
      final lc = _lastCount;
      if (lc != null && stepCount >= lc) {
        final n = stepCount - lc;
        final t0 = _lastT ?? now - 1.0;
        for (var k = 0; k < n; k++) {
          stepTimes.add(t0 + (now - t0) * (k + 1) / n);
        }
      }
      _lastCount = stepCount; // first call / counter reset -> new baseline
    }
    for (final t in stepTimes) {
      engine.pushStep(t, headingDeg);
    }
    _lastT = now;
    latest = engine.tick(now);
    return latest;
  }

  /// End of session: flush beacon visits that are still open.
  Map<EstimatorMode, List<Crossing>> close(double now) => engine.finish(now);

  /// Start a fresh session with the same beacons / building / config.
  void reset() {
    final e = engine;
    engine = FusionEngine(e.beacons,
        map: e.map, config: e.cfg, modes: e.filters.keys.toList(), autoScale: false);
    _lastT = null;
    _lastCount = null;
    latest = {};
  }
}
