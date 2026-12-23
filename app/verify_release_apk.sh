#!/bin/bash
# リリースAPKの「端末から出さない」＋「ML Kit が壊れていない」検証。
#
# v1.6.0 の教訓（docs/FIX_v1.6.1.md）：transport-backend-cct をモジュール
# ごと除外したところ、ML Kit のロガーが参照する CCTDestination まで消えて
# スキャン起動時に NoClassDefFoundError でクラッシュした。逆に、送信
# バックエンドの登録（マニフェストの backend: メタデータ）や INTERNET
# 権限が紛れ込むと「端末から出さない」が崩れる。両方向を実測で守る。
#
# 使い方: verify_release_apk.sh <apkファイル>
# 終了コード: 0=合格, 1=不合格（理由を標準出力に表示）
set -u
APK="${1:?使い方: verify_release_apk.sh <apkファイル>}"
[ -f "$APK" ] || { echo "NG: APKが見つかりません: $APK"; exit 1; }
# 途中で作業フォルダを移るため、相対パスは先に絶対パスへ直す
APK="$(cd "$(dirname "$APK")" && pwd)/$(basename "$APK")"

SDK="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/workspace/tools/android-sdk}}"
BT="$(ls -d "$SDK"/build-tools/*/ 2>/dev/null | sort -V | tail -1)"
AAPT="${BT}aapt"
DEXDUMP="${BT}dexdump"
[ -x "$AAPT" ] || { echo "NG: aapt が見つかりません ($SDK)"; exit 1; }

fail=0
check() { # $1=結果(0/1) $2=ラベル
  if [ "$1" -eq 0 ]; then echo "OK: $2"; else echo "NG: $2"; fail=1; fi
}

# 1) 通信権限が無いこと（アプリプロセスが OS レベルで通信できない担保）
PERMS="$("$AAPT" dump permissions "$APK" 2>/dev/null)"
echo "$PERMS" | grep -q "android.permission.INTERNET" && r=1 || r=0
check $r "INTERNET 権限が無い"
echo "$PERMS" | grep -q "android.permission.ACCESS_NETWORK_STATE" && r=1 || r=0
check $r "ACCESS_NETWORK_STATE 権限が無い"

# 2) 送信バックエンドがマニフェストに登録されていないこと
#    （backend: メタデータが無い → transport-runtime はイベントを保存前に破棄）
XTREE="$("$AAPT" dump xmltree "$APK" AndroidManifest.xml 2>/dev/null)"
echo "$XTREE" | grep -q 'backend:' && r=1 || r=0
check $r "送信バックエンドの登録（backend: メタデータ）が無い"

# 3) ML Kit のロガーが参照する CCTDestination が dex に「定義」されていること
#    （v1.6.0 では参照だけが残り定義が消え、スキャン起動時にクラッシュした）
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
(cd "$TMPD" && unzip -o -q "$APK" "classes*.dex")
defined() { # $1=クラス（スラッシュ区切り） 戻り値 0=dex に定義がある
  for dex in "$TMPD"/classes*.dex; do
    if [ -x "$DEXDUMP" ]; then
      [ "$("$DEXDUMP" "$dex" 2>/dev/null | grep -c "Class descriptor  : 'L$1;'")" -gt 0 ] && return 0
    else
      [ "$(strings "$dex" | grep -c "^L$1;$")" -gt 0 ] && return 0
    fi
  done
  return 1
}
defined 'com/google/android/datatransport/cct/CCTDestination'
check $? "CCTDestination クラスが dex に定義されている（ML Kit ロガーの前提）"

# 4) 日本語の文字化（OCR）の部品が入っていること
#    （v1.7.0 まで入っておらず、文字化を始めるとアプリごと落ちた）
defined 'com/google/mlkit/vision/text/japanese/JapaneseTextRecognizerOptions$Builder'
check $? "日本語OCRのクラスが dex に定義されている"

if [ $fail -eq 0 ]; then
  echo "合格: $APK"
else
  echo "不合格: $APK"
fi
exit $fail
