package com.compassmap

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.GeomagneticField
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.VibrationEffect
import android.os.Vibrator
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.PrintWriter
import java.io.StringWriter

/**
 * Native side of the Flutter rewrite. Deliberately plugin-free:
 * location, compass sensors, sharing, vibration, keep-screen-on and
 * SAF export/import are plain Android APIs behind three channels.
 *
 * Storage reuses the Java app's SharedPreferences files
 * ("compassmap_spots", "compassmap_ui", "compassmap_crash") and the
 * same package id, so installing over Java v1.23 keeps spots/settings.
 */
class MainActivity : FlutterActivity(), LocationListener, SensorEventListener {

    private var locationSink: EventChannel.EventSink? = null
    private var headingSink: EventChannel.EventSink? = null
    private var locationManager: LocationManager? = null
    private var sensorManager: SensorManager? = null
    private var lastLocation: Location? = null

    private var permissionResult: MethodChannel.Result? = null
    private var exportResult: MethodChannel.Result? = null
    private var exportJson: String = ""
    private var importResult: MethodChannel.Result? = null

    private val accelValues = FloatArray(3)
    private val magneticValues = FloatArray(3)
    private var haveAccel = false
    private var haveMagnetic = false
    private var magneticAccuracy = -1
    private var lastHeadingSentMs = 0L

    companion object {
        private const val REQ_LOCATION = 1001
        private const val REQ_EXPORT = 1002
        private const val REQ_IMPORT = 1003
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        installCrashSaver()
        super.onCreate(savedInstanceState)
    }

