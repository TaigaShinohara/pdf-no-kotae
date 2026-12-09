#!/bin/bash
# PDFのこたえ ビルド入口（依存はローカルミラー経由・Gradleはプロジェクト専用ホーム）
# 使い方：
#   build.sh [--split-per-abi]   リリースAPK（従来どおり）
#   build.sh --aab               Play 提出用 AAB を作り、store/app-release.aab へ配置する（R-04）
set -e
cd "$(dirname "$0")"
source .local-build/env.sh
if [ "$1" = "--aab" ]; then
  shift
  flutter build appbundle --release "$@"
  cp build/app/outputs/bundle/release/app-release.aab ../store/app-release.aab
  echo "AAB を store/app-release.aab へ配置しました"
  exit 0
fi
exec flutter build apk --release "$@"
