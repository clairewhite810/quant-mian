plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("dev.flutter.flutter-gradle-plugin")
}

val unsignedRelease = System.getenv("QUANT_UNSIGNED_RELEASE") == "1"

android {
    namespace = "com.quant.terminal.quant_mobile_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "com.quant.terminal.quant_mobile_app"
        minSdk = flutter.minSdkVersion
        targetSdk = 35
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["quantAppLabel"] = "量化终端"
        multiDexEnabled = true
    }

    signingConfigs {
        create("release") {
            val keystorePath = System.getenv("QUANT_KEYSTORE_PATH") ?: System.getenv("ANDROID_KEYSTORE_PATH")
            val keystorePassword = System.getenv("QUANT_KEYSTORE_PASSWORD") ?: System.getenv("ANDROID_KEYSTORE_PASSWORD")
            val aliasName = System.getenv("QUANT_KEY_ALIAS") ?: System.getenv("ANDROID_KEY_ALIAS")
            val aliasPassword = System.getenv("QUANT_KEY_PASSWORD") ?: System.getenv("ANDROID_KEY_PASSWORD")
            if (!keystorePath.isNullOrBlank() &&
                !keystorePassword.isNullOrBlank() &&
                !aliasName.isNullOrBlank() &&
                !aliasPassword.isNullOrBlank() &&
                file(keystorePath).isFile
            ) {
                storeFile = file(keystorePath)
                storePassword = keystorePassword
                keyAlias = aliasName
                keyPassword = aliasPassword
                enableV1Signing = true
                enableV2Signing = true
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (unsignedRelease) null else signingConfigs.getByName("release")
            isMinifyEnabled = false
            isShrinkResources = false
        }
        debug {
            applicationIdSuffix = ".debug"
            manifestPlaceholders["quantAppLabel"] = "量化终端（测试版）"
            val update = System.getenv("QUANT_SIGN_DEBUG_UPDATE") == "1"
            val config = signingConfigs.getByName(if (update) "release" else "debug")
            require(!update || config.storeFile?.isFile == true) {
                "To update a debug installation, use the existing signing keystore."
            }
            signingConfig = config
        }
    }
}

val releaseKeystore = android.signingConfigs.getByName("release").storeFile
val verifyReleaseSigning = tasks.register("verifyReleaseSigning") {
    doLast {
        require(unsignedRelease || releaseKeystore?.isFile == true) {
            "Release APK requires the existing Android keystore and signing settings. See README.md."
        }
    }
}

tasks.matching { it.name == "preReleaseBuild" }.configureEach {
    dependsOn(verifyReleaseSigning)
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}

flutter {
    source = "../.."
}
