# FIX v1.6.1 — スキャンのクラッシュ修正（2026-12-10）

- 対象: v1.6.0（versionCode 8）→ **v1.6.1（versionCode 9）**
- 交付物: `~/workspace/your_files/PdfNoKotae_9.apk`（arm64-v8a、37,769,686 bytes）
- 不具合報告: 本棚の入り口「紙をスキャンして送りたい」を押すとクラッシュする（ユーザー報告 2026-12-10）

## 根本原因

v1.6.0 の R-01 対応で Gradle モジュール `com.google.android.datatransport:transport-backend-cct` を
丸ごと除外したことが原因。除外した AAR には送信部品（`CctTransportBackend` 等）だけでなく、
ML Kit のイベントロガーが**直接参照する** `com.google.android.datatransport.cct.CCTDestination`
も含まれていた（transport-api 2.2.1 には存在しないことを AAR 展開で確認）。

- ML Kit 共通ロガー `zzsp`（mlkit common 18.11.0）とスキャナ側ロガー `zztx`
  （play-services-mlkit-document-scanner 16.0.0）は、コンストラクタの第一歩で
  `getstatic CCTDestination.INSTANCE` を実行する（javap バイトコードで確認）。
- dex 実測: v1.5.0 の PdfNoKotae_7.apk は `cct` パッケージ全体を**定義**しているが、
  v1.6.0 の PdfNoKotae_8.apk は `cct` クラスを一切定義していない（zzsp/zztx は残存）。
- そのためスキャン開始 → `GmsDocumentScanning.getClient()` → ロガー生成 →
  **`NoClassDefFoundError`**（Error であり、Dart 側 `shelf.dart _scan()` の try/catch でも
  プラグイン側でも捕捉されない）→ プロセスクラッシュ。
- OCR（zzsp 経由）も同じ潜在欠陥を持っていた（実機未確認のまま埋まっていた）。
- v1.6.0 の修正記録が見逃した理由: dex の文字列走査で "CctTransportBackend" の不在
  （0件）だけを確認し、同一成果物内の他クラス（CCTDestination）の有無を見ていなかった。

## 修正内容（方針「端末から出さない」は不変）

1. `app/android/app/build.gradle.kts`: モジュール除外
   `configurations.all { exclude transport-backend-cct }` を**撤去**し、
   クラス一式（CCTDestination 含む）を dex に戻した。理由をコメントで明記。
2. `app/android/app/src/main/AndroidManifest.xml`: `<application>` 内に
   `TransportBackendDiscovery` サービス宣言（`tools:node="merge"`）を追加し、
   子要素で `backend:com.google.android.datatransport.cct.CctBackendFactory` の
   メタデータを `tools:node="remove"` で除去。→ 送信バックエンドは**登録されない**。
   INTERNET / ACCESS_NETWORK_STATE の `tools:node="remove"` は従来どおり維持。
3. バージョン: `pubspec.yaml` 1.6.0+8 → **1.6.1+9**、`lib/about.dart` の表示も 1.6.1 に更新。

### 送信が起きないことの根拠（transport-runtime 2.2.6 のバイトコードで確認）

- `MetadataBackendRegistry.get`: ファクトリ未登録なら null を返す。
- `BackendFactoryProvider.get`: マニフェストに `backend:` メタデータが無ければ null を返す。
- `DefaultScheduler`: その場合 "Transport backend 'cct' is not registered" とログして
  イベントを**保存前に破棄**する。独立プロジェクトでの同方式の実績も確認済み
  （NativeLM ブログ／QR Viewer の DPIA、Pixel 9a 実機検証）。

## 回帰ガード

### APK 静的検証 `app/verify_release_apk.sh`（新設）

ビルド済み APK に対して 4 点を実測する:

1. INTERNET 権限が無い
2. ACCESS_NETWORK_STATE 権限が無い
3. バイナリマニフェストに `backend:` メタデータが無い
4. `CCTDestination` が dex に**定義**されている

| 対象 | 結果 |
|---|---|
| PdfNoKotae_8.apk（v1.6.0） | **FAIL — 4 のみ不合格**（クラッシュ原因を正確に指す） |
| PdfNoKotae_7.apk（v1.5.0） | FAIL — 1〜3 不合格・4 合格（元の R-01 問題） |
| PdfNoKotae_9.apk（v1.6.1） | **全 4 点合格** |

### Dart テスト `app/test/scan_fix_test.dart`（新設 4 件）

`google_mlkit_document_scanner` の MethodChannel をモックし、本棚のスキャン導線を通す:

- 成功経路: スキャン結果 PDF が本棚へ取り込まれる（fromScan=true、pageCount=1、onOpenDoc へ渡る）
- 失敗経路: PlatformException → SnackBar「スキャンできませんでした。時間をおいて、もう一度試してください。」を表示しアプリは生存
- キャンセル経路: 静かに戻る
- ScanService の null 結果 → null

### フルスイート

**73 件全合格**（従来 69 件 + 新規 4 件）。

## 交付 APK の実測

- versionName **1.6.1** / versionCode **2009**（ABI 分割 APK のオフセット表示。ベースは 9）
- 署名: 証明書 SHA-256 `f4f667c61e02b0526743a555a17de805eee3bafaf6e05f50ec5ce7494782e3b2`
  （DN: CN=PDF no Kotae, O=DOBU LAB, C=JP）— 従来と同一で上書きインストール可
- INTERNET 権限: **無し（実測）**、ACCESS_NETWORK_STATE も無し

## ビルド時の障害（記録）

ビルドが 8 回失敗した。アプリ側の変更とは無関係の環境障害 2 件:

1. **Flutter SDK 内蔵 Gradle ビルドのロック固着**: 全 Flutter プロジェクト共有の
   `flutter_tools/gradle/.gradle/buildOutputCleanup` のロック所有者（PID 36825）が
   死亡したまま残り、後続ビルドが「Timeout waiting to lock」で設定評価に失敗。
   Gradle 9.3.1 の設定キャッシュ販促ハンドラが本来のエラーを隠し、
   "The settings are not yet available for build." とだけ表示されたため切り分けに時間を要した。
   `--debug` 実行で真因を特定。ロックが解放された後は設定評価を通過した。
   あわせて VM ローカル設定 `gradle-home/gradle.properties` に HTTP タイムアウト延長
   （connection 120s / socket 300s）を追加（プロジェクトのソースではない）。
2. **デーモンの消失**: 他プロジェクトのビルドが集中しメモリ逼迫（空き 274MB〜）した時間帯に
   Gradle デーモンが 2 回消失（OOM の疑い）。負荷の落ちた時間帯に再実行して成功。

## 残る実機確認事項

- スキャンが実際に起動し、撮影→PDF 取り込みまで通ること（本修正の本丸）
- OCR が同じ根本原因から回復していること
- その他 `docs/REAL_DEVICE_CHECKS.md` の残件（署名フローの通し、実行中の共有取り込み、大規模 PDF 等）
