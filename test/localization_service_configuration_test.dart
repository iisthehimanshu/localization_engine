import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:localization_engine/localization_engine.dart';

void main() {
  group('LocalizationServiceConfiguration', () {
    test('round-trips an indefinite configuration', () {
      const configuration = LocalizationServiceConfiguration(
        venueName: 'Iwayplus',
        baseUrl: 'https://dev.iwayplus.in',
        mode: LocalizationMode.bothGPSandBLE,
        surroundingDeviceScanInterval: Duration(seconds: 25),
      );

      final restored = LocalizationServiceConfiguration.fromJson(
        configuration.toJson(),
      );

      expect(restored.venueName, configuration.venueName);
      expect(restored.baseUrl, configuration.baseUrl);
      expect(restored.mode, LocalizationMode.bothGPSandBLE);
      expect(restored.stopAt, isNull);
      expect(
          restored.surroundingDeviceScanInterval, const Duration(seconds: 25));
    });

    test('carries reportTracking, defaulting to on for older saves', () {
      const off = LocalizationServiceConfiguration(
        venueName: 'DEPwd',
        mode: LocalizationMode.bothGPSandBLE,
        reportTracking: false,
      );
      final restored = LocalizationServiceConfiguration.fromJson(
        jsonDecode(jsonEncode(off.toJson())) as Map<String, Object?>,
      );
      expect(restored.reportTracking, isFalse);

      final saved = off.toJson()..remove('reportTracking');
      expect(LocalizationServiceConfiguration.fromJson(saved).reportTracking, isTrue);

      expect(
        () => LocalizationServiceConfiguration.fromJson(
            off.toJson()..['reportTracking'] = 'no'),
        throwsFormatException,
      );
    });

    test('carries the venue beacons to the background isolate', () {
      const configuration = LocalizationServiceConfiguration(
        venueName: 'IITDelhi',
        mode: LocalizationMode.onlyBle,
        beacons: [
          {'name': 'IW001', 'buildingID': 'b1', 'floor': 2},
        ],
      );

      final restored = LocalizationServiceConfiguration.fromJson(
        jsonDecode(jsonEncode(configuration.toJson())) as Map<String, Object?>,
      );

      expect(restored.beacons, [
        {'name': 'IW001', 'buildingID': 'b1', 'floor': 2},
      ]);
    });

    test('a configuration saved before beacons were carried has none', () {
      final restored = LocalizationServiceConfiguration.fromJson(
        <String, Object?>{'venueName': 'IITDelhi', 'mode': 'onlyBle'},
      );
      expect(restored.beacons, isNull);
    });

    test('rejects beacons that are not a list of objects', () {
      expect(
        () => LocalizationServiceConfiguration.fromJson(<String, Object?>{
          'venueName': 'IITDelhi',
          'mode': 'onlyBle',
          'beacons': ['IW001'],
        }),
        throwsFormatException,
      );
    });

    for (final mode in LocalizationMode.values) {
      test('restores ${mode.name} mode', () {
        final configuration = LocalizationServiceConfiguration(
          venueName: 'Iwayplus',
          mode: mode,
        );

        final restored = LocalizationServiceConfiguration.fromJson(
          configuration.toJson(),
        );

        expect(restored.mode, mode);
      });
    }

    test('restores an already-expired absolute deadline', () {
      final stopAt = DateTime.now().subtract(const Duration(minutes: 1));
      final configuration = LocalizationServiceConfiguration(
        venueName: 'Iwayplus',
        mode: LocalizationMode.onlyGps,
        stopAt: stopAt,
      );

      final restored = LocalizationServiceConfiguration.fromJson(
        configuration.toJson(),
      );

      expect(
        restored.stopAt?.millisecondsSinceEpoch,
        stopAt.millisecondsSinceEpoch,
      );
      expect(restored.stopAt!.isBefore(DateTime.now()), isTrue);
    });

    test('rejects unknown modes', () {
      expect(
        () => LocalizationServiceConfiguration.fromJson(
          const <String, Object?>{
            'venueName': 'Iwayplus',
            'mode': 'unsupported',
          },
        ),
        throwsFormatException,
      );
    });

    test('rejects a non-positive surrounding-device interval', () {
      expect(
        () => LocalizationServiceConfiguration.fromJson(
          const <String, Object?>{
            'venueName': 'Iwayplus',
            'mode': 'bothGPSandBLE',
            'surroundingDeviceScanIntervalMs': 0,
          },
        ),
        throwsFormatException,
      );
    });
  });

  group('LocalizationBackgroundService validation', () {
    test('rejects zero duration before accessing platform services', () {
      expect(
        LocalizationBackgroundService.start(
          venueName: 'Iwayplus',
          duration: Duration.zero,
        ),
        throwsArgumentError,
      );
    });

    test('rejects negative duration before accessing platform services', () {
      expect(
        LocalizationBackgroundService.start(
          venueName: 'Iwayplus',
          duration: const Duration(seconds: -1),
        ),
        throwsArgumentError,
      );
    });

    test('rejects zero surrounding-device interval before platform access', () {
      expect(
        LocalizationBackgroundService.start(
          venueName: 'Iwayplus',
          surroundingDeviceScanInterval: Duration.zero,
        ),
        throwsArgumentError,
      );
    });
  });
}
