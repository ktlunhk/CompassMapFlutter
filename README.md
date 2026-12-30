# Compass Map — Flutter edition

Compass + GPS + OpenStreetMap map of your current location, with saved
spots and guide-me-there. This is the Flutter/Dart rewrite of the plain
Java app (v1.23); first Flutter version is **v1.24 (versionCode 25)**.

## Decisions made for the rewrite

- **Same package id `com.compassmap`** and the same SharedPreferences
  files (`compassmap_spots`, `compassmap_ui`, `compassmap_crash`), so
  installing over the Java app keeps saved spots and UI settings —
  provided the signing key also matches (the debug APK delivered with
  v1.24 is signed with the same preserved debug key as Java v1.17+).
- **Separate project** (`CompassMapFlutter/`), the Java project and its
  repo line are untouched. Whether this later lives as a `flutter/`
  folder in ktlunhk/CompassMap or its own repo is still open.
- **No pub plugins.** Location, compass sensors (with GeomagneticField
  declination for true north), sharing, vibration, keep-screen-on and
  SAF export/import are plain Android APIs in `MainActivity.kt` behind
  three platform channels. The map itself is a custom Dart painter
  fetching OSM tiles, mirroring the Java MapView.
- Target SDK 36, min SDK as per the Flutter template. Plain-Java /
  no-AndroidX / no-lambda constraints belonged to the AIDE project and
  do not apply here; Flutter brings its own AndroidX internally.

## Feature parity with Java v1.23

- Blue dot + accuracy circle + heading cone, stale/last-known dimming
  and honest status pill (GPS fixed / Located / Stale / Last known /
  Searching / GPS off / Location off)
- Drag / pinch / double-tap zoom, +/− buttons, zoom 3–19, initial
  zoom 16, first fix / Centre / show-spot zoom 17, recenter + follow
- Draggable compass dial, always topmost and fully inside the system
  bars, double-tap reset, position persisted; default spot is
  candidate-scored against the cards so it never starts under one
- Saved spots: save (current location, map centre, long-press pin,
  Go-to), list nearest-first, show, guide, edit (rename / move to
  current location), share, delete with undo, export/import JSON
  through the system file picker
- Guide-me-there: orange line, compass-rim marker, distance / bearing
  / turn, arrival vibration under 15 m, keep-screen-on toggle
- Aa map label size 100–1000% (default 160%, long-press resets)
- True-north heading (magnetic + declination), cardinal + degrees
- Go to coordinates: `lat, lon`, `geo:` links, Google Maps links
  (pin beats viewport, swapped pair corrected)
- Share location / spot as text + Maps link; tap coordinates to copy
- Draggable dialogs (header drag, double-tap re-centre), gestures
  help, About/Privacy dialog
- Crash-visible handling: uncaught errors are saved and shown with a
  Copy button on next launch
- OSM tile policy: tile.openstreetmap.org only for tiles on screen,
  attribution pill always visible, no bulk prefetch / "cache this
  area", User-Agent `CompassMap/1.24 (+https://github.com/ktlunhk/CompassMap; contact ktlunhk@gmail.com)`,
  4-way fetch cap, 30 s failure backoff, 14-day / 100 MB disk cache
- Launcher icon: the original PNG (map + compass), unchanged

## Build

Requires the Flutter SDK (stable) and Android SDK 36.

```
flutter pub get
flutter analyze
flutter test
flutter build apk --debug      # test APK
flutter build appbundle --release   # Play bundle (needs release signing)
```

Debug signing: by default Flutter's debug key is used. To sign the
debug build with the preserved CompassMap debug key (so it installs
over the Java build and keeps spots), set:

```
COMPASSMAP_DEBUG_KEYSTORE=/path/to/compassmap-debug.keystore
COMPASSMAP_DEBUG_STORE_PASSWORD=...
COMPASSMAP_DEBUG_KEY_ALIAS=...
COMPASSMAP_DEBUG_KEY_PASSWORD=...
```

Release signing is read from `COMPASSMAP_KEYSTORE_PATH`,
`COMPASSMAP_KEYSTORE_PASSWORD`, `COMPASSMAP_KEY_ALIAS`,
`COMPASSMAP_KEY_PASSWORD` environment variables (CI secrets); no
keystore or password is ever committed. Without them the release
bundle falls back to the debug key and cannot be uploaded to Play.

## Privacy

Location and spots stay on the phone. The only network traffic is
map tiles from tile.openstreetmap.org for the area on screen.
Privacy policy: `docs/privacy.html` in the Java repo (contact
ktlunhk@gmail.com), listing name "Compass Map: GPS & Spots".
