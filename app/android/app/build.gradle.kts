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

dependencies {
    // 文字化（OCR）の日本語モデル。プラグインには欧文しか入っておらず、
    // これが無いと文字化を始めた瞬間に ClassNotFoundException でアプリごと落ちる。
    // 版はプラグイン（google_mlkit_text_recognition）が参照するものに合わせる
    implementation("com.google.mlkit:text-recognition-japanese:16.0.1")
}

// R-01（v1.6.0→v1.6.1で方式変更）：ML Kit の診断データ送信を止める。
//
// v1.6.0 では transport-backend-cct を Gradle でモジュールごと除外したが、
// その AAR には送信部品（CctTransportBackend 等）だけでなく、ML Kit の
// ログ基盤クラス（com.google.android.datatransport.cct.CCTDestination）が
// 同梱されており、除外でそのクラスまで消えた。ML Kit のロガー
// （common の zzsp／document-scanner の zztx）はコンストラクタ冒頭で
// CCTDestination.INSTANCE を参照するため、スキャン起動時に
// NoClassDefFoundError でアプリごと落ちる不具合になった（実機報告
// 2026-12-10、dex 解析で証拠確認済み。記録 docs/FIX_v1.6.1.md）。
//
// v1.6.1 の方式：モジュールは依存に戻し、送信経路だけをマニフェストで断つ。
//   1. AndroidManifest で TransportBackendDiscovery の backend: メタデータを
//      除去 → バックエンドが登録されず、計測イベントは transport-runtime が
//      保存前に破棄する（DefaultScheduler のバイトコードで確認済み）
//   2. INTERNET / ACCESS_NETWORK_STATE は tools:node="remove" で除去済み
//      → アプリプロセスは OS レベルで通信できない
// 検証は app/verify_release_apk.sh（APK の権限・マニフェスト・dex を実測）。
