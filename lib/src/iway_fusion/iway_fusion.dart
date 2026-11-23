/// Real-time BLE + step indoor positioning core.
///
/// Main entry point: [RealtimeEstimator]. Five estimator modes
/// ([EstimatorMode.ble], [EstimatorMode.fused], [EstimatorMode.ekf],
/// [EstimatorMode.pf], [EstimatorMode.graphEkf]) run side by side from one BLE
/// core and report position, floor, heading, uncertainty and beacon crossings
/// once per tick.
///
/// Copied unchanged from the iway_fusion Dart package (lib/ of iway_fusion_dart),
/// which is not published. To update it, copy that package's lib/ over this
/// folder again; nothing here is edited by hand.
library iway_fusion;

export 'src/beacons.dart' show loadBeaconsCsv;
export 'src/ble_core.dart' show BleCore, CrossingDetector, Agg;
export 'src/building.dart' show BuildingMap, FloorMap, FloorGrid, NavGraph, Connector;
export 'src/config.dart' show FusionConfig;
export 'src/engine.dart' show FusionEngine;
export 'src/graph_ekf.dart' show GraphEkfFilter, GraphLocalizer, GraphFloorStates;
export 'src/network.dart' show FloorNetwork, NetworkMatcher;
export 'src/transit.dart' show FloorTransit, TransitConnector, TransitDecision;
export 'src/filters.dart'
    show EstimatorFilter, BleOnlyFilter, ComplementaryFilter, EkfFilter, ParticleFilter, FilterState;
export 'src/realtime.dart' show RealtimeEstimator;
export 'src/types.dart' show Beacon, BleScan, BleFix, Crossing, Estimate, EstimatorMode;
