# リリース品質レビュー指摘の修正記録 — v1.6.0

実施日：2026-12-09
対象：RELEASE_REVIEW_v1.md（判定：差し戻し、指摘14件）のうち **重大＋中の10件**
方針決定：ユーザー（2026-12-09）— R-01 は「通信部品を外して『端末から出さない』を守る」

## 交付物

| 項目 | 内容 |
|---|---|
| APK | `~/workspace/your_files/PdfNoKotae_8.apk`（arm64-v8a 版、37,753,108 バイト ≈37.8MB） |
| versionName / versionCode | 1.6.0 / 8（aapt 実測：APK は ABI 分割オフセット込みで 2008） |
| AAB | `store/app-release.aab`（77,921,909 バイト、bundletool 実測 versionCode 8 / versionName 1.6.0） |
| 署名 | apksigner 検証 OK。証明書 DN `CN=PDF no Kotae, O=DOBU LAB, C=JP`、SHA-256 `f4f667c61e02b0526743a555a17de805eee3bafaf6e05f50ec5ce7494782e3b2` — 従来と完全一致（上書きインストール可） |
| テスト | フルスイート **69件全合格**（既存67件を維持＋新規2件）。`flutter analyze` は info レベルのみ（新規の警告・エラーなし） |

---

## R-01（重大）：通信部品を外し、申告と実態を一致させた

**やったこと**
1. `android/app/build.gradle.kts` に依存除外を追加：
   `com.google.android.datatransport:transport-backend-cct` を全構成から除外
2. アプリの AndroidManifest に `INTERNET` / `ACCESS_NETWORK_STATE` の
   `tools:node="remove"` を追加（どのライブラリが宣言してもマージ時に除去される二重の担保）

**証拠（すべて実測）**
- 依存ツリー（releaseRuntimeClasspath）：transport-backend-cct は**不在**。
  残るのは transport-api / transport-runtime（ML Kit 内部のイベント基盤）だけ
- 交付 APK の dex を文字列走査：`CctTransportBackend` は **0件**
- マージ済みマニフェスト：バックエンド登録用の `backend:` メタデータは **0件**
  （送信先が登録されていないため、基盤が残っていても送る先が存在しない）
- aapt で交付 APK の権限を実測：`jp.dobulab.pdf_no_kotae.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION`
  （Flutter 自身のもの）のみ。**INTERNET は無い**
- AAB 側も bundletool で実測：INTERNET の出現 **0件**

**結果**
- アプリプロセスに INTERNET 権限が無い＝OS レベルで通信できない。
  データセーフティ申告「収集なし・共有なし」と、ポリシーの
  「通信を行いません」は**実態と一致**した
- そのためポリシー文面（docs/PRIVACY_POLICY.md／lib/about.dart）と
  申告叩き台（store/listing.md）の**改訂は不要**と判断し、文面は変更していない
  （コード側を文面に合わせるのがユーザーの選んだ方向）
- 残る transport-runtime の部品（スケジューラ等）は送信先バックエンドが
  無いためイベントは破棄される。権限が無い以上、仮に部品が動いても外へ出ない

**正直な留保**
- 除外の検証は「ビルド・依存・マニフェスト」レベル＋自動テスト（69件）まで。
  ML Kit のネイティブ実行時挙動（OCR・スキャンが実機で従来どおり動くか）は
  実機でしか確定できないため、実機確認チェックリストの最優先に入れた
  （docs/REAL_DEVICE_CHECKS.md）

## R-04（重大）：AAB 再生成＋手順のスクリプト化

- `app/build.sh` に `--aab` モードを追加：`flutter build appbundle` →
  `store/app-release.aab` へ配置までを一括で行う（従来の APK 手順は不変）
- その手順で v1.6.0 の AAB を再生成し、旧版（v1.2.0 / versionCode 4）と差し替え。
  bundletool 実測：versionCode **8** / versionName **1.6.0**

## R-05（中）：Auto Backup の対処

- AndroidManifest に `android:allowBackup="false"` を明示
- あわせて `res/xml/data_extraction_rules.xml`（クラウドバックアップ＋端末間移行の
  全ドメイン除外）と `res/xml/backup_rules.xml`（旧形式の全除外）を追加し、
  マージ済みマニフェストに両方が入っていることを確認
- これでポリシー §2「すべて利用者の端末の中だけに保存されます」と実態が一致

## R-06（中）：実行中の共有 PDF が取り込まれない不具合の修正

