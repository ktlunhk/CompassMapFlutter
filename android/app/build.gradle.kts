plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Signing is read from environment variables so no keystore or password
// is ever committed. Debug: set COMPASSMAP_DEBUG_KEYSTORE (+ passwords /
// alias) to sign with the preserved CompassMap debug key, so the build
// installs over the Java app and keeps saved spots. Release: set
// COMPASSMAP_KEYSTORE_PATH (+ passwords / alias) from CI secrets.
// Without them, Flutter's debug key is used and the build cannot be
// uploaded to Play.
val debugKeystore = System.getenv("COMPASSMAP_DEBUG_KEYSTORE")
val releaseKeystore = System.getenv("COMPASSMAP_KEYSTORE_PATH")
val hasDebugKey = debugKeystore != null && java.io.File(debugKeystore).exists()
val hasReleaseKey = releaseKeystore != null && java.io.File(releaseKeystore).exists()

android {
    // Same package id as the Java app: install-over keeps spots/settings.
    namespace = "com.compassmap"
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.compassmap"
        minSdk = flutter.minSdkVersion
        // Google Play requires new apps to target API 36 (Android 16).
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasDebugKey) {
            getByName("debug") {
                storeFile = file(debugKeystore)
                storePassword = System.getenv("COMPASSMAP_DEBUG_STORE_PASSWORD") ?: "android"
                keyAlias = System.getenv("COMPASSMAP_DEBUG_KEY_ALIAS") ?: "androiddebugkey"
                keyPassword = System.getenv("COMPASSMAP_DEBUG_KEY_PASSWORD") ?: "android"
            }
        }
        if (hasReleaseKey) {
            create("release") {
                storeFile = file(releaseKeystore)
                storePassword = System.getenv("COMPASSMAP_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("COMPASSMAP_KEY_ALIAS")
                keyPassword = System.getenv("COMPASSMAP_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseKey) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
