// iway_venue_maps.dart
// Builds iway_fusion's per-building map (walls, waypoint graph, lifts /
// escalators / stairs) from the venue data Data_Repository already serves.
//
// iway_fusion reads one JSON per building with `mappingElements`,
// `masterGraph`, the connector node lists and `floorConfigs`. Live, those come
// from three places:
//   * the venue GeoJSON (`get-indoor-geojson-venue`): every mapping element of
//     every building, under `data`, each tagged with its `building_ID`;
//   * each building's global annotation: `masterGraph` and the lift /
//     escalator / stairs / ramp nodes (its own `mappingElements` are being
//     dropped by the API);
//   * the venue's floor configs: the per-floor `peakValley` crossing level.

import 'package:data_repository/data_repository.dart';
import 'package:flutter/foundation.dart';

import '../data/data_repository_bridge.dart';
import '../iway_fusion/iway_fusion.dart' as iw;

class IwayVenueMaps {
  static const _connectorKeys = [
    'liftNodes',
    'escalatorNodes',
    'stairsNodes',
    'rampNodes',
  ];

  /// Each of [buildingIds]' map, for buildings with any map data.
  ///
  /// Cache-first. Anything that can't be had (offline with nothing cached, a
  /// failed request) just leaves that part out; a building with nothing is
  /// left out, and is then positioned without a map. Never throws.
  ///
  /// Main isolate only: Data_Repository opens Hive boxes.
  static Future<Map<String, iw.BuildingMap>> load(
      String venueName, Iterable<String> buildingIds) async {
    try {
      final venue = (await dataRepository()).venue;
      // unified_map_view stores the venue GeoJSON itself, tagged with the
      // host's data version; storing it here without that tag would make it
      // re-download every launch. So: its cached copy, else an unstored fetch.
      final geo = venue.cached(VenueData.venueGeoJson, venueName) ??
          await _try(() => venue.fetch(VenueData.venueGeoJson, venueName,
              store: false));
      final floorConfigs =
          await _try(() => venue.get(VenueData.floorConfigs, venueName));

      final sources = <String, Map<String, dynamic>>{};
      for (final bid in buildingIds.toSet()) {
        final annotation =
            await _try(() => venue.get(VenueData.globalAnnotation, bid));
        final json = buildingJson(bid,
            venueGeoJson: geo,
            globalAnnotation: annotation,
            floorConfigs: floorConfigs);
        if (json != null) sources[bid] = json;
      }
      if (sources.isEmpty) return {};
      // Rasterising the walkable grid takes a few hundred ms per building.
      return await compute(_buildMaps, sources);
    } catch (e) {
      debugPrint('IwayVenueMaps: no maps for $venueName: $e');
      return {};
    }
  }

  /// [buildingId]'s slice of the venue data, in the shape
  /// `BuildingMap.fromGeojson` reads. Null when there is nothing to build from.
  ///
  /// Every part is filtered to [buildingId]: a campus annotation can carry
  /// several buildings' graphs, and each building has its own pixel grid.
  @visibleForTesting
  static Map<String, dynamic>? buildingJson(
    String buildingId, {
    Object? venueGeoJson,
    Object? globalAnnotation,
    Object? floorConfigs,
  }) {
    final prefix = '$buildingId,';
    final ga = globalAnnotation is Map ? globalAnnotation : const {};

    final elements = <Object?>[
      for (final f in _features(venueGeoJson))
        if (f is Map && f['building_ID'] == buildingId) f,
    ];
    // Annotations from before the API dropped them still carry their own.
    if (elements.isEmpty) {
      for (final f in (ga['mappingElements'] as List? ?? const [])) {
        if (f is Map && (f['building_ID'] ?? buildingId) == buildingId) {
          elements.add(f);
        }
      }
    }

    final graph = <String, List<String>>{};
    final mg = ga['masterGraph'];
    if (mg is Map) {
      mg.forEach((key, nbrs) {
        if (key is! String || !key.startsWith(prefix)) return;
        graph[key] = [
          for (final n in (nbrs is List ? nbrs : const []))
            if (n is String && n.startsWith(prefix)) n,
        ];
      });
    }

    final out = <String, dynamic>{
      'mappingElements': elements,
      'masterGraph': graph,
      for (final k in _connectorKeys)
        k: [
          for (final s in (ga[k] is List ? ga[k] as List : const []))
            if (s is String && s.startsWith(prefix)) s,
        ],
      'floorConfigs': [
        for (final c in [
          ...(floorConfigs is List ? floorConfigs : const []),
          ...(ga['floorConfigs'] is List ? ga['floorConfigs'] as List : const []),
        ])
          if (c is Map && (c['buildingId'] ?? buildingId) == buildingId) c,
      ],
    };
    if (elements.isEmpty && graph.isEmpty) return null;
    return out;
  }

  static List<Object?> _features(Object? geo) {
    if (geo is List) return geo;
    if (geo is! Map) return const [];
    for (final k in const ['data', 'features', 'mappingElements']) {
      final v = geo[k];
      if (v is List) return v;
    }
    return const [];
  }

  static Future<Object?> _try(Future<Object?> Function() load) async {
    try {
      return await load();
    } catch (e) {
      debugPrint('IwayVenueMaps: $e');
      return null;
    }
  }
}

Map<String, iw.BuildingMap> _buildMaps(Map<String, Map<String, dynamic>> sources) {
  final out = <String, iw.BuildingMap>{};
  sources.forEach((bid, json) {
    try {
      out[bid] = iw.BuildingMap.fromGeojson(json);
    } catch (e) {
      debugPrint('IwayVenueMaps: map for $bid not built: $e');
    }
  });
  return out;
}
