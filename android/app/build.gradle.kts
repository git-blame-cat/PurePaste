import java.io.File
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
    id("com.google.devtools.ksp")
}

val hasInjectedSigning = providers.gradleProperty("android.injected.signing.store.file").isPresent
val localSigningFile = listOf(
    rootProject.file("keystore/signing.properties"),
    File(System.getProperty("user.home"), ".config/purepaste/android-signing.properties")
).firstOrNull { it.isFile }
val localSigningProps = Properties().apply {
    if (!hasInjectedSigning && localSigningFile != null) {
        localSigningFile.inputStream().use { load(it) }
    }
}
val hasLocalSigning = !hasInjectedSigning &&
    localSigningFile != null &&
    !localSigningProps.getProperty("storeFile").isNullOrBlank() &&
    !localSigningProps.getProperty("storePassword").isNullOrBlank() &&
    !localSigningProps.getProperty("keyAlias").isNullOrBlank() &&
    !localSigningProps.getProperty("keyPassword").isNullOrBlank()

val scriptUnifiedVersion = providers.exec {
    workingDir = rootProject.file("..")
    commandLine("python3", "scripts/ci/publish_client_release.py", "--action", "print-version")
    isIgnoreExitValue = true
}.standardOutput.asText.map { it.trim() }.getOrElse("")
val unifiedVersion = if (Regex("""^\d+\.\d+\.\d+$""").matches(scriptUnifiedVersion)) {
    scriptUnifiedVersion
} else {
    rootProject.file("../VERSION").takeIf { it.isFile }?.readText(Charsets.UTF_8)?.trim() ?: "3.0.55"
}
val unifiedVersionParts = unifiedVersion.split(".").map { it.toInt() }
require(unifiedVersionParts.size == 3) { "版本号必须为 x.y.z 语义化版本：$unifiedVersion" }
// 与 scripts/ci/publish_client_release.py 统一采用 major*100000+minor*1000+patch 位宽，防止 patch>=100 碰撞下一 minor
val unifiedVersionCode = unifiedVersionParts[0] * 100000 + unifiedVersionParts[1] * 1000 + unifiedVersionParts[2]

android {
    namespace = "com.purepaste.app"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.purepaste.app"
        minSdk = 35
        targetSdk = 36
        versionCode = unifiedVersionCode
        versionName = unifiedVersion

        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    signingConfigs {
        if (hasLocalSigning && localSigningFile != null) {
            create("release") {
                val rawStorePath = localSigningProps.getProperty("storeFile")
                val resolvedStore = File(rawStorePath).let { candidate ->
                    if (candidate.isAbsolute) candidate else File(localSigningFile.parentFile, rawStorePath)
                }
                storeFile = resolvedStore
                storePassword = localSigningProps.getProperty("storePassword")
                keyAlias = localSigningProps.getProperty("keyAlias")
                keyPassword = localSigningProps.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        debug {
            if (hasLocalSigning) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
        release {
            if (hasLocalSigning) {
                signingConfig = signingConfigs.getByName("release")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_21
        targetCompatibility = JavaVersion.VERSION_21
    }
    kotlinOptions {
        jvmTarget = "21"
    }
    buildFeatures {
        compose = true
        buildConfig = true
    }
}

dependencies {
    compileOnly(project(":hidden-api-stubs"))
    val composeBom = platform("androidx.compose:compose-bom:2025.04.01")
    implementation(composeBom)
    implementation("androidx.core:core-ktx:1.16.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.9.0")
    implementation("androidx.savedstate:savedstate-ktx:1.3.0")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")

    // Room SQLite + FTS5
    implementation("androidx.room:room-runtime:2.7.1")
    implementation("androidx.room:room-ktx:2.7.1")
    implementation("androidx.sqlite:sqlite-bundled:2.5.1")
    ksp("androidx.room:room-compiler:2.7.1")

    // OkHttp (HTTP + WebSocket + 4 MiB 流式分块)
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    // 官方预编译 Zstd AAR（arm64-v8a，与 androidx.sqlite:sqlite-bundled 同属标准依赖，零自研 C/NDK/JNI，兼容 Android 15 ART）。
    implementation("com.github.luben:zstd-jni:1.5.7-2@aar")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.8.1")
    implementation("androidx.exifinterface:exifinterface:1.4.1")

    // ML Kit 高密度配对二维码扫码
    implementation("com.google.mlkit:barcode-scanning:17.3.0")
    implementation("com.google.zxing:core:3.5.3")
    implementation("androidx.camera:camera-camera2:1.4.2")
    implementation("androidx.camera:camera-lifecycle:1.4.2")
    implementation("androidx.camera:camera-view:1.4.2")
}
