import 'dart:math' as math;

class Spot {
  Spot({
    required this.name,
    required this.lat,
    required this.lon,
    required this.time,
  });
  String name;
  double lat;
  double lon;
  int time; // millis when saved

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'lat': lat,
    'lon': lon,
    'time': time,
  };

  static Spot? fromJson(dynamic o) {
    if (o is! Map) return null;
    final lat = (o['lat'] as num?)?.toDouble();
    final lon = (o['lon'] as num?)?.toDouble();
    if (lat == null || lon == null || lat.isNaN || lon.isNaN) return null;
    if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
    var name = (o['name'] ?? 'Spot').toString();
    if (name.length > 40) name = name.substring(0, 40);
    return Spot(
      name: name,
      lat: lat,
      lon: lon,
      time: (o['time'] as num?)?.toInt() ?? 0,
    );
  }
}

class Fix {
  Fix({
    required this.lat,
    required this.lon,
    required this.accuracy,
    required this.timeMs,
    required this.provider,
    required this.isLastKnown,
    this.altitude = 0,
    this.speed = -1,
  });
  final double lat;
  final double lon;
  final double accuracy; // metres, 0 = unknown
  final int timeMs;
  final String provider;
  final bool isLastKnown;
  final double altitude;
  final double speed; // m/s, -1 = unknown

  bool get isStale => DateTime.now().millisecondsSinceEpoch - timeMs > 30000;
}

double haversineM(double lat1, double lon1, double lat2, double lon2) {
  const r = 6371000.0;
  final dLat = _rad(lat2 - lat1);
  final dLon = _rad(lon2 - lon1);
  final a =
      math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(_rad(lat1)) *
          math.cos(_rad(lat2)) *
          math.sin(dLon / 2) *
          math.sin(dLon / 2);
  return 2 * r * math.asin(math.min(1, math.sqrt(a)));
}

/// Initial bearing from point 1 to point 2, degrees clockwise from true north.
double bearingDeg(double lat1, double lon1, double lat2, double lon2) {
  final dLon = _rad(lon2 - lon1);
  final y = math.sin(dLon) * math.cos(_rad(lat2));
  final x =
      math.cos(_rad(lat1)) * math.sin(_rad(lat2)) -
      math.sin(_rad(lat1)) * math.cos(_rad(lat2)) * math.cos(dLon);
  return (math.atan2(y, x) * 180 / math.pi + 360) % 360;
}

double _rad(double d) => d * math.pi / 180;

String cardinal(double deg) {
  const dirs = <String>[
    'N',
    'NNE',
    'NE',
    'ENE',
    'E',
    'ESE',
    'SE',
    'SSE',
    'S',
    'SSW',
    'SW',
    'WSW',
    'W',
    'WNW',
    'NW',
    'NNW',
  ];
  return dirs[(((deg % 360) + 11.25) / 22.5).floor() % 16];
}

String fmtDist(double m) {
  if (m < 1000) return '${m.round()} m';
  if (m < 10000) return '${(m / 1000).toStringAsFixed(2)} km';
  return '${(m / 1000).toStringAsFixed(1)} km';
}

String fmtCoords(double lat, double lon) =>
    '${lat.toStringAsFixed(6)}, ${lon.toStringAsFixed(6)}';

/// Parses "lat, lon", "geo:lat,lon", "geo:0,0?q=lat,lon" and Google Maps
/// links. A !3dLAT!4dLON pin beats the @ viewport centre, and q= beats
/// the geo:0,0 placeholder (same rules as the Java app). Returns
/// (lat, lon, swapped) or null.
(double, double, bool)? parseCoordinates(String text) {
  var s = text.trim();
  if (s.isEmpty) return null;
  s = Uri.decodeFull(s);

  double? lat;
  double? lon;

  final pin = RegExp(r'!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)').firstMatch(s);
  if (pin != null) {
    lat = double.tryParse(pin.group(1)!);
    lon = double.tryParse(pin.group(2)!);
  }
  if (lat == null) {
    final q = RegExp(r'[?&]q=(-?\d+(?:\.\d+)?)[,\s]+(-?\d+(?:\.\d+)?)')
        .firstMatch(s);
    if (q != null) {
      lat = double.tryParse(q.group(1)!);
      lon = double.tryParse(q.group(2)!);
    }
  }
  if (lat == null) {
    final at = RegExp(r'@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)').firstMatch(s);
    if (at != null) {
      lat = double.tryParse(at.group(1)!);
      lon = double.tryParse(at.group(2)!);
    }
  }
  if (lat == null) {
    final pair = RegExp(r'(-?\d+(?:\.\d+)?)\s*[, ]\s*(-?\d+(?:\.\d+)?)')
        .firstMatch(s);
    if (pair != null) {
      lat = double.tryParse(pair.group(1)!);
      lon = double.tryParse(pair.group(2)!);
    }
  }
  if (lat == null || lon == null) return null;
  var swapped = false;
  if ((lat < -90 || lat > 90) &&
      lon >= -90 &&
      lon <= 90 &&
      lat >= -180 &&
      lat <= 180) {
    final t = lat;
    lat = lon;
    lon = t;
    swapped = true;
  }
  if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
  if (lat == 0 && lon == 0 && s.contains('geo:0,0')) return null;
  return (lat, lon, swapped);
}
