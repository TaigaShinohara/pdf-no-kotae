# 署名鍵の記録（R-09 整備、2026-12-09）

リリースの署名鍵について、所在と状態をここに集約する。
**鍵そのものとパスワードはこの文書には書かない**（値の記録は事故のもと）。

## 鍵の所在（現状）

| 項目 | 内容 |
|---|---|
| キーストア | `~/workspace/pdf-reader/.local/pdf-no-kotae.jks`（2,660 バイト） |
| 鍵パラメータ | `~/workspace/pdf-reader/.local/key.properties`（エイリアス名とパスワードを平文で併置） |
| 証明書 DN | CN=PDF no Kotae, O=DOBU LAB, C=JP |
| 証明書 SHA-256 | f4f667c61e02b0526743a555a17de805eee3bafaf6e05f50ec5ce7494782e3b2 |
| 使われ方 | debug／release 両方の署名に使用（android/app/build.gradle.kts の signingConfigs.pdfNoKotae）。既定デバッグ鍵は使わない |
| git | `.local/` は .gitignore で除外済み（鍵はリポジトリに入らない） |

## 控えの状態

- **控えはこの VM の中にしかない（未実施）**。VM が失われると鍵も失われる。
- Google Play では、この鍵がアップロード鍵になる。**鍵を失うとアプリを更新できなくなる**（Play の鍵リセットは審査付きの手続きが必要で、時間もかかる）。

## 大河の手番（残作業）

1. `pdf-no-kotae.jks` と `key.properties` の2ファイルを、1Password 等の VM 外の保管庫へ控える
2. Play 提出時に Play App Signing へ登録する（提出フロー内）

控えが済んだら、この文書の「控えの状態」を更新すること。
