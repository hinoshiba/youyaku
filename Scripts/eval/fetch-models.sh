#!/bin/bash
# 内蔵カタログの GGUF を取得し、キャッシュ済みのファイルも SHA-256 で照合する。
# 評価の設定は models.json。アプリの BuiltinCatalog.swift と URL・容量・SHA-256 を合わせる。
#
#   ./fetch-models.sh                 # models.json の全モデル
#   ./fetch-models.sh --ci-only       # "ci": true のモデルだけ
#   ./fetch-models.sh --only gemma    # 名前に "gemma" を含むモデルだけ
#   ./fetch-models.sh --dir /path     # 保存先(既定 ~/.cache/youyaku-eval/models)
#   ./fetch-models.sh --ci-only --list   # ダウンロードせずに CI 対象名を JSON で表示
set -euo pipefail
cd "$(dirname "$0")"
exec python3 -B fetch_models.py "$@"
