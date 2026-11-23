/// Beacon list loader.
///
/// Accepts either CSV layout:
///   name,lx,ly,lat,lon,floor[,connector]                      (current)
///   Name,Local Coordinates("x,y"),Global Coordinates("lat,lon"),...,Floor  (legacy export)
///
/// Or build `Map<String, Beacon>` yourself from your API.
import 'geometry.dart';
import 'types.dart';

List<List<String>> _parseCsv(String text) {
  final rows = <List<String>>[];
  var row = <String>[];
  final cur = StringBuffer();
  var quoted = false;
  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    if (quoted) {
      if (ch == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          cur.write('"');
          i++;
        } else {
          quoted = false;
        }
      } else {
        cur.write(ch);
      }
    } else if (ch == '"') {
      quoted = true;
    } else if (ch == ',') {
      row.add(cur.toString());
      cur.clear();
    } else if (ch == '\n' || ch == '\r') {
      if (ch == '\r' && i + 1 < text.length && text[i + 1] == '\n') i++;
      row.add(cur.toString());
      rows.add(row);
      row = <String>[];
      cur.clear();
    } else {
      cur.write(ch);
    }
  }
  if (cur.isNotEmpty || row.isNotEmpty) {
    row.add(cur.toString());
    rows.add(row);
  }
  return rows.where((r) => r.any((c) => c.trim().isNotEmpty)).toList();
}

double? _num(String s) {
  final t = s.trim();
  if (t.isEmpty) return null;
  return double.tryParse(t);
}

/// Parse a beacon CSV. Rows that can't be used are skipped and, if [problems]
/// is given, described there (e.g. "row 2: no beacon name").
Map<String, Beacon> loadBeaconsCsv(String text, [List<String>? problems]) {
  final rows = _parseCsv(text.startsWith('﻿') ? text.substring(1) : text);
  if (rows.isEmpty) throw const FormatException('The beacon CSV is empty.');
  final hdr = [for (final h in rows[0]) h.trim().toLowerCase()];
  int col(bool Function(String) pred) => hdr.indexWhere(pred);
  var iName = col((h) => h == 'name');
  if (iName < 0) iName = col((h) => h.contains('name'));
  final iLx = col((h) => h == 'lx'), iLy = col((h) => h == 'ly');
  final iLat = col((h) => h == 'lat'), iLon = col((h) => h == 'lon');
  final iLocal = col((h) => h.contains('local')), iGlobal = col((h) => h.contains('global'));
  final iFloor = col((h) => h.contains('floor'));
  if (iName < 0) throw const FormatException("The beacon CSV needs a 'name' column.");
  if (iLx < 0 && iLocal < 0) {
    throw const FormatException("The beacon CSV needs lx/ly columns (or a 'Local' \"x,y\" column).");
  }

  final out = <String, Beacon>{};
  for (var k = 1; k < rows.length; k++) {
    final r = rows[k];
    final line = k + 1;
    String g(int i) => (i >= 0 && i < r.length) ? r[i].trim() : '';
    final name = g(iName);
    if (name.isEmpty) {
      problems?.add('row $line: no beacon name');
      continue;
    }
    double? x, y, lat, lon;
    if (iLx >= 0) {
      x = _num(g(iLx));
      y = _num(g(iLy));
      lat = _num(g(iLat));
      lon = _num(g(iLon));
    } else {
      final p = g(iLocal).split(',').where((s) => s.trim().isNotEmpty).toList();
      if (p.length == 2) {
        x = _num(p[0]);
        y = _num(p[1]);
      }
      final q = g(iGlobal).split(',').where((s) => s.trim().isNotEmpty).toList();
      if (q.length == 2) {
        lat = _num(q[0]);
        lon = _num(q[1]);
      }
    }
    if (x == null || y == null) {
      problems?.add('row $line: $name has no usable x,y');
      continue;
    }
    var floor = 0;
    final fs = g(iFloor);
    if (fs.isNotEmpty) {
      try {
        floor = toInt(fs);
      } on FormatException {
        floor = 0;
      }
    }
    if (out.containsKey(name)) problems?.add('row $line: $name listed twice (last row kept)');
    out[name] = Beacon(name, x, y, floor, lat, lon);
  }
  if (out.isEmpty) throw const FormatException('No beacons with coordinates were found in the CSV.');
  return out;
}
