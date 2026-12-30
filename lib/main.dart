import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'compass.dart';
import 'map_view.dart';
import 'models.dart';
import 'native_bridge.dart';

const String kVersion = '1.24';
const List<double> kLabelScales = <double>[1.0, 1.6, 2.5, 4.0, 6.5, 10.0];
const int kLabelScaleDefault = 1; // 160%

const Color kInk = Color(0xFF0F172A);
const Color kMuted = Color(0xFF64748B);
const Color kAccent = Color(0xFF2563EB);
const Color kOrange = Color(0xFFF97316);
const Color kChipBg = Color(0xFFEEF2F7);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );
  runApp(const CompassMapApp());
}

class CompassMapApp extends StatelessWidget {
  const CompassMapApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Compass Map',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: kAccent),
        scaffoldBackgroundColor: const Color(0xFFE8E0D6),
        fontFamily: 'Roboto',
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TileCache _tiles = TileCache();
  MapCamera _cam = MapCamera(lat: 22.3193, lon: 114.1694, zoom: 16);
  List<Spot> _spots = <Spot>[];
  int _selectedSpot = -1;
  Spot? _guideSpot;
  bool _arrived = false;
  Fix? _fix;
  bool _hasPermission = false;
  bool _locationServiceOn = true;
  double? _heading; // true north, smoothed
  bool _follow = false;
  bool _userMovedMap = false;
  bool _gotFirstFix = false;
  int _labelScaleIndex = kLabelScaleDefault;
  bool _keepScreenOnGuide = true;

  // Compass overlay position: fraction of the free range, null = default
  // (candidate-scored against the cards, like Java v1.23).
  double? _compassFracX;
  double? _compassFracY;
  bool _compassUserPlaced = false;

  Spot? _undoSpot;
  int _undoIndex = -1;
  Timer? _undoTimer;
  Timer? _staleTimer;
  StreamSubscription<Fix>? _locSub;
  StreamSubscription<dynamic>? _headSub;
  String? _pendingCrash;

  double get _labelScale => kLabelScales[_labelScaleIndex];

