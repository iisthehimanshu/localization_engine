// IwayFusionEstimator (iway_fusion fed from this package's beacon model) and
// IwayVenueMaps.buildingJson (each building's slice of the venue data).
//
// Pure Dart: no Flutter binding needed.

import 'package:flutter_test/flutter_test.dart';
import 'package:localization_engine/localization_engine.dart' as le;
import 'package:localization_engine/src/iway_fusion/iway_fusion.dart' as iw;
import 'package:localization_engine/src/localizationAlgorithm/iway_fusion_estimator.dart';
import 'package:localization_engine/src/localizationAlgorithm/iway_venue_maps.dart';
import 'package:localization_engine/src/network/model/beaconData.dart';

Beacon _b(String name, String bid, int? floor, int x, int y,
        {double? lat, double? lon}) =>
    Beacon(
      name: name,
      buildingID: bid,
      floor: floor,
      coordinateX: x,
      coordinateY: y,
      properties: lat == null
          ? null
          : Properties(latitude: '$lat', longitude: '$lon'),
    );

/// Building A: a corridor of beacons 30 px apart on floor 0, one beacon on
/// floor 1. Building B: two beacons on its own grid. All carry GPS, laid out
/// so the per-floor pixel -> GPS fit is well conditioned.
Map<String, Beacon> _db() {
  final out = <String, Beacon>{};
  void add(Beacon b) => out[b.name!] = b;
  for (var i = 0; i < 6; i++) {
    add(_b('IWA0$i', 'A', 0, 100 + 30 * i, 100 + (i.isEven ? 0 : 20),
        lat: 17.0 + 0.00001 * (100 + (i.isEven ? 0 : 20)),
        lon: 78.0 + 0.00001 * (100 + 30 * i)));
  }
  add(_b('IWA10', 'A', 1, 100, 100));
  add(_b('IWB00', 'B', 0, 500, 500, lat: 18.0, lon: 79.0));
  add(_b('IWB01', 'B', 0, 530, 500, lat: 18.0, lon: 79.0003));
  add(_b('IWC00', 'C', null, 1, 1)); // no floor: ignored
  return out;
}

final _t0 = DateTime(2026, 11, 23, 10);

/// One second of readings at [sec], several per beacon so none is sparse.
Map<String, List<MapEntry<DateTime, int>>> _second(
    int sec, Map<String, int> rssi) {
  final out = <String, List<MapEntry<DateTime, int>>>{};
  rssi.forEach((name, r) {
    out[name] = [
      for (var k = 0; k < 3; k++)
        MapEntry(_t0.add(Duration(milliseconds: sec * 1000 + 300 * k)), r),
    ];
  });
  return out;
}

DateTime _at(int sec) => _t0.add(Duration(seconds: sec + 1));

