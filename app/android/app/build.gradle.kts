plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.cet.cet_app"
    compileSdk = flutter.compileSdkVersion
    // Match desktop_drop and integration_test. Existing Rust .so files keep
    // their Android ABI compatibility across NDK versions.
    ndkVersion = "28.2.13676358"
    // Likewise pinned to an installed version: AGP would otherwise fetch 36.0.0.
    buildToolsVersion = "36.1.0"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.cet.cet_app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // The bundled Rust core and foreground capture services target API 26.
        minSdk = maxOf(flutter.minSdkVersion, 26)
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // Flutter's default filters include every supported ABI, including
        // stale Rust libraries left by earlier builds. Respect an explicit
        // target for a single APK; split APKs manage their own ABI selection.
        val targetPlatforms = project.findProperty("target-platform")
            ?.toString()?.split(",")?.filter { it.isNotBlank() }.orEmpty()
        val splitPerAbi = project.findProperty("split-per-abi")
            ?.toString()?.toBoolean() == true
        if (targetPlatforms.isNotEmpty() && !splitPerAbi) {
            val targetAbis = targetPlatforms.map { platform ->
                when (platform.trim()) {
                    "android-arm" -> "armeabi-v7a"
                    "android-arm64" -> "arm64-v8a"
                    "android-x64" -> "x86_64"
                    else -> error("Unsupported Android target: $platform")
                }
            }
            ndk {
                abiFilters.clear()
                abiFilters.addAll(targetAbis)
            }
        }
    }

    // A release without publisher credentials stays unsigned. Debug builds
    // continue to use Android's development keystore.
    val releaseStore = System.getenv("CET_ANDROID_KEYSTORE")
    if (!releaseStore.isNullOrBlank()) {
        val password = System.getenv("CET_ANDROID_STORE_PASSWORD")
        require(!password.isNullOrBlank()) { "CET_ANDROID_STORE_PASSWORD is required" }
        signingConfigs.create("cetRelease") {
            storeFile = file(releaseStore)
            storePassword = password
            keyAlias = System.getenv("CET_ANDROID_KEY_ALIAS") ?: "cet-release"
            keyPassword = System.getenv("CET_ANDROID_KEY_PASSWORD") ?: password
        }
    }
    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("cetRelease")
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

dependencies {
    testImplementation("junit:junit:4.13.2")
}
