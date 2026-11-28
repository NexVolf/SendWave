import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import java.io.FileInputStream
import java.security.MessageDigest

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "local.edgebar.portal"
    compileSdk = 35
    buildToolsVersion = "35.0.0"

    defaultConfig {
        applicationId = "local.edgebar.portal"
        minSdk = 26
        targetSdk = 35
        versionCode = 8
        versionName = "0.5.0"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            // Sign with debug key when no release keystore is configured so APK installs via QR/ADB out of the box.
            signingConfig = signingConfigs.getByName("debug")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
    }

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

// The Mac watches this sidecar and pushes an "update available" event to paired phones
// as soon as a freshly built APK appears.
val writePortalApkMetadata = tasks.register("writePortalApkMetadata") {
    group = "build"
    description = "Writes edgeportal-apk.json beside release/debug APKs for in-app updates."
    val apkRoot = layout.buildDirectory.dir("outputs/apk")
    doLast {
        listOf("release" to "app-release.apk", "debug" to "app-debug.apk").forEach { (variant, apkName) ->
            val variantDir = apkRoot.get().dir(variant).asFile
            val apk = File(variantDir, apkName)
            if (!apk.isFile) return@forEach
            val digest = MessageDigest.getInstance("SHA-256")
            FileInputStream(apk).use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    digest.update(buffer, 0, read)
                }
            }
            val sha = digest.digest().joinToString("") { "%02x".format(it) }
            File(variantDir, "edgeportal-apk.json").writeText(
                "{\"versionCode\":${android.defaultConfig.versionCode}," +
                    "\"versionName\":\"${android.defaultConfig.versionName}\"," +
                    "\"sizeBytes\":${apk.length()},\"sha256\":\"$sha\"}"
            )
        }
    }
}

tasks.matching { it.name == "assembleRelease" || it.name == "assembleDebug" }.configureEach {
    finalizedBy(writePortalApkMetadata)
}

dependencies {
    implementation("org.bouncycastle:bcprov-jdk18on:1.77")
    implementation("org.bouncycastle:bcpkix-jdk18on:1.77")
    val composeBom = platform("androidx.compose:compose-bom:2024.11.00")
    implementation(composeBom)

    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")

    // QR Code Scanning (CameraX + ML Kit)
    implementation("androidx.camera:camera-core:1.4.0")
    implementation("androidx.camera:camera-camera2:1.4.0")
    implementation("androidx.camera:camera-lifecycle:1.4.0")
    implementation("androidx.camera:camera-view:1.4.0")
    implementation("com.google.mlkit:barcode-scanning:17.3.0")

    // Pinned TLS WebSocket + Streaming HTTP Upload
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    testImplementation("junit:junit:4.13.2")
}

