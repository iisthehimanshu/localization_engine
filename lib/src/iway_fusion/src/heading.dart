/// Heading tracker (direction of travel).
///
///  * BLE track    — direction of the smoothed BLE position over a few seconds,
///                   only while walking and only for >= headingMinDispM.
///  * Magnetometer — per-step, good at turns; its offset to the map frame is
///                   learned online (offset ~ circular EMA of ble - mag),
///                   seeded from the map rotation fitted from beacon GPS.
///
/// Output per step: heading (rad, 0 = map up, clockwise) + 1-sigma (rad).
import 'dart:collection';
import 'dart:math' as math;

import 'config.dart';
import 'geometry.dart';

/// Heading for one step: radians (null = unknown yet) and its 1-sigma.
class HeadingStep {
  final double? heading;
  final double sigma;
  const HeadingStep(this.heading, this.sigma);
}

class HeadingTracker {
  final FusionConfig cfg;
  final bool useMag;
  final ListQueue<List<double>> _track = ListQueue<List<double>>(); // [t, x, y]
  double? bleHeading;
  double? bleT;
  double? _magOffset; // map_heading = mag + offset
  int _offsetN = 0;
  int _rejects = 0;
  double? _lastMag;
  double? heading;
  double sigma = radians(90.0);

  HeadingTracker(this.cfg, this.useMag, [double? magOffsetPrior]) : _magOffset = magOffsetPrior;

  void resetTrack() => _track.clear();

  double? _magHoldUntil; // compass ignored until (after a lift / escalator)

  /// Ignore the compass until [until] (motors and steel around lifts and
  /// escalators bend it); heading comes from BLE motion meanwhile.
  void holdMag(double until) {
    _magHoldUntil = until;
    heading = null;
    sigma = math.pi;
    bleHeading = null; // direction of travel on the old floor means nothing here
    bleT = null;
  }

  double? get magOffset => _magOffset;

  bool get magCalibrated => _magOffset != null && _offsetN >= cfg.magOffsetMinSamples;

  void observePosition(double t, double x, double y, bool walking) {
    _track.addLast([t, x, y]);
    while (_track.isNotEmpty && t - _track.first[0] > cfg.headingBaselineS) {
      _track.removeFirst();
    }
    if (!walking || _track.length < 2) return;
    final p0 = _track.first;
    final x0 = p0[1], y0 = p0[2];
    final disp = hypot(x - x0, y - y0);
    if (disp < cfg.px(cfg.headingMinDispM)) return;
    final raw = headingOf(x - x0, y - y0);
    var alpha = cfg.headingAlphaMin + 0.01 * disp;
    if (alpha > cfg.headingAlphaMax) alpha = cfg.headingAlphaMax;
    final bh = bleHeading;
    bleHeading = bh == null ? raw : wrapPi(bh + alpha * wrapPi(raw - bh));
    bleT = t;
    // learn the magnetometer offset from fresh, confident BLE motion
    final lm = _lastMag;
    if (useMag && lm != null && disp >= cfg.px(1.5 * cfg.headingMinDispM)) {
      final sample = wrapPi(raw - lm);
      final off = _magOffset;
      if (off == null) {
        _magOffset = sample;
        _offsetN = 1;
      } else {
        final err = wrapPi(sample - off);
        if (_offsetN >= cfg.magOffsetMinSamples && err.abs() > radians(cfg.magMaxDisagreeDeg)) {
          _rejects += 1; // outlier (local disturbance)
          if (_rejects >= 6) {
            // ...or the offset really moved
            _magOffset = sample;
            _offsetN = 1;
            _rejects = 0;
          }
        } else {
          var a = 1.0 / (_offsetN + 2);
          if (cfg.magOffsetAlpha > a) a = cfg.magOffsetAlpha;
          _magOffset = wrapPi(off + a * err);
          _offsetN += 1;
          _rejects = 0;
        }
      }
    }
    if (!magCalibrated) {
      heading = bleHeading;
      sigma = radians(35.0);
    }
  }

  /// Called once per detected step.
  HeadingStep onStep(double t, double? magDeg) {
    final hu = _magHoldUntil;
    final held = hu != null && t < hu;
    if (useMag && magDeg != null) {
      final lm = radians(magDeg);
      _lastMag = lm;
      final off = _magOffset;
      // compass too noisy while walking (magWhenWalking false): heading from the track only
      if (!held && cfg.magWhenWalking && off != null && (magCalibrated || bleHeading == null)) {
        // calibrated offset, or (cold start) the map-rotation prior from beacon GPS
        heading = wrapPi(lm + off);
        sigma = radians(magCalibrated ? 15.0 : 30.0);
        return HeadingStep(heading, sigma);
      }
    }
    if (bleHeading != null) {
      heading = bleHeading;
      final bt = bleT;
      final stale = bt == null || t - bt > 6.0;
      sigma = radians(stale ? 50.0 : 30.0);
    }
    return HeadingStep(heading, sigma);
  }

  double? mapOffsetDeg() {
    final o = _magOffset;
    return o == null ? null : degrees(o);
  }
}
