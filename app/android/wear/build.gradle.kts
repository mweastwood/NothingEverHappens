import java.io.File
import java.util.Properties
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("com.google.gms.google-services")
    id("kotlin-android")
}

val wearVersionCodeProp = (project.findProperty("wearVersionCode") as String?)?.toIntOrNull()
    ?: System.getenv("WEAR_VERSION_CODE")?.toIntOrNull()
    ?: 500000001
val wearVersionNameProp = (project.findProperty("wearVersionName") as String?)
    ?: System.getenv("WEAR_VERSION_NAME")
    ?: "1.0.0"

android {
    namespace = "com.mweastwood.nothing_ever_happens.wear"
    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        buildConfig = true
        resValues = true
    }

    flavorDimensions += "env"

    productFlavors {
        create("dev") {
            dimension = "env"
            applicationIdSuffix = ".dev"
            resValue("string", "app_name", "NEH Watch (Dev)")
            buildConfigField(
                "String",
                "CLOUD_FUNCTIONS_BASE_URL",
                "\"https://us-central1-nothing-ever-happens-dev.cloudfunctions.net\""
            )
        }
        create("prod") {
            dimension = "env"
            resValue("string", "app_name", "Nothing Ever Happens")
            buildConfigField(
                "String",
                "CLOUD_FUNCTIONS_BASE_URL",
                "\"https://us-central1-nothing-ever-happens-prod.cloudfunctions.net\""
            )
        }
    }

    defaultConfig {
        // Must match the phone app's applicationId for Google Play Wear OS multi-APK/AAB distribution.
        applicationId = "com.mweastwood.nothing_ever_happens"
        minSdk = 30
        targetSdk = 35
        // Distinct non-overlapping versionCode range from phone AAB (+500,000,000 offset).
        versionCode = wearVersionCodeProp
        versionName = wearVersionNameProp
    }

    signingConfigs {
        create("release") {
            val storeFileEnv = System.getenv("ANDROID_KEYSTORE_PATH")
            if (storeFileEnv != null) {
                val rawFile = File(storeFileEnv)
                storeFile = when {
                    rawFile.isAbsolute -> rawFile
                    file(storeFileEnv).exists() -> file(storeFileEnv)
                    rootProject.file("app/$storeFileEnv").exists() -> rootProject.file("app/$storeFileEnv")
                    else -> rootProject.file(storeFileEnv)
                }
                storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("ANDROID_KEY_ALIAS")
                keyPassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
            } else {
                val keystorePropertiesFile = rootProject.file("key.properties")
                if (keystorePropertiesFile.exists()) {
                    val properties = Properties().apply {
                        load(keystorePropertiesFile.inputStream())
                    }
                    val propStore = properties.getProperty("storeFile")
                    val rawProp = File(propStore)
                    storeFile = when {
                        rawProp.isAbsolute -> rawProp
                        file(propStore).exists() -> file(propStore)
                        rootProject.file("app/$propStore").exists() -> rootProject.file("app/$propStore")
                        else -> rootProject.file(propStore)
                    }
                    storePassword = properties.getProperty("storePassword")
                    keyAlias = properties.getProperty("keyAlias")
                    keyPassword = properties.getProperty("keyPassword")
                } else {
                    val debugConfig = signingConfigs.getByName("debug")
                    storeFile = debugConfig.storeFile
                    storePassword = debugConfig.storePassword
                    keyAlias = debugConfig.keyAlias
                    keyPassword = debugConfig.keyPassword
                }
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            signingConfig = signingConfigs.getByName("release")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    // Wear OS Tiles + ProtoLayout (swipe-left glanceable Tile, no watch face)
    implementation("androidx.wear.tiles:tiles:1.4.1")
    implementation("androidx.wear.protolayout:protolayout:1.2.1")
    implementation("androidx.wear.protolayout:protolayout-material:1.2.1")
    implementation("androidx.wear.protolayout:protolayout-expression:1.2.1")
    implementation("androidx.wear:wear:1.3.0")

    // Core AndroidX + Coroutines + Guava ListenableFuture for TileService
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.activity:activity-ktx:1.9.3")
    implementation("androidx.fragment:fragment-ktx:1.8.6")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.concurrent:concurrent-futures-ktx:1.2.0")
    implementation("com.google.guava:guava:33.3.1-android")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-play-services:1.9.0")

    // Offline cache & resilient background sync over Watch Wi-Fi/LTE
    implementation("androidx.datastore:datastore-preferences:1.1.2")
    implementation("androidx.work:work-runtime-ktx:2.10.0")

    // Standalone Wear OS Credential Manager Google Sign-In
    implementation("androidx.credentials:credentials:1.3.0")
    implementation("androidx.credentials:credentials-play-services-auth:1.3.0")
    implementation("com.google.android.libraries.identity.googleid:googleid:1.1.1")

    // Firebase Auth (Bearer tokens), Firestore (watch FCM device registration), Messaging (direct watch push)
    implementation(platform("com.google.firebase:firebase-bom:33.7.0"))
    implementation("com.google.firebase:firebase-auth")
    implementation("com.google.firebase:firebase-firestore")
    implementation("com.google.firebase:firebase-messaging")

    // JVM Unit Tests
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