  @override
  void initState() {
    super.initState();
    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      NativeBridge.saveCrash(details.exceptionAsString());
    };
    _init();
    _staleTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted && _fix != null) setState(() {});
    });
  }

  Future<void> _init() async {
    final state = await NativeBridge.loadState();
    if (!mounted) return;
    setState(() {
      final spotsJson = state['spotsJson'] as String?;
      if (spotsJson != null && spotsJson.isNotEmpty) {
        try {
          final list = jsonDecode(spotsJson) as List<dynamic>;
          _spots = list.map(Spot.fromJson).whereType<Spot>().toList();
        } catch (_) {
          _spots = <Spot>[];
        }
      }
      final idx = (state['labelScaleIndex'] as num?)?.toInt();
      if (idx != null && idx >= 0 && idx < kLabelScales.length) {
        _labelScaleIndex = idx;
      }
      _keepScreenOnGuide = state['keepScreenOnGuide'] != false;
      final fx = (state['compassFracX'] as num?)?.toDouble();
      final fy = (state['compassFracY'] as num?)?.toDouble();
      if (fx != null && fy != null && fx >= 0 && fy >= 0) {
        _compassFracX = fx.clamp(0, 1);
        _compassFracY = fy.clamp(0, 1);
        _compassUserPlaced = true;
      }
      final cacheDir = state['cacheDir'] as String?;
      if (cacheDir != null && cacheDir.isNotEmpty) {
        _tiles.cacheBasePath = cacheDir;
      }
      final crash = state['crash'] as String?;
      if (crash != null && crash.isNotEmpty) _pendingCrash = crash;
    });

    _hasPermission = await NativeBridge.hasLocationPermission();
    if (!_hasPermission) {
      _hasPermission = await NativeBridge.requestLocationPermission();
    }
    _locationServiceOn = await NativeBridge.locationServiceEnabled();
    if (!mounted) return;
    setState(() {});
    _startStreams();
    if (_pendingCrash != null) {
      final crash = _pendingCrash!;
      _pendingCrash = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showCrashDialog(crash);
      });
    }
  }

  void _startStreams() {
    _locSub?.cancel();
    _headSub?.cancel();
    _locSub = NativeBridge.locationStream().listen(_onFix, onError: (_) {});
    _headSub = NativeBridge.headingStream().listen((e) {
      final trueHeading = (e.magnetic + e.declination + 360) % 360;
      if (_heading == null) {
        _heading = trueHeading;
      } else {
        // Circular low-pass so the dial does not jitter.
        var diff = trueHeading - _heading!;
        while (diff > 180) {
          diff -= 360;
        }
        while (diff < -180) {
          diff += 360;
        }
        if (diff.abs() < 0.4) return;
        _heading = (_heading! + diff * 0.25 + 360) % 360;
      }
      if (mounted) setState(() {});
    }, onError: (_) {});
  }

  void _onFix(Fix fix) {
    if (!mounted) return;
    final first = !_gotFirstFix;
    setState(() {
      _fix = fix;
      if (!_userMovedMap) {
        _cam = MapCamera(
          lat: fix.lat,
          lon: fix.lon,
          zoom: first ? 17 : _cam.zoom,
        );
        if (first) _follow = true;
      } else if (_follow) {
        _cam = MapCamera(lat: fix.lat, lon: fix.lon, zoom: _cam.zoom);
      }
      if (first) _gotFirstFix = true;
    });
    _checkArrival(fix);
  }

  void _checkArrival(Fix fix) {
    final guide = _guideSpot;
    if (guide == null) return;
    final dist = haversineM(fix.lat, fix.lon, guide.lat, guide.lon);
    if (dist < 15 && !_arrived) {
      _arrived = true;
      NativeBridge.vibrateArrival();
      _toast('Arrived at ${guide.name}');
      if (mounted) setState(() {});
    } else if (dist > 30 && _arrived) {
      _arrived = false;
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    _locSub?.cancel();
    _headSub?.cancel();
    _undoTimer?.cancel();
    _staleTimer?.cancel();
    _tiles.dispose();
    super.dispose();
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 96),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  void _saveUi() {
    NativeBridge.saveUi(<String, dynamic>{
      'labelScaleIndex': _labelScaleIndex,
      'keepScreenOnGuide': _keepScreenOnGuide,
      'compassFracX': _compassFracX ?? -1,
      'compassFracY': _compassFracY ?? -1,
    });
  }

  void _applyKeepScreenOn() {
    NativeBridge.setKeepScreenOn(_guideSpot != null && _keepScreenOnGuide);
  }

  // ---------- actions ----------

  void _recenter() {
    final fix = _fix;
    if (fix == null) {
      _toast(
        _hasPermission ? 'Waiting for GPS…' : 'Location permission is off',
      );
      if (!_hasPermission) _askPermissionAgain();
      return;
    }
    setState(() {
      _follow = !_follow;
      if (_follow) {
        _userMovedMap = false;
        _cam = MapCamera(lat: fix.lat, lon: fix.lon, zoom: 17);
      }
    });
    _toast(_follow ? 'Following your location' : 'Follow off');
  }

  Future<void> _askPermissionAgain() async {
    final granted = await NativeBridge.requestLocationPermission();
    if (!mounted) return;
    setState(() => _hasPermission = granted);
    if (granted) _startStreams();
  }

  void _zoomBy(double delta) {
    setState(() {
      _cam = MapCamera(
        lat: _cam.lat,
        lon: _cam.lon,
        zoom: (_cam.zoom + delta).clamp(3, 19),
      );
    });
  }

  void _cycleLabelScale() {
    setState(() {
      _labelScaleIndex = (_labelScaleIndex + 1) % kLabelScales.length;
    });
    _saveUi();
    _toast('Street / building names: ${(_labelScale * 100).round()}%');
  }

  void _resetLabelScale() {
    setState(() => _labelScaleIndex = kLabelScaleDefault);
    _saveUi();
    _toast('Street / building names: 160%');
  }

  Future<void> _shareLocation() async {
    final fix = _fix;
    if (fix == null) {
      _toast('No location yet');
      return;
    }
    final text =
        'My location: ${fmtCoords(fix.lat, fix.lon)}\n'
        'https://www.google.com/maps?q=${fix.lat},${fix.lon}';
    await NativeBridge.shareText(text, subject: 'My location');
  }

  void _shareSpot(Spot s) {
    final text =
        '${s.name}: ${fmtCoords(s.lat, s.lon)}\n'
        'https://www.google.com/maps?q=${s.lat},${s.lon}';
    NativeBridge.shareText(text, subject: s.name);
  }

  void _showSpotOnMap(int index) {
    final s = _spots[index];
    setState(() {
      _selectedSpot = index;
      _follow = false;
      _userMovedMap = true;
      _cam = MapCamera(lat: s.lat, lon: s.lon, zoom: 17);
    });
  }

  void _guideTo(Spot s) {
    setState(() {
      _guideSpot = s;
      _arrived = false;
      _selectedSpot = _spots.indexOf(s);
    });
    _applyKeepScreenOn();
    final fix = _fix;
    if (fix != null) _checkArrival(fix);
  }

  void _stopGuide() {
    setState(() {
      _guideSpot = null;
      _arrived = false;
    });
    _applyKeepScreenOn();
  }

  void _deleteSpot(int index) {
    final removed = _spots[index];
    setState(() {
      _spots.removeAt(index);
      if (_guideSpot == removed) _guideSpot = null;
      _selectedSpot = -1;
      _undoSpot = removed;
      _undoIndex = index;
    });
    NativeBridge.saveSpots(_spots);
    _applyKeepScreenOn();
    _undoTimer?.cancel();
    _undoTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => _undoSpot = null);
    });
  }

  void _undoDelete() {
    final spot = _undoSpot;
    if (spot == null) return;
    _undoTimer?.cancel();
    setState(() {
      _spots.insert(_undoIndex.clamp(0, _spots.length), spot);
      _undoSpot = null;
    });
    NativeBridge.saveSpots(_spots);
  }

  Future<void> _exportSpots() async {
    if (_spots.isEmpty) {
      _toast('No spots to export');
      return;
    }
    final json = const JsonEncoder.withIndent('  ')
        .convert(_spots.map((s) => s.toJson()).toList());
    final ok = await NativeBridge.exportSpots(json);
    if (ok) _toast('Spots exported');
  }

  Future<void> _importSpots() async {
    final text = await NativeBridge.importSpots();
    if (text == null || text.isEmpty) return;
    try {
      final list = jsonDecode(text) as List<dynamic>;
      final incoming = list.map(Spot.fromJson).whereType<Spot>().toList();
      var added = 0;
      for (final s in incoming) {
        final dup = _spots.any(
          (e) =>
              e.name == s.name &&
              (e.lat - s.lat).abs() < 1e-6 &&
              (e.lon - s.lon).abs() < 1e-6,
        );
        if (!dup) {
          _spots.add(s);
          added++;
        }
      }
      if (added > 0) {
        setState(() {});
        NativeBridge.saveSpots(_spots);
      }
      _toast(
        added == 0
            ? 'No new spots in that file'
            : 'Imported $added spot${added == 1 ? '' : 's'}',
      );
    } catch (_) {
      _toast('Could not read that spots file');
    }
  }

  // ---------- dialogs (draggable, polished) ----------

  Future<void> _showCard({
    required String icon,
    required String title,
    String? subtitle,
    required Widget child,
  }) {
    var offset = Offset.zero;
    return showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setLocal) {
            final media = MediaQuery.of(ctx);
            final maxH =
                media.size.height -
                media.viewInsets.bottom -
                media.padding.top -
                media.padding.bottom -
                32;
            return Dialog(
              backgroundColor: Colors.transparent,
              insetPadding: const EdgeInsets.symmetric(horizontal: 20),
              child: Transform.translate(
                offset: offset,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: 440,
                    maxHeight: maxH > 200 ? maxH : 200,
                  ),
                  child: Material(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(24),
                    elevation: 12,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanUpdate: (d) => setLocal(() => offset += d.delta),
                          onDoubleTap: () =>
                              setLocal(() => offset = Offset.zero),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(20, 18, 12, 4),
                            child: Row(
                              children: <Widget>[
                                Container(
                                  width: 40,
                                  height: 40,
                                  decoration: BoxDecoration(
                                    color: kChipBg,
                                    borderRadius: BorderRadius.circular(13),
                                  ),
                                  alignment: Alignment.center,
                                  child: Text(
                                    icon,
                                    style: const TextStyle(
                                      fontSize: 19,
                                      color: kAccent,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: <Widget>[
                                      Text(
                                        title,
                                        style: const TextStyle(
                                          fontSize: 17,
                                          fontWeight: FontWeight.w700,
                                          color: kInk,
                                        ),
                                      ),
                                      if (subtitle != null)
                                        Text(
                                          subtitle,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                            color: kMuted,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  icon: const Icon(Icons.close, color: kMuted),
                                  onPressed: () => Navigator.pop(ctx),
                                ),
                              ],
                            ),
                          ),
                        ),
                        Flexible(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                            child: child,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _dialogButton(
    String label, {
    bool primary = false,
    required VoidCallback onTap,
  }) {
    return SizedBox(
      height: 50,
      child: FilledButton(
        onPressed: onTap,
        style: FilledButton.styleFrom(
          backgroundColor: primary ? kAccent : kChipBg,
          foregroundColor: primary ? Colors.white : kInk,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(15),
          ),
          textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        child: Text(label),
      ),
    );
  }

  InputDecoration _inputDeco(String hint) => InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(color: Color(0xFF94A3B8)),
    filled: true,
    fillColor: const Color(0xFFF8FAFC),
    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: const BorderSide(color: kAccent, width: 1.6),
    ),
  );

  void _promptSaveSpot(double lat, double lon, String defaultName) {
    final controller = TextEditingController(text: defaultName);
    _showCard(
      icon: '★',
      title: 'Save spot',
      subtitle: fmtCoords(lat, lon),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          TextField(
            controller: controller,
            autofocus: true,
            maxLength: 40,
            decoration: _inputDeco('Spot name'),
            textInputAction: TextInputAction.done,
          ),
          const SizedBox(height: 6),
          Row(
            children: <Widget>[
              Expanded(
                child: _dialogButton(
                  'Cancel',
                  onTap: () => Navigator.pop(context),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _dialogButton(
                  '★  Save spot',
                  primary: true,
                  onTap: () {
                    var name = controller.text.trim();
                    if (name.isEmpty) name = 'Spot';
                    final spot = Spot(
                      name: name,
                      lat: lat,
                      lon: lon,
                      time: DateTime.now().millisecondsSinceEpoch,
                    );
                    setState(() {
                      _spots.add(spot);
                      _selectedSpot = _spots.length - 1;
                    });
                    NativeBridge.saveSpots(_spots);
                    Navigator.pop(context);
                    _toast('Saved $name');
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _saveCurrentOrCentre() {
    final fix = _fix;
    if (fix != null && !fix.isStale) {
      _promptSaveSpot(fix.lat, fix.lon, 'My spot');
    } else {
      _promptSaveSpot(_cam.lat, _cam.lon, 'Map centre');
      if (fix == null) {
        _toast('No GPS fix — saving the map centre');
      }
    }
  }

  void _showGoDialog() {
    final controller = TextEditingController();
    void act(bool save) {
      final parsed = parseCoordinates(controller.text);
      if (parsed == null) {
        _toast('Could not read coordinates. Try: 22.3193, 114.1694');
        return;
      }
      final (lat, lon, swapped) = parsed;
      Navigator.pop(context);
      if (swapped) {
        _toast('Coordinates looked swapped (lon, lat) — corrected.');
      }
      if (save) {
        _promptSaveSpot(lat, lon, 'Dropped pin');
      } else {
        setState(() {
          _follow = false;
          _userMovedMap = true;
          _cam = MapCamera(lat: lat, lon: lon, zoom: math.max(_cam.zoom, 17));
        });
        _toast(fmtCoords(lat, lon));
      }
    }

    _showCard(
      icon: '⌖',
      title: 'Go to coordinates',
      subtitle: 'Paste lat, lon, a geo: link or a Google Maps link',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          TextField(
            controller: controller,
            autofocus: true,
            decoration: _inputDeco('22.3193, 114.1694'),
            keyboardType: TextInputType.text,
          ),
          const SizedBox(height: 14),
          _dialogButton('★  Save spot', onTap: () => act(true)),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: _dialogButton(
                  'Cancel',
                  onTap: () => Navigator.pop(context),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _dialogButton(
                  'Show on map',
                  primary: true,
                  onTap: () => act(false),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _showSpots() {
    // Sorted by distance from the current fix when we have one.
    final order = List<int>.generate(_spots.length, (i) => i);
    final fix = _fix;
    if (fix != null) {
      order.sort((a, b) {
        final da = haversineM(fix.lat, fix.lon, _spots[a].lat, _spots[a].lon);
        final db = haversineM(fix.lat, fix.lon, _spots[b].lat, _spots[b].lon);
        return da.compareTo(db);
      });
    }
    _showCard(
      icon: '☰',
      title: 'Saved spots',
      subtitle: _spots.isEmpty
          ? 'Nothing saved yet'
          : '${_spots.length} spot${_spots.length == 1 ? '' : 's'}'
                '${fix != null ? ' · nearest first' : ''}',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_spots.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 14),
              child: Text(
                'Tap ★ Save to keep this place, or long-press the map '
                'to drop a pin anywhere.',
                style: TextStyle(color: kMuted, fontSize: 14),
              ),
            ),
          for (final i in order) _spotRow(i),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              Expanded(
                child: _dialogButton(
                  'Export JSON',
                  onTap: () {
                    Navigator.pop(context);
                    _exportSpots();
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _dialogButton(
                  'Import JSON',
                  onTap: () {
                    Navigator.pop(context);
                    _importSpots();
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _spotRow(int i) {
    final s = _spots[i];
    final fix = _fix;
    final dist = fix == null
        ? null
        : haversineM(fix.lat, fix.lon, s.lat, s.lon);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            Navigator.pop(context);
            _showSpotOptions(i);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            child: Row(
              children: <Widget>[
                const Text('📍', style: TextStyle(fontSize: 17)),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        s.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: kInk,
                        ),
                      ),
                      Text(
                        fmtCoords(s.lat, s.lon),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, color: kMuted),
                      ),
                    ],
                  ),
                ),
                if (dist != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: kChipBg,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      fmtDist(dist),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: kInk,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showSpotOptions(int index) {
    final s = _spots[index];
    final fix = _fix;
    final dist = fix == null
        ? null
        : haversineM(fix.lat, fix.lon, s.lat, s.lon);
    _showCard(
      icon: '📍',
      title: s.name,
      subtitle:
          '${fmtCoords(s.lat, s.lon)}${dist != null ? ' · ${fmtDist(dist)} away' : ''}',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _dialogButton(
            '➤  Guide me there',
            primary: true,
            onTap: () {
              Navigator.pop(context);
              _guideTo(s);
            },
          ),
          const SizedBox(height: 10),
          _dialogButton(
            'Show on map',
            onTap: () {
              Navigator.pop(context);
              _showSpotOnMap(index);
            },
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: _dialogButton(
                  'Edit',
                  onTap: () {
                    Navigator.pop(context);
                    _editSpot(index);
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _dialogButton(
                  'Share',
                  onTap: () {
                    Navigator.pop(context);
                    _shareSpot(s);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _dialogButton(
            'Delete',
            onTap: () {
              Navigator.pop(context);
              _deleteSpot(index);
            },
          ),
        ],
      ),
    );
  }

  void _editSpot(int index) {
    final s = _spots[index];
    final controller = TextEditingController(text: s.name);
    _showCard(
      icon: '✎',
      title: 'Edit spot',
      subtitle: fmtCoords(s.lat, s.lon),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          TextField(
            controller: controller,
            autofocus: true,
            maxLength: 40,
            decoration: _inputDeco('Spot name'),
          ),
          if (_fix != null) ...<Widget>[
            const SizedBox(height: 6),
            _dialogButton(
              'Update to my current location',
              onTap: () {
                final fix = _fix!;
                setState(() {
                  s.lat = fix.lat;
                  s.lon = fix.lon;
                  s.time = DateTime.now().millisecondsSinceEpoch;
                });
                NativeBridge.saveSpots(_spots);
                Navigator.pop(context);
                _toast('Spot moved to your location');
              },
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: _dialogButton(
                  'Cancel',
                  onTap: () => Navigator.pop(context),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _dialogButton(
                  'Save',
                  primary: true,
                  onTap: () {
                    var name = controller.text.trim();
                    if (name.isEmpty) name = 'Spot';
                    setState(() => s.name = name);
                    NativeBridge.saveSpots(_spots);
                    Navigator.pop(context);
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _showHelp() {
    _showCard(
      icon: '?',
      title: 'Gestures & buttons',
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _HelpLine('Drag the map to pan; pinch or double-tap to zoom.'),
          _HelpLine('Long-press the map to save a spot there.'),
          _HelpLine('Tap a pin for guide / edit / share / delete.'),
          _HelpLine(
            'Drag the compass anywhere; double-tap it to reset. '
            'It always stays fully on screen, on top of the cards.',
          ),
          _HelpLine(
            'Aa changes street-name size up to 1000%; '
            'long-press Aa resets to 160%.',
          ),
          _HelpLine(
            'Drag any dialog by its header; double-tap the header '
            'to re-centre it.',
          ),
          _HelpLine('◎ follows your location. Panning the map pauses follow.'),
          _HelpLine('Tap the coordinates to copy them.'),
        ],
      ),
    );
  }

  void _showAbout() {
    _showCard(
      icon: 'ⓘ',
      title: 'Compass Map',
      subtitle: 'Version $kVersion · Flutter edition',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const Text(
            'Compass, GPS and an OpenStreetMap map of where you are, '
            'with saved spots and guide-me-there directions.\n\n'
            'Map data © OpenStreetMap contributors.\n\n'
            'Privacy: your location and saved spots stay on this '
            'phone. The app only talks to tile.openstreetmap.org to '
            'fetch map tiles for the area on screen. No accounts, '
            'no ads, no tracking.\n\n'
            'Contact: ktlunhk@gmail.com',
            style: TextStyle(fontSize: 14, height: 1.45, color: kInk),
          ),
          const SizedBox(height: 16),
          _dialogButton(
            'Close',
            primary: true,
            onTap: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  }

  void _showCrashDialog(String crash) {
    _showCard(
      icon: '⚠',
      title: 'Compass Map stopped last time',
      subtitle: 'The details below help fix it',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Container(
            constraints: const BoxConstraints(maxHeight: 220),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(14),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                crash,
                style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace'),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              Expanded(
                child: _dialogButton(
                  'Copy',
                  onTap: () {
                    NativeBridge.copyText(crash);
                    _toast('Crash details copied');
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _dialogButton(
                  'Close',
                  primary: true,
                  onTap: () => Navigator.pop(context),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ---------- main screen ----------

  String get _statusText {
    if (!_hasPermission) return 'Location off';
    if (!_locationServiceOn) return 'GPS off';
    final fix = _fix;
    if (fix == null) return 'Searching…';
    if (fix.isLastKnown && fix.isStale) return 'Last known';
    if (fix.isStale) return 'Stale fix';
    return fix.provider == 'gps' ? 'GPS fixed' : 'Located';
  }

  Color get _statusColor {
    if (!_hasPermission || !_locationServiceOn) {
      return const Color(0xFFDC2626);
    }
    final fix = _fix;
    if (fix == null) return const Color(0xFFD97706);
    if (fix.isStale) return const Color(0xFFD97706);
    return const Color(0xFF16A34A);
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return Scaffold(
      body: Container(
        color: const Color(0xFFE8E0D6),
        padding: media.padding,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final w = constraints.maxWidth;
            final h = constraints.maxHeight;
            final landscape = w > h;
            final shortLayout = landscape || h < 520;
            final compassSize = shortLayout ? 76.0 : 104.0;
            // Map centre sits in the visible gap between the top card
            // and bottom bar in short layouts.
            final centerOffsetY = shortLayout ? -18.0 : 0.0;
            final guide = _guideSpot;
            final fix = _fix;
            final guideBearing = (guide != null && fix != null)
                ? bearingDeg(fix.lat, fix.lon, guide.lat, guide.lon)
                : null;

            final compassPos = _compassPosition(
              size: Size(w, h),
              compassSize: compassSize,
              guiding: guide != null,
            );

            return Stack(
              children: <Widget>[
                Positioned.fill(
                  child: MapCanvas(
                    camera: _cam,
                    labelScale: _labelScale,
                    centerOffsetY: centerOffsetY,
                    tiles: _tiles,
                    spots: _spots,
                    selectedSpot: _selectedSpot,
                    fix: fix,
                    headingDeg: _heading,
                    guideSpot: guide,
                    attributionLifted: _undoSpot != null,
                    onCameraChanged: (cam) => setState(() => _cam = cam),
                    onUserGesture: () {
                      if (_follow || !_userMovedMap) {
                        setState(() {
                          _follow = false;
                          _userMovedMap = true;
                        });
                      }
                    },
                    onTapSpot: _showSpotOptions,
                    onLongPress: (lat, lon) =>
                        _promptSaveSpot(lat, lon, 'Dropped pin'),
                  ),
                ),
                // Top card.
                Positioned(
                  left: 12,
                  top: 12,
                  width: landscape ? math.min(500, w * 0.58) : w - 24,
                  child: _topCard(),
                ),
                // Guide banner under the top card.
                if (guide != null)
                  Positioned(
                    left: 12,
                    top: landscape ? 150 : 148,
                    width: landscape ? math.min(500, w * 0.58) : w - 24,
                    child: _guideBanner(guide, guideBearing),
                  ),
                // Zoom / Aa card, right side.
                Positioned(right: 12, top: h / 2 - 92, child: _zoomCard()),
                // Undo pill.
                if (_undoSpot != null)
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: 92,
                    child: _undoPill(),
                  ),
                // Bottom bar.
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 12,
                  child: _bottomBar(),
                ),
                // Compass: always topmost, fully inside the safe area.
                Positioned(
                  left: compassPos.dx,
                  top: compassPos.dy,
                  child: GestureDetector(
                    onPanUpdate: (d) {
                      final rangeX = w - compassSize - 16;
                      final rangeY = h - compassSize - 16;
                      final cur = _compassPosition(
                        size: Size(w, h),
                        compassSize: compassSize,
                        guiding: guide != null,
                      );
                      final next = Offset(
                        (cur.dx + d.delta.dx).clamp(
                          8,
                          math.max(8, w - compassSize - 8),
                        ),
                        (cur.dy + d.delta.dy).clamp(
                          8,
                          math.max(8, h - compassSize - 8),
                        ),
                      );
                      setState(() {
                        _compassUserPlaced = true;
                        _compassFracX = rangeX <= 0
                            ? 0
                            : (next.dx - 8) / rangeX;
                        _compassFracY = rangeY <= 0
                            ? 0
                            : (next.dy - 8) / rangeY;
                      });
                    },
                    onPanEnd: (_) => _saveUi(),
                    onDoubleTap: () {
                      setState(() {
                        _compassUserPlaced = false;
                        _compassFracX = null;
                        _compassFracY = null;
                      });
                      _saveUi();
                    },
                    child: CompassDial(
                      headingDeg: _heading,
                      guideBearingDeg: guideBearing,
                      size: compassSize,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// Default compass spot: candidate positions scored by overlap with
  /// the protected cards (top, guide, zoom, bottom, attribution),
  /// preferring the lower-left in portrait and the free column in
  /// landscape. A user-dragged compass is never moved by this.
  Offset _compassPosition({
    required Size size,
    required double compassSize,
    required bool guiding,
  }) {
    final maxX = math.max(8.0, size.width - compassSize - 8);
    final maxY = math.max(8.0, size.height - compassSize - 8);
    if (_compassUserPlaced && _compassFracX != null && _compassFracY != null) {
      return Offset(
        (8 + _compassFracX! * (maxX - 8)).clamp(8, maxX),
        (8 + _compassFracY! * (maxY - 8)).clamp(8, maxY),
      );
    }
    final landscape = size.width > size.height;
    final topW = landscape
        ? math.min(500.0, size.width * 0.58)
        : size.width - 24;
    final protected = <Rect>[
      Rect.fromLTWH(12, 12, topW, 128), // top card
      if (guiding) Rect.fromLTWH(12, landscape ? 150 : 148, topW, 72), // guide
      Rect.fromLTWH(size.width - 76, size.height / 2 - 92, 64, 184),
      Rect.fromLTWH(12, size.height - 88, size.width - 24, 76),
      Rect.fromLTWH(12, size.height - 108, 210, 24), // attribution
    ];
    final pref = landscape
        ? Offset(size.width - compassSize - 92, 16)
        : Offset(14, size.height - 88 - compassSize - 44);
    var best = Offset(pref.dx.clamp(8, maxX), pref.dy.clamp(8, maxY));
    var bestScore = double.infinity;
    for (var x = 8.0; x <= maxX; x += 20) {
      for (var y = 8.0; y <= maxY; y += 20) {
        final rect = Rect.fromLTWH(x, y, compassSize, compassSize);
        var overlap = 0.0;
        for (final p in protected) {
          final inter = rect.intersect(p);
          if (!inter.isEmpty) overlap += inter.width * inter.height;
        }
        final dist = (Offset(x, y) - pref).distance;
        final score = overlap * 10 + dist;
        if (score < bestScore) {
          bestScore = score;
          best = Offset(x, y);
        }
      }
    }
    // Also try the exact preference point.
    final rect = Rect.fromLTWH(best.dx, best.dy, compassSize, compassSize);
    var overlap = 0.0;
    for (final p in protected) {
      final inter = rect.intersect(p);
      if (!inter.isEmpty) overlap += inter.width * inter.height;
    }
    if (overlap == 0) return best;
    return best;
  }

  Widget _card({required Widget child, EdgeInsets? padding}) {
    return Material(
      color: Colors.white.withValues(alpha: 0.96),
      borderRadius: BorderRadius.circular(20),
      elevation: 6,
      shadowColor: Colors.black.withValues(alpha: 0.25),
      child: Padding(
        padding: padding ?? const EdgeInsets.all(14),
        child: child,
      ),
    );
  }

  Widget _chip(String text, {Color? dot, bool active = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: active ? const Color(0xFFDBEAFE) : kChipBg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (dot != null) ...<Widget>[
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
            ),
            const SizedBox(width: 6),
          ],
          Text(
            text,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: active ? kAccent : kInk,
            ),
          ),
        ],
      ),
    );
  }

  Widget _topCard() {
    final fix = _fix;
    final heading = _heading;
    return _card(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Expanded(
                child: Text(
                  'Compass Map',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: kInk,
                  ),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.help_outline, color: kMuted),
                tooltip: 'Gestures & buttons',
                onPressed: _showHelp,
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.info_outline, color: kMuted),
                tooltip: 'About & privacy',
                onPressed: _showAbout,
              ),
            ],
          ),
          InkWell(
            onTap: fix == null
                ? null
                : () {
                    NativeBridge.copyText(fmtCoords(fix.lat, fix.lon));
                    _toast('Coordinates copied');
                  },
            child: Text(
              fix == null
                  ? '— , —'
                  : fmtCoords(fix.lat, fix.lon) +
                        (fix.accuracy > 0
                            ? '  ±${fix.accuracy.round()} m'
                            : ''),
              style: const TextStyle(
                fontSize: 14.5,
                fontFamily: 'monospace',
                color: kInk,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              _chip(_statusText, dot: _statusColor),
              _chip(
                heading == null
                    ? 'Heading —'
                    : '${cardinal(heading)} ${heading.round()}°',
              ),
              if (_follow) _chip('Following', active: true),
            ],
          ),
        ],
      ),
    );
  }

  Widget _guideBanner(Spot guide, double? bearing) {
    final fix = _fix;
    final dist = fix == null
        ? null
        : haversineM(fix.lat, fix.lon, guide.lat, guide.lon);
    var turnText = '';
    if (bearing != null && _heading != null) {
      var turn = bearing - _heading!;
      while (turn > 180) {
        turn -= 360;
      }
      while (turn < -180) {
        turn += 360;
      }
      if (_arrived) {
        turnText = 'You are here';
      } else if (turn.abs() < 15) {
        turnText = 'Straight ahead';
      } else if (turn > 0) {
        turnText = 'Turn right ${turn.round()}°';
      } else {
        turnText = 'Turn left ${(-turn).round()}°';
      }
    }
    final arrowAngle = (bearing != null && _heading != null)
        ? (bearing - _heading!) * math.pi / 180
        : 0.0;
    return Material(
      color: const Color(0xFFFFF7ED),
      borderRadius: BorderRadius.circular(20),
      elevation: 6,
      shadowColor: Colors.black.withValues(alpha: 0.25),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
        child: Row(
          children: <Widget>[
            Transform.rotate(
              angle: arrowAngle,
              child: const Icon(Icons.navigation, color: kOrange, size: 30),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    '${guide.name}'
                    '${dist != null ? ' · ${fmtDist(dist)}' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: kInk,
                    ),
                  ),
                  Text(
                    bearing == null
                        ? 'Waiting for GPS…'
                        : 'Bearing ${bearing.round()}° '
                              '${cardinal(bearing)}'
                              '${turnText.isNotEmpty ? ' · $turnText' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12.5, color: kMuted),
                  ),
                ],
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: _keepScreenOnGuide
                  ? 'Screen stays on while guiding'
                  : 'Screen may sleep while guiding',
              icon: Icon(
                _keepScreenOnGuide
                    ? Icons.screen_lock_portrait
                    : Icons.screen_lock_portrait_outlined,
                color: _keepScreenOnGuide ? kOrange : kMuted,
              ),
              onPressed: () {
                setState(() => _keepScreenOnGuide = !_keepScreenOnGuide);
                _saveUi();
                _applyKeepScreenOn();
                _toast(
                  _keepScreenOnGuide
                      ? 'Screen stays on while guiding'
                      : 'Screen may sleep while guiding',
                );
              },
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Stop guiding',
              icon: const Icon(Icons.close, color: kMuted),
              onPressed: _stopGuide,
            ),
          ],
        ),
      ),
    );
  }

  Widget _zoomCard() {
    Widget btn(
      String label,
      VoidCallback onTap, {
      VoidCallback? onLong,
      String? sub,
    }) {
      return InkWell(
        onTap: onTap,
        onLongPress: onLong,
        borderRadius: BorderRadius.circular(14),
        child: SizedBox(
          width: 52,
          height: 52,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Text(
                label,
                style: const TextStyle(
                  fontSize: 19,
                  fontWeight: FontWeight.w700,
                  color: kInk,
                  height: 1,
                ),
              ),
              if (sub != null)
                Text(
                  sub,
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: kMuted,
                    height: 1.1,
                  ),
                ),
            ],
          ),
        ),
      );
    }

    return _card(
      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          btn('+', () => _zoomBy(1)),
          const Divider(height: 1, indent: 10, endIndent: 10),
          btn('−', () => _zoomBy(-1)),
          const Divider(height: 1, indent: 10, endIndent: 10),
          btn(
            'Aa',
            _cycleLabelScale,
            onLong: _resetLabelScale,
            sub: '${(_labelScale * 100).round()}%',
          ),
        ],
      ),
    );
  }

  Widget _undoPill() {
    return Material(
      color: kInk,
      borderRadius: BorderRadius.circular(16),
      elevation: 8,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                'Deleted ${_undoSpot!.name}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white),
              ),
            ),
            TextButton(
              onPressed: _undoDelete,
              child: const Text(
                'Undo',
                style: TextStyle(
                  color: Color(0xFF93C5FD),
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bottomBar() {
    Widget btn(
      IconData icon,
      String label,
      VoidCallback onTap, {
      bool active = false,
    }) {
      return Expanded(
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(16),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(icon, size: 23, color: active ? kAccent : kInk),
                const SizedBox(height: 3),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: active ? kAccent : kInk,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return _card(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      child: Row(
        children: <Widget>[
          btn(Icons.my_location, 'Centre', _recenter, active: _follow),
          btn(Icons.share, 'Share', _shareLocation),
          btn(Icons.star, 'Save', _saveCurrentOrCentre),
          btn(Icons.list, 'Spots (${_spots.length})', _showSpots),
          btn(Icons.explore, 'Go to', _showGoDialog),
        ],
      ),
    );
  }
}

class _HelpLine extends StatelessWidget {
  const _HelpLine(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text('•  ', style: TextStyle(color: kAccent)),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(fontSize: 14, height: 1.4, color: kInk),
            ),
          ),
        ],
      ),
    );
  }
}
