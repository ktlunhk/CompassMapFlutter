import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'models.dart';

/// Thin wrapper over the Kotlin side (MainActivity.kt).
///
/// Storage deliberately reuses the Java app's SharedPreferences files
/// ("compassmap_spots" / "compassmap_ui") and the same package id, so
/// installing this build over Java v1.23 keeps saved spots and UI settings.
class NativeBridge {
  static const MethodChannel _ch = MethodChannel('com.compassmap/native');
  static const EventChannel _locCh = EventChannel('com.compassmap/location');
  static const EventChannel _headCh = EventChannel('com.compassmap/heading');

  static Future<Map<String, dynamic>> loadState() async {
    try {
      final r = await _ch.invokeMapMethod<String, dynamic>('loadState');
      return r ?? <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  static Future<void> saveSpots(List<Spot> spots) async {
    try {
      await _ch.invokeMethod<void>(
        'saveSpots',
        jsonEncode(spots.map((s) => s.toJson()).toList()),
      );
    } catch (_) {}
  }

  static Future<void> saveUi(Map<String, dynamic> ui) async {
    try {
      await _ch.invokeMethod<void>('saveUi', ui);
    } catch (_) {}
  }

  static Future<bool> hasLocationPermission() async {
    try {
      return await _ch.invokeMethod<bool>('hasLocationPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Returns true if permission is granted after the request.
  static Future<bool> requestLocationPermission() async {
    try {
      return await _ch.invokeMethod<bool>('requestLocationPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> locationServiceEnabled() async {
    try {
      return await _ch.invokeMethod<bool>('locationServiceEnabled') ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> shareText(String text, {String subject = ''}) async {
    try {
      await _ch.invokeMethod<void>('shareText', <String, dynamic>{
        'text': text,
        'subject': subject,
      });
    } catch (_) {}
  }

  static Future<void> copyText(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (_) {}
  }

  static Future<void> vibrateArrival() async {
    try {
      await _ch.invokeMethod<void>('vibrateArrival');
    } catch (_) {}
  }

  static Future<void> setKeepScreenOn(bool on) async {
    try {
      await _ch.invokeMethod<void>('setKeepScreenOn', on);
    } catch (_) {}
  }

  /// SAF "create document" with the spots JSON. Returns true if written.
  static Future<bool> exportSpots(String json) async {
    try {
      return await _ch.invokeMethod<bool>('exportSpots', json) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// SAF "open document"; returns the file text, or null if cancelled.
  static Future<String?> importSpots() async {
    try {
      return await _ch.invokeMethod<String>('importSpots');
    } catch (_) {
      return null;
    }
  }

  static Future<void> saveCrash(String trace) async {
    try {
      await _ch.invokeMethod<void>('saveCrash', trace);
    } catch (_) {}
  }

  static Stream<Fix> locationStream() {
    return _locCh.receiveBroadcastStream().map((dynamic e) {
      final m = Map<String, dynamic>.from(e as Map);
      return Fix(
        lat: (m['lat'] as num).toDouble(),
        lon: (m['lon'] as num).toDouble(),
        accuracy: (m['accuracy'] as num?)?.toDouble() ?? 0,
        timeMs: (m['time'] as num).toInt(),
        provider: (m['provider'] ?? '').toString(),
        isLastKnown: m['lastKnown'] == true,
        altitude: (m['altitude'] as num?)?.toDouble() ?? 0,
        speed: (m['speed'] as num?)?.toDouble() ?? -1,
      );
    });
  }

  /// Magnetic azimuth + magnetic declination at the last known location,
  /// so Dart can show true-north heading like the Java app.
  static Stream<({double magnetic, double declination, int accuracy})>
  headingStream() {
    return _headCh.receiveBroadcastStream().map((dynamic e) {
      final m = Map<String, dynamic>.from(e as Map);
      return (
        magnetic: (m['azimuth'] as num).toDouble(),
        declination: (m['declination'] as num?)?.toDouble() ?? 0,
        accuracy: (m['accuracy'] as num?)?.toInt() ?? -1,
      );
    });
  }
}
