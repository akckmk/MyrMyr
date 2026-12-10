plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

val appVersion = "0.4.0"

android {
    namespace = "app.myrmyr.sender"
    compileSdk = 35

    defaultConfig {
        applicationId = "app.myrmyr.sender"
        minSdk = 29          // Android 10: needed for capturing phone audio
        targetSdk = 35
        versionCode = 6
        versionName = appVersion
    }

    // Each version gets its own file name so older builds are never overwritten.
    base.archivesName.set("MyrMyr-$appVersion")

    buildTypes {
        release {
            isMinifyEnabled = false
            // Signed with the debug key so it installs without a Play Store account.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
}
