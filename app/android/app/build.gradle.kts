import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 署名はプロジェクト専用キーストア（pdf-reader/.local/ 配下、VM交換でも残る場所）を使う。
// 既定デバッグ鍵は使わない（鍵が変わると上書きインストールできずデータが消えるため）。
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("../../.local/key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "jp.dobulab.pdf_no_kotae"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    signingConfigs {
        create("pdfNoKotae") {
            keyAlias = keystoreProperties["keyAlias"] as String?
            keyPassword = keystoreProperties["keyPassword"] as String?
            storeFile = keystoreProperties["storeFile"]?.let { rootProject.file(it as String) }
            storePassword = keystoreProperties["storePassword"] as String?
        }
    }

    defaultConfig {
        applicationId = "jp.dobulab.pdf_no_kotae"
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        debug {
            signingConfig = signingConfigs.getByName("pdfNoKotae")
        }
        release {
            signingConfig = signingConfigs.getByName("pdfNoKotae")
            isMinifyEnabled = false
            isShrinkResources = false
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

// R-01（v1.6.0）：ML Kit の診断データ送信部品を依存から除外する。
// com.google.mlkit:common が引き込む transport-backend-cct は、端末情報・
// アプリ情報・端末ID・パフォーマンス指標を Google へ送るための部品で、
// これが INTERNET 権限の出所にもなっていた。本アプリは「端末から出さない」
// が設計の柱のため、部品ごと外して申告（収集なし）と実態を一致させる。
// バックエンドが無い場合、計測イベントは端末内で破棄されるだけで、
// OCR（文字化）・スキャン等の ML Kit 本体の機能には影響しない。
configurations.all {
    exclude(group = "com.google.android.datatransport", module = "transport-backend-cct")
}
