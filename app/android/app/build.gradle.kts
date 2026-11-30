plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.nigraantv.broadcasting.nigraan_broadcasting_studio"
    // Phase 8 (CI run #4): file_picker is compiled against
    // android-34 while its flutter_plugin_android_lifecycle
    // dependency requires compileSdk 36+, so
    // :file_picker:checkDebugAarMetadata fails the build. Set
    // explicitly to 36 (Flutter's default for 3.47.8 is also 36, but
    // the explicit value pins it); the root build.gradle.kts hook
    // raises every library project below 36 up to 36 as well.
    // targetSdk / minSdk are NOT lowered by this change.
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // Nigraan Broadcasting Studio day-1 signing key. The CI workflow
    // decodes the KEYSTORE_BASE64 secret into
    // android/app/nigraan-broadcasting.keystore and passes the
    // passwords via environment variables. The keystore file itself is
    // never committed to the repo (see .gitignore). Without it, builds
    // fall back to the standard debug key (local development only) -
    // never ship a build signed with a different key, or installed
    // users would need to uninstall before updating.
    val nigraanBroadcastingKeystoreFile =
        file("nigraan-broadcasting.keystore")
    if (nigraanBroadcastingKeystoreFile.exists()) {
        signingConfigs.create("nigraan-broadcasting") {
            storeFile = nigraanBroadcastingKeystoreFile
            storePassword = System.getenv("KEYSTORE_STORE_PASSWORD")
            keyAlias = "nigraan-broadcasting"
            keyPassword = System.getenv("KEYSTORE_KEY_PASSWORD")
        }
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.nigraantv.broadcasting.nigraan_broadcasting_studio"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        debug {
            if (nigraanBroadcastingKeystoreFile.exists()) {
                signingConfig =
                    signingConfigs.getByName("nigraan-broadcasting")
            }
        }
        release {
            // Same stable day-1 key as debug, so updates never force a
            // reinstall. Falls back to the debug key only when the
            // keystore file is absent (local dev only). NO shrinking,
            // NO compression (Jaani/Doner pattern).
            isMinifyEnabled = false
            isShrinkResources = false
            if (nigraanBroadcastingKeystoreFile.exists()) {
                signingConfig =
                    signingConfigs.getByName("nigraan-broadcasting")
            } else {
                signingConfig = signingConfigs.getByName("debug")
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
