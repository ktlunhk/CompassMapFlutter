import 'package:compass_map/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseCoordinates', () {
    test('plain pair', () {
      final r = parseCoordinates('22.3193, 114.1694')!;
      expect(r.$1, closeTo(22.3193, 1e-9));
      expect(r.$2, closeTo(114.1694, 1e-9));
      expect(r.$3, isFalse);
    });
    test('geo link with q', () {
      final r = parseCoordinates('geo:0,0?q=22.3193,114.1694')!;
      expect(r.$1, closeTo(22.3193, 1e-9));
    });
    test('maps pin beats viewport', () {
      final r = parseCoordinates(
        'https://www.google.com/maps/@22.0,114.0,17z/data=!3d22.3193!4d114.1694',
      )!;
      expect(r.$1, closeTo(22.3193, 1e-9));
      expect(r.$2, closeTo(114.1694, 1e-9));
    });
    test('swapped pair corrected', () {
      final r = parseCoordinates('114.1694, 22.3193')!;
      expect(r.$1, closeTo(22.3193, 1e-9));
      expect(r.$3, isTrue);
    });
    test('garbage rejected', () {
      expect(parseCoordinates('hello'), isNull);
      expect(parseCoordinates('999, 999'), isNull);
    });
  });

  group('geo math', () {
    test('haversine known distance', () {
      // Hong Kong to Shenzhen roughly 30 km.
      final d = haversineM(22.3193, 114.1694, 22.5431, 114.0579);
      expect(d, greaterThan(25000));
      expect(d, lessThan(35000));
    });
    test('bearing north and east', () {
      expect(bearingDeg(22.0, 114.0, 23.0, 114.0), closeTo(0, 0.1));
      expect(bearingDeg(0, 0, 0, 1), closeTo(90, 0.1));
    });
    test('cardinal', () {
      expect(cardinal(0), 'N');
      expect(cardinal(90), 'E');
      expect(cardinal(359), 'N');
    });
  });

  group('Spot json', () {
    test('round trip and validation', () {
      final s = Spot.fromJson({
        'name': 'Home',
        'lat': 22.3,
        'lon': 114.1,
        'time': 5,
      })!;
      expect(s.name, 'Home');
      expect(Spot.fromJson({'name': 'x', 'lat': 999, 'lon': 0}), isNull);
    });
  });
}
