/// Small math helpers.
///
/// Heading convention (whole package): radians, 0 = map "up" (-Y), clockwise.
///     dx =  sin(h) * L
///     dy = -cos(h) * L
import 'dart:math' as math;

const double twoPi = 2.0 * math.pi;
const double _degToRad = math.pi / 180.0;
const double _radToDeg = 180.0 / math.pi;

double radians(double deg) => deg * _degToRad;
double degrees(double rad) => rad * _radToDeg;

/// Wrap an angle to [-pi, pi). Dart's % on doubles is non-negative for a
/// positive divisor, like Python's.
double wrapPi(double a) => (a + math.pi) % twoPi - math.pi;

double headingOf(double dx, double dy) => math.atan2(dx, -dy);

double hypot(double x, double y) => math.sqrt(x * x + y * y);

/// Heading in degrees, [0, 360).
double toDeg360(double h) => degrees(h) % 360.0;

/// (qx, qy, distance) of the closest point on segment AB to P.
List<double> projectOnSegment(
    double px, double py, double ax, double ay, double bx, double by) {
  final vx = bx - ax, vy = by - ay;
  final l2 = vx * vx + vy * vy;
  double t = 0.0;
  if (l2 != 0) {
    t = ((px - ax) * vx + (py - ay) * vy) / l2;
    if (t < 0.0) t = 0.0;
    if (t > 1.0) t = 1.0;
  }
  final qx = ax + t * vx, qy = ay + t * vy;
  return [qx, qy, hypot(px - qx, py - qy)];
}

/// Gaussian elimination with partial pivoting (small systems only).
List<double> solveLinear(List<List<double>> a, List<double> b) {
  final n = b.length;
  final m = [
    for (var i = 0; i < n; i++) [...a[i], b[i]]
  ];
  for (var c = 0; c < n; c++) {
    var p = c;
    for (var r = c + 1; r < n; r++) {
      if (m[r][c].abs() > m[p][c].abs()) p = r;
    }
    final tmp = m[c];
    m[c] = m[p];
    m[p] = tmp;
    final piv = m[c][c];
    if (piv.abs() < 1e-12) throw StateError('singular system');
    for (var r = c + 1; r < n; r++) {
      final f = m[r][c] / piv;
      for (var k = c; k <= n; k++) {
        m[r][k] -= f * m[c][k];
      }
    }
  }
  final x = List<double>.filled(n, 0.0);
  for (var r = n - 1; r >= 0; r--) {
    var s = m[r][n];
    for (var k = r + 1; k < n; k++) {
      s -= m[r][k] * x[k];
    }
    x[r] = s / m[r][r];
  }
  return x;
}

/// Least-squares affine map (x, y) -> (u, v). Used for pixel -> GPS.
class Affine2D {
  final List<double> cu; // u = cu0*x + cu1*y + cu2
  final List<double> cv;

  Affine2D(this.cu, this.cv);

  static Affine2D fit(List<List<double>> src, List<List<double>> dst) {
    final ata = [
      for (var i = 0; i < 3; i++) List<double>.filled(3, 0.0)
    ];
    final atu = List<double>.filled(3, 0.0);
    final atv = List<double>.filled(3, 0.0);
    for (var k = 0; k < src.length; k++) {
      final row = [src[k][0], src[k][1], 1.0];
      final u = dst[k][0], v = dst[k][1];
      for (var i = 0; i < 3; i++) {
        for (var j = 0; j < 3; j++) {
          ata[i][j] += row[i] * row[j];
        }
        atu[i] += row[i] * u;
        atv[i] += row[i] * v;
      }
    }
    return Affine2D(solveLinear(ata, atu), solveLinear(ata, atv));
  }

  List<double> apply(double x, double y) =>
      [cu[0] * x + cu[1] * y + cu[2], cv[0] * x + cv[1] * y + cv[2]];
}

/// Seedable RNG with explicit Box-Muller.
class Rng {
  final math.Random _r;
  double? _spare;

  Rng(int seed) : _r = math.Random(seed);

  double uniform() => _r.nextDouble();

  double gauss() {
    final s = _spare;
    if (s != null) {
      _spare = null;
      return s;
    }
    final u1 = math.max(_r.nextDouble(), 1e-12);
    final u2 = _r.nextDouble();
    final mag = math.sqrt(-2.0 * math.log(u1));
    _spare = mag * math.sin(twoPi * u2);
    return mag * math.cos(twoPi * u2);
  }
}

/// Stable sort (Dart's List.sort is not guaranteed stable; ties between equal
/// RSSI values are common and their order changes which beacons are used).
void stableSort<T>(List<T> list, int Function(T a, T b) compare) {
  if (list.length < 2) return;
  final idx = List<int>.generate(list.length, (i) => i);
  final copy = List<T>.of(list);
  idx.sort((i, j) {
    final c = compare(copy[i], copy[j]);
    return c != 0 ? c : i.compareTo(j);
  });
  for (var k = 0; k < idx.length; k++) {
    list[k] = copy[idx[k]];
  }
}

/// JSON numbers may arrive as int or double (or numeric strings).
double toDouble(Object? v) {
  if (v is num) return v.toDouble();
  if (v is String) return double.parse(v.trim());
  throw FormatException('not a number: $v');
}

int toInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return double.parse(v.trim()).truncate();
  throw FormatException('not an integer: $v');
}