- 原因：MainActivity.onNewIntent は置き場（initialSharedPath）を更新するだけで、
  Dart 側は起動時に1回しか回収していなかった
- 修正：ネイティブ側は onNewIntent で MethodChannel `pdf_no_kotae/intent` の
  `onSharedFile` を呼び、Dart 側へ即時通知する（チャンネル未接続時のみ従来の置き場経由）。
  Dart 側（lib/main.dart）は受け口を initState で登録し、起動時回収と共通の
  `_importSharedFile`（取り込み→ページ数取得→開く）で処理する
- 回帰テスト：`test/release_fix_test.dart` の R-06 テスト
  （path_provider をモックし、実行中の共有メッセージを模して
  「取り込まれて読む画面が開く」までを通しで確認）

## R-07（中）：「サインして返す」の通しテスト追加

- ReaderScreen にテスト用シーム `debugOpenDocument`（@visibleForTesting、
  実運用では常に null）を追加し、pdfx のネイティブ描画が無い環境でも
  読む画面を通しで動かせるようにした（フェイク文書はテスト側に実装）
- 通しテスト（`test/release_fix_test.dart` の R-07 テスト）：
  署名直行で開く → 署名シートが自動表示 → 「文字」で署名を作成 →
  ページをタップして貼る（実 PDF への焼き込みまで実行）→
  「送る」アクション付き案内 → 送信シート表示、までを自動で守る
- 実機スモーク（署名フローを1回通す）は実機確認チェックリストにも残してある

## R-08（中）：git 管理の開始

- `~/workspace/pdf-reader/` を git リポジトリ化（main ブランチ）
- ルート `.gitignore`：`.local/`（署名鍵・パスワード）、`app/.local-build/`、
  ビルド成果物、`*.apk` / `*.aab` を除外。ステージ時に鍵ファイルが
  含まれていないことを確認済み
- 初回コミット `1db1c6f`（v1.6.0 のソース一式＋docs＋store 素材）に
  タグ **`v1.6.0`** を付与。リモートは未設定（ローカル管理のみ）

## R-09（中）：署名鍵の記録整備

- docs/SIGNING_KEY.md を新設：鍵の所在（`.local/pdf-no-kotae.jks` と
  `key.properties`）、証明書 DN と SHA-256、控えの状態を集約
- **控え自体は未実施（VM 内のみ）**。1Password 等への控えは大河の手番として
  下の残作業に明記（鍵の値・パスワードは文書に書いていない）

## R-10（中）：実機未確認項目の整理

- docs/REAL_DEVICE_CHECKS.md を新設：STABILITY_v1.5.0.md の未確認4件に、
  レビューの実機スモーク（署名フロー通し・大規模 PDF）と、v1.6.0 の変更
  （R-01 の OCR／スキャン、R-06 の実行中共有、R-05 のバックアップ対象外）の
  裏取りを加え、手順つきチェックリストとして整理した

---

## 対象外（指示どおり未実施）

- R-02 ポリシー公開 URL、R-03 実機スクリーンショット：大河の手番
- 軽4件（R-11 バージョン表示の二重管理／R-12 クラッシュ計測なし／
  R-13 ポリシーへの運営者・連絡先の明記／R-14 test/failures の掃除）：
  記録に残すのみで未着手
  （appVersionLabel は版数合わせのため '1.6.0' へ更新済み。これは R-11 の
  仕組み化とは別）

## 残る大河の手番（リリースまで）

1. **プライバシーポリシーの公開 URL** を用意し、Play Console に登録する（R-02）
2. **実機スクリーンショット 4 場面**の撮影（R-03：①署名して返す ②本棚の続き
   ③スキャン→文字化 ④ページ操作）
3. **実機確認チェックリスト**の最優先5件（docs/REAL_DEVICE_CHECKS.md）
4. **署名鍵の控え**を 1Password 等へ（docs/SIGNING_KEY.md 参照、R-09）
5. **Play Console の申告一式**：データセーフティ（「収集なし・共有なし」で
   実態と一致済み）、コンテンツレーティング、対象年齢、開発者連絡先。
   組織アカウント化の完了状況と連動する点はレビュー文書の注記どおり

## ビルド時の出来事（記録）

- 初回の APK ビルドは、VM のメモリ逼迫で Gradle デーモンが強制終了し失敗した
  （他プロジェクトのデーモン常駐と重なったため）。自プロジェクトの残留
  プロセスを掃除して再実行し、正常に完了。以後の手順・成果物に影響なし
