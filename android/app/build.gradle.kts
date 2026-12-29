plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Prepared by tool/prepare-android-cad.ps1 from an authorized local YiMap build.
val cadRuntime = rootProject.file("../vendor/android/nativeCad")
val nativeCad = cadRuntime.resolve("jniLibs/arm64-v8a/libyimap_cad_jni.so").isFile
val cadX64Runtime = rootProject.file("../vendor/android/nativeCadX64")
val includeCadX64 = nativeCad && cadX64Runtime.resolve("jniLibs/x86_64/libyimap_cad_jni.so").isFile
if (!nativeCad) logger.warn("Android CAD runtime unavailable. Run tool/prepare-android-cad.ps1 for ARM64 drawing preview.")

android {
    namespace = "dev.syncdesk.sync_everything"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "dev.syncdesk.sync_everything"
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

    if (nativeCad) {
        sourceSets.getByName("main") {
            assets.srcDir(cadRuntime.resolve("assets"))
            jniLibs.srcDir(cadRuntime.resolve("jniLibs"))
            if (includeCadX64) {
                assets.srcDir(cadX64Runtime.resolve("assets"))
                jniLibs.srcDir(cadX64Runtime.resolve("jniLibs"))
            }
        }
        // Mono resolves its native dependencies in applicationInfo.nativeLibraryDir.
        // Keep Flutter's ABI list intact, including x86_64 and 32-bit ARM.
        packaging.jniLibs.useLegacyPackaging = true
    }

    buildTypes {
        release {
            if (nativeCad) proguardFiles("proguard-native-cad.pro")
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

dependencies {
    if (nativeCad) implementation(files(cadRuntime.resolve("classpath/android-crypto.jar")))
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