void main() {
  group('IwayFusionEstimator', () {
    test('no known beacon -> null', () {
      final est = IwayFusionEstimator(beaconDb: _db());
      expect(est.update(_second(0, {'IWX99': -60}), now: _at(0)), isNull);
      expect(est.update(const {}, now: _at(1)), isNull);
    });

    test('standing next to a beacon puts the position near it', () {
      final est = IwayFusionEstimator(beaconDb: _db());
      IwayFusionFix? fix;
      for (var s = 0; s < 8; s++) {
        fix = est.update(
            _second(s, {'IWA02': -58, 'IWA01': -78, 'IWA03': -80}),
            now: _at(s));
      }
      expect(fix, isNotNull);
      expect(fix!.building, 'A');
      expect(fix.floor, 0);
      expect(fix.rank1Beacon, 'IWA02');
      expect(fix.rank1Rssi, -58);
      // IWA02 is at (160, 100).
      expect((fix.x - 160).abs(), lessThan(15));
      expect((fix.y - 100).abs(), lessThan(15));
      expect(fix.latitude, isNotNull);
      expect(fix.longitude, isNotNull);
      expect(fix.mode, iw.EstimatorMode.graphEkf);
    });

    test('RSSI given as a positive magnitude is read as negative dBm', () {
      final est = IwayFusionEstimator(beaconDb: _db());
      IwayFusionFix? fix;
      for (var s = 0; s < 5; s++) {
        fix = est.update(_second(s, {'IWA04': 60, 'IWA03': 82}), now: _at(s));
      }
      expect(fix?.rank1Beacon, 'IWA04');
      expect(fix?.rank1Rssi, -60);
    });

    test('switches building only past the margin, and says so once', () {
      final est = IwayFusionEstimator(beaconDb: _db());
      for (var s = 0; s < 2; s++) {
        expect(est.update(_second(s, {'IWA00': -65}), now: _at(s))?.building,
            'A');
      }
      for (var s = 2; s < 6; s++) {
        expect(
            est.update(_second(s, {'IWA00': -65, 'IWB00': -63}), now: _at(s))
                ?.building,
            'A',
            reason: 'B leads by 2 dB < 4 dB margin: stay in A');
      }
      // A goes quiet, B loud: switch once A's readings leave the window.
      final changes = <bool>[];
      String? last;
      for (var s = 6; s < 16; s++) {
        final fix = est.update(_second(s, {'IWB00': -60}), now: _at(s));
        if (fix != null) {
          changes.add(fix.buildingChanged);
          last = fix.building;
        }
      }
      expect(last, 'B');
      expect(changes.where((c) => c).length, 1);
    });

    test('null once the building has gone unheard for the window', () {
      final est = IwayFusionEstimator(beaconDb: _db());
      for (var s = 0; s < 4; s++) {
        est.update(_second(s, {'IWA01': -60}), now: _at(s));
      }
      expect(est.update(const {}, now: _at(5)), isNotNull,
          reason: 'short gap: position held');
      expect(est.update(const {}, now: _at(12)), isNull);
    });

    test('every mode, named through the public library, gives a position', () {
      for (final mode in le.EstimatorMode.values) {
        final est = IwayFusionEstimator(beaconDb: _db(), mode: mode);
        IwayFusionFix? fix;
        for (var s = 0; s < 4; s++) {
          fix = est.update(_second(s, {'IWA02': -60, 'IWA03': -75}), now: _at(s));
        }
        expect(fix, isNotNull, reason: mode.name);
        expect(fix!.building, 'A', reason: mode.name);
      }
    });

    test('mode is configurable; reset forgets the building', () {
      final est = IwayFusionEstimator(
          beaconDb: _db(), mode: iw.EstimatorMode.ekf);
      IwayFusionFix? fix;
      for (var s = 0; s < 3; s++) {
        fix = est.update(_second(s, {'IWB01': -60}), now: _at(s));
      }
      expect(fix?.mode, iw.EstimatorMode.ekf);
      expect(est.currentBuilding, 'B');
      est.reset();
      expect(est.currentBuilding, isNull);
    });
  });

  group('IwayVenueMaps.buildingJson', () {
    final geo = {
      'data': [
        {'building_ID': 'A', 'properties': {'level': 0}, 'id': 'a1'},
        {'building_ID': 'B', 'properties': {'level': 0}, 'id': 'b1'},
        {'properties': {'type': 'Boundary'}}, // no building: can't attribute
      ],
    };
    final annotation = {
      'masterGraph': {
        'A,10,10,0,17,78': ['A,20,10,0,17,78', 'B,5,5,0,18,79'],
        'B,5,5,0,18,79': ['A,10,10,0,17,78'],
      },
      'liftNodes': ['A,10,10,0,17,78,Lift - 1', 'B,5,5,0,18,79,Lift - 9'],
      'escalatorNodes': null,
    };
    final floorConfigs = [
      {'buildingId': 'A', 'floorNumber': 0, 'peakValley': -70},
      {'buildingId': 'B', 'floorNumber': 0, 'peakValley': -60},
    ];

    test('keeps only the building\'s elements, graph, connectors and floors',
        () {
      final j = IwayVenueMaps.buildingJson('A',
          venueGeoJson: geo,
          globalAnnotation: annotation,
          floorConfigs: floorConfigs)!;
      expect([for (final e in j['mappingElements']) e['id']], ['a1']);
      expect(j['masterGraph'], {
        'A,10,10,0,17,78': ['A,20,10,0,17,78'],
      });
      expect(j['liftNodes'], ['A,10,10,0,17,78,Lift - 1']);
      expect(j['escalatorNodes'], isEmpty);
      expect([for (final c in j['floorConfigs']) c['peakValley']], [-70]);
    });

    test('the result builds a map with the graph and connector', () {
      final j = IwayVenueMaps.buildingJson('A',
          venueGeoJson: geo,
          globalAnnotation: annotation,
          floorConfigs: floorConfigs)!;
      final map = iw.BuildingMap.fromGeojson(j);
      expect(map.floor(0)!.graph.nodes, hasLength(2));
      expect(map.floor(0)!.connectors.single.name, 'Lift - 1');
      expect(map.floor(0)!.peakValley, -70);
    });

    test('falls back to the annotation\'s own mapping elements', () {
      final j = IwayVenueMaps.buildingJson('A', globalAnnotation: {
        'mappingElements': [
          {'building_ID': 'A', 'id': 'old'},
        ],
      })!;
      expect([for (final e in j['mappingElements']) e['id']], ['old']);
    });

    test('nothing for the building -> null', () {
      expect(
          IwayVenueMaps.buildingJson('Z',
              venueGeoJson: geo, globalAnnotation: annotation),
          isNull);
      expect(IwayVenueMaps.buildingJson('A'), isNull);
    });
  });
}
