/// Plain value classes shared by the estimator.

/// One beacon from the venue's beacon list.
class Beacon {
  final String name;
  final double x; // floor-plan pixels
  final double y;
  final int floor;
  final double? lat;
  final double? lon;

  const Beacon(this.name, this.x, this.y, this.floor, [this.lat, this.lon]);
}

/// One BLE advertisement as received from the scanner.
class BleScan {
  final String name;
  final double rssi;

  /// Epoch seconds; null = "now" (the time passed to `update`).
  final double? t;

  const BleScan(this.name, this.rssi, [this.t]);
}

/// The BLE core's output for one tick.
class BleFix {
  final double t;
  final double x; // EMA-smoothed (BLE-only estimate)
  final double y;
  final double rawX; // recency-weighted centroid (measurement for EKF / PF)
  final double rawY;
  final int floor;
  final bool floorChanged;
  final String confidence; // high | medium | low
  final int nBeacons;
  final String topBeacon;
  final double topRssi;
  final bool walking;

  /// On a lift / escalator / stair: position held, floor not yet changed.
  final bool transit;

  const BleFix(this.t, this.x, this.y, this.rawX, this.rawY, this.floor, this.floorChanged,
      this.confidence, this.nBeacons, this.topBeacon, this.topRssi, this.walking, [this.transit = false]);
}

/// A detected beacon pass-by.
class Crossing {
  final String beacon;
  final int floor;
  final double x;
  final double y;
  final double peakRssi;

  /// Epoch seconds of the RSSI peak.
  final double crossedAt;

  /// Epoch seconds when the visit closed (latency = detectedAt - crossedAt).
  final double detectedAt;

  /// Closest approach of this mode's track to the beacon, metres.
  final double? distanceM;

  /// Track passed within `crossConfirmRadiusM`.
  final bool confirmed;

  const Crossing(this.beacon, this.floor, this.x, this.y, this.peakRssi, this.crossedAt,
      this.detectedAt,
      {this.distanceM, this.confirmed = true});

  Crossing withTrack(double? distanceM, bool confirmed) => Crossing(
      beacon, floor, x, y, peakRssi, crossedAt, detectedAt,
      distanceM: distanceM, confirmed: confirmed);

  Map<String, Object?> toJson() => {
        'beacon': beacon,
        'floor': floor,
        'x': x,
        'y': y,
        'peak_rssi': peakRssi,
        'crossed_at': crossedAt,
        'detected_at': detectedAt,
        'distance_m': distanceM,
        'confirmed': confirmed,
      };
}

/// The five estimator modes.
enum EstimatorMode { ble, fused, ekf, pf, graphEkf }

/// One mode's position estimate for one tick.
class Estimate {
  final EstimatorMode mode;
  final double t;
  final double x; // floor-plan pixels
  final double y;
  final int floor;

  /// Direction of travel: 0 = map up (-Y), clockwise, degrees.
  final double? headingDeg;
  final String confidence;
  final double? sigmaM;

  /// Projection onto the waypoint graph (null when no edge within snapRadiusM).
  final double? snapX;
  final double? snapY;
  final double? lat;
  final double? lon;
  final int stepCount;

  /// Beacon crossings reported in this tick.
  final List<Crossing> crossings;

  /// Beacons whose visit is open (currently nearby), strongest first.
  final List<String> nearby;

  /// Connector being ridden (lift / escalator / stair name), else null.
  final String? transit;

  const Estimate({
    required this.mode,
    required this.t,
    required this.x,
    required this.y,
    required this.floor,
    required this.headingDeg,
    required this.confidence,
    required this.sigmaM,
    required this.snapX,
    required this.snapY,
    required this.lat,
    required this.lon,
    required this.stepCount,
    required this.crossings,
    required this.nearby,
    this.transit,
  });

  Map<String, Object?> toJson() => {
        'mode': mode.name,
        't': t,
        'x': x,
        'y': y,
        'floor': floor,
        'heading_deg': headingDeg,
        'confidence': confidence,
        'sigma_m': sigmaM,
        'snap_x': snapX,
        'snap_y': snapY,
        'lat': lat,
        'lon': lon,
        'step_count': stepCount,
        'crossings': [for (final c in crossings) c.toJson()],
        'nearby': nearby,
        'transit': transit,
      };
}