    private fun installCrashSaver() {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        val appContext = applicationContext
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                val sw = StringWriter()
                error.printStackTrace(PrintWriter(sw))
                appContext.getSharedPreferences("compassmap_crash", MODE_PRIVATE)
                    .edit()
                    .putString("last_crash", "Thread: ${thread.name}\n$sw")
                    .putBoolean("last_crash_consumed", false)
                    .commit()
            } catch (_: Throwable) {
                // Saving must never mask the original crash.
            }
            if (previous != null) {
                previous.uncaughtException(thread, error)
            } else {
                android.os.Process.killProcess(android.os.Process.myPid())
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        MethodChannel(messenger, "com.compassmap/native")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "loadState" -> result.success(loadState())
                    "saveSpots" -> {
                        val json = call.arguments as? String ?: "[]"
                        getSharedPreferences("compassmap_spots", MODE_PRIVATE)
                            .edit().putString("spots_json", json).apply()
                        result.success(null)
                    }
                    "saveUi" -> {
                        val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                        val e = getSharedPreferences("compassmap_ui", MODE_PRIVATE).edit()
                        (args["labelScaleIndex"] as? Number)?.let {
                            e.putInt("label_scale_index_v2", it.toInt())
                        }
                        (args["keepScreenOnGuide"] as? Boolean)?.let {
                            e.putBoolean("keep_screen_on_guide", it)
                        }
                        (args["compassFracX"] as? Number)?.let {
                            e.putFloat("compass_x_frac", it.toFloat())
                        }
                        (args["compassFracY"] as? Number)?.let {
                            e.putFloat("compass_y_frac", it.toFloat())
                        }
                        e.apply()
                        result.success(null)
                    }
                    "hasLocationPermission" -> result.success(hasLocationPermission())
                    "requestLocationPermission" -> requestLocationPermission(result)
                    "locationServiceEnabled" -> result.success(locationServiceEnabled())
                    "shareText" -> {
                        val args = call.arguments as? Map<*, *>
                        shareText(
                            args?.get("text") as? String ?: "",
                            args?.get("subject") as? String ?: ""
                        )
                        result.success(null)
                    }
                    "vibrateArrival" -> {
                        vibrateArrival()
                        result.success(null)
                    }
                    "setKeepScreenOn" -> {
                        val on = call.arguments as? Boolean ?: false
                        runOnUiThread {
                            if (on) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                        }
                        result.success(null)
                    }
                    "exportSpots" -> {
                        exportJson = call.arguments as? String ?: "[]"
                        exportResult = result
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/json"
                            putExtra(Intent.EXTRA_TITLE, "compassmap-spots.json")
                        }
                        try {
                            @Suppress("DEPRECATION")
                            startActivityForResult(intent, REQ_EXPORT)
                        } catch (_: Exception) {
                            exportResult = null
                            result.success(false)
                        }
                    }
                    "importSpots" -> {
                        importResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                        }
                        try {
                            @Suppress("DEPRECATION")
                            startActivityForResult(intent, REQ_IMPORT)
                        } catch (_: Exception) {
                            importResult = null
                            result.success(null)
                        }
                    }
                    "saveCrash" -> {
                        val trace = call.arguments as? String ?: ""
                        getSharedPreferences("compassmap_crash", MODE_PRIVATE)
                            .edit()
                            .putString("last_crash", trace)
                            .putBoolean("last_crash_consumed", false)
                            .commit()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        EventChannel(messenger, "com.compassmap/location")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    locationSink = events
                    startLocation()
                }

                override fun onCancel(arguments: Any?) {
                    locationSink = null
                    stopLocation()
                }
            })

        EventChannel(messenger, "com.compassmap/heading")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    headingSink = events
                    startSensors()
                }

                override fun onCancel(arguments: Any?) {
                    headingSink = null
                    stopSensors()
                }
            })
    }

    private fun loadState(): Map<String, Any?> {
        val spots = getSharedPreferences("compassmap_spots", MODE_PRIVATE)
        val ui = getSharedPreferences("compassmap_ui", MODE_PRIVATE)
        val crashPrefs = getSharedPreferences("compassmap_crash", MODE_PRIVATE)
        var crash = ""
        if (!crashPrefs.getBoolean("last_crash_consumed", false)) {
            crash = crashPrefs.getString("last_crash", "") ?: ""
            if (crash.isNotEmpty()) {
                crashPrefs.edit()
                    .remove("last_crash")
                    .putBoolean("last_crash_consumed", true)
                    .commit()
            }
        }
        return mapOf(
            "spotsJson" to (spots.getString("spots_json", "") ?: ""),
            "labelScaleIndex" to ui.getInt("label_scale_index_v2", 1),
            "keepScreenOnGuide" to ui.getBoolean("keep_screen_on_guide", true),
            "compassFracX" to ui.getFloat("compass_x_frac", -1f).toDouble(),
            "compassFracY" to ui.getFloat("compass_y_frac", -1f).toDouble(),
            "crash" to crash,
            "cacheDir" to cacheDir.absolutePath
        )
    }

    private fun hasLocationPermission(): Boolean {
        return checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED ||
            checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun requestLocationPermission(result: MethodChannel.Result) {
        if (hasLocationPermission()) {
            result.success(true)
            return
        }
        permissionResult = result
        requestPermissions(
            arrayOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.ACCESS_COARSE_LOCATION
            ),
            REQ_LOCATION
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_LOCATION) {
            val granted = hasLocationPermission()
            permissionResult?.success(granted)
            permissionResult = null
            if (granted) startLocation()
        }
    }

    private fun locationServiceEnabled(): Boolean {
        val lm = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
            ?: return false
        return try {
            lm.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
        } catch (_: Exception) {
            false
        }
    }

    private fun shareText(text: String, subject: String) {
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
            if (subject.isNotEmpty()) putExtra(Intent.EXTRA_SUBJECT, subject)
        }
        try {
            startActivity(Intent.createChooser(intent, subject.ifEmpty { "Share" }))
        } catch (_: Exception) {
            // No share target; nothing sensible to do.
        }
    }

    private fun vibrateArrival() {
        try {
            val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = getSystemService(Context.VIBRATOR_MANAGER_SERVICE)
                    as android.os.VibratorManager
                vm.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
            }
            val pattern = longArrayOf(0, 180, 120, 180, 120, 320)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                vibrator.vibrate(VibrationEffect.createWaveform(pattern, -1))
            } else {
                @Suppress("DEPRECATION")
                vibrator.vibrate(pattern, -1)
            }
        } catch (_: Exception) {
            // Vibration is a nicety.
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            REQ_EXPORT -> {
                val result = exportResult
                exportResult = null
                var ok = false
                val uri: Uri? = data?.data
                if (resultCode == Activity.RESULT_OK && uri != null) {
                    try {
                        contentResolver.openOutputStream(uri)?.use { out ->
                            out.write(exportJson.toByteArray(Charsets.UTF_8))
                        }
                        ok = true
                    } catch (_: Exception) {
                        ok = false
                    }
                }
                result?.success(ok)
            }
            REQ_IMPORT -> {
                val result = importResult
                importResult = null
                var text: String? = null
                val uri: Uri? = data?.data
                if (resultCode == Activity.RESULT_OK && uri != null) {
                    try {
                        text = contentResolver.openInputStream(uri)
                            ?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }
                    } catch (_: Exception) {
                        text = null
                    }
                }
                result?.success(text)
            }
        }
    }

    // ---------- location ----------

    private fun startLocation() {
        if (!hasLocationPermission()) return
        val lm = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
            ?: return
        locationManager = lm
        try {
            // Newest last-known first, honestly flagged, so the map opens
            // on the right place before the first fresh fix.
            var best: Location? = null
            for (provider in listOf(
                LocationManager.GPS_PROVIDER,
                LocationManager.NETWORK_PROVIDER,
                LocationManager.PASSIVE_PROVIDER
            )) {
                try {
                    val loc = lm.getLastKnownLocation(provider) ?: continue
                    if (best == null || loc.time > best.time) best = loc
                } catch (_: Exception) {
                }
            }
            best?.let { sendLocation(it, lastKnown = true) }

            if (lm.isProviderEnabled(LocationManager.GPS_PROVIDER)) {
                lm.requestLocationUpdates(
                    LocationManager.GPS_PROVIDER, 1000L, 1f, this
                )
            }
            if (lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)) {
                lm.requestLocationUpdates(
                    LocationManager.NETWORK_PROVIDER, 2000L, 5f, this
                )
            }
        } catch (_: SecurityException) {
            // Permission revoked between check and request.
        } catch (_: Exception) {
            // Map still works without location.
        }
    }

    private fun stopLocation() {
        try {
            locationManager?.removeUpdates(this)
        } catch (_: Exception) {
        }
    }

    private fun sendLocation(loc: Location, lastKnown: Boolean) {
        lastLocation = loc
        val sink = locationSink ?: return
        runOnUiThread {
            sink.success(
                mapOf(
                    "lat" to loc.latitude,
                    "lon" to loc.longitude,
                    "accuracy" to if (loc.hasAccuracy()) loc.accuracy.toDouble() else 0.0,
                    "time" to loc.time,
                    "provider" to (loc.provider ?: ""),
                    "lastKnown" to lastKnown,
                    "altitude" to if (loc.hasAltitude()) loc.altitude else 0.0,
                    "speed" to if (loc.hasSpeed()) loc.speed.toDouble() else -1.0
                )
            )
        }
    }

    override fun onLocationChanged(location: Location) {
        sendLocation(location, lastKnown = false)
    }

    @Deprecated("Deprecated in Java")
    override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {
    }

    override fun onProviderEnabled(provider: String) {
        startLocation()
    }

    override fun onProviderDisabled(provider: String) {
    }

    // ---------- compass sensors ----------

    private fun startSensors() {
        val sm = getSystemService(Context.SENSOR_SERVICE) as? SensorManager
            ?: return
        sensorManager = sm
        try {
            sm.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let {
                sm.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
            }
            sm.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD)?.let {
                sm.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
            }
        } catch (_: Exception) {
            // Compass is a nicety; the map must still open.
        }
    }

    private fun stopSensors() {
        try {
            sensorManager?.unregisterListener(this)
        } catch (_: Exception) {
        }
    }

    override fun onSensorChanged(event: SensorEvent) {
        when (event.sensor.type) {
            Sensor.TYPE_ACCELEROMETER -> {
                System.arraycopy(event.values, 0, accelValues, 0, 3)
                haveAccel = true
            }
            Sensor.TYPE_MAGNETIC_FIELD -> {
                System.arraycopy(event.values, 0, magneticValues, 0, 3)
                haveMagnetic = true
                magneticAccuracy = event.accuracy
            }
            else -> return
        }
        if (!haveAccel || !haveMagnetic) return
        val now = System.currentTimeMillis()
        if (now - lastHeadingSentMs < 50) return
        val rotation = FloatArray(9)
        val inclination = FloatArray(9)
        if (!SensorManager.getRotationMatrix(
                rotation, inclination, accelValues, magneticValues
            )
        ) {
            return
        }
        val orientation = FloatArray(3)
        SensorManager.getOrientation(rotation, orientation)
        var azimuth = Math.toDegrees(orientation[0].toDouble())
        if (azimuth < 0) azimuth += 360.0

        // True-north correction, same as the Java app.
        var declination = 0.0
        lastLocation?.let { loc ->
            try {
                declination = GeomagneticField(
                    loc.latitude.toFloat(),
                    loc.longitude.toFloat(),
                    if (loc.hasAltitude()) loc.altitude.toFloat() else 0f,
                    System.currentTimeMillis()
                ).declination.toDouble()
            } catch (_: Exception) {
            }
        }
        lastHeadingSentMs = now
        val sink = headingSink ?: return
        runOnUiThread {
            sink.success(
                mapOf(
                    "azimuth" to azimuth,
                    "declination" to declination,
                    "accuracy" to magneticAccuracy
                )
            )
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {
        if (sensor?.type == Sensor.TYPE_MAGNETIC_FIELD) {
            magneticAccuracy = accuracy
        }
    }

    override fun onDestroy() {
        stopLocation()
        stopSensors()
        super.onDestroy()
    }
}
