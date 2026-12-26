#!/bin/zsh
# ビルドに必要な公式ビルド済みバイナリ(llama.cpp / Sparkle)を取得する。
# `--ios`、`--llama-only`、手動評価 CI 専用の `--eval-ci` では Sparkle を取得しない。
# 再取得可能なバイナリのため git にはコミットせず、このスクリプトで取り寄せる。
#
# いずれも「リリースタグ + SHA-256」でピン留めする。GitHub のリリース資産は権限者が後から
# 差し替え可能なため、タグ固定だけでは同一性を担保できない。真正性は SHA-256 照合で担保する。
# 更新する場合は URL(タグ)・SHA-256・バージョンファイルの3点セットを揃えること(docs/RELEASE.md 参照)。
set -e
cd "$(dirname "$0")/.."

MODE="${1:-all}"
if [ "$MODE" != "all" ] && [ "$MODE" != "--ios" ] && [ "$MODE" != "--llama-only" ] && [ "$MODE" != "--eval-ci" ]; then
    echo "使い方: $0 [--ios | --llama-only | --eval-ci]" >&2
    exit 2
fi

# llama.cpp(推論エンジン)。更新時は Sources/Youyaku/LLM/LlamaEngine.swift が使う API との整合を確認する。
LLAMA_VERSION="b9859"
LLAMA_SHA256="1fcf5b1ba2fd0890c5bbbc5932e1d1893f495e3de3a13331d05384f3c6e25620"
LLAMA_EVAL_SHA256="d7fc044680ce8668c293ba880234bf316ba846822c08f1871a347bb65954642e"

# Sparkle(直販版の自動更新)。SPM 用の zip には Sparkle.xcframework と、
# リリース時に使う署名/appcast 生成ツール(bin/)の両方が入っている。
SPARKLE_VERSION="2.11.1"
SPARKLE_SHA256="a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628"

DL_DIR="$(mktemp -d -t youyaku-vendor)"
trap 'rm -rf "$DL_DIR"' EXIT

# 資産をダウンロードして SHA-256 を照合する。ZIP の整合性は一時ディレクトリへの展開時に検査。
#   fetch_asset <URL> <期待するSHA-256> <出力パス>
fetch_asset() {
    local url="$1" expected="$2" out="$3"
    curl -fL --proto '=https' --proto-redir '=https' --retry 3 -o "$out" "$url"

    # SHA-256 照合(ダウンロード物がピン留めした資産と一致するか検証する)
    local actual
    actual="$(shasum -a 256 "$out" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
        echo "!! SHA-256 が一致しません。改竄または上流のリリース資産差し替えの可能性があります。" >&2
        echo "   対象  : $url" >&2
        echo "   期待値: $expected" >&2
        echo "   実測値: $actual" >&2
        exit 1
    fi
}

# ---- llama.cpp ----
FRAMEWORK="Vendor/build-apple/llama.xcframework"
VERSION_FILE="Vendor/build-apple/.llama-version"

# 同じピンでもキャッシュの一部だけ欠落していれば再取得する。
valid_llama() {
    local xc="$1" slice
    [[ -s "$xc/Info.plist" ]] || return 1
    for slice in macos-arm64_x86_64 ios-arm64 ios-arm64_x86_64-simulator; do
        [[ -s "$xc/$slice/llama.framework/Headers/llama.h" && -s "$xc/$slice/llama.framework/llama" ]] || return 1
    done
}

LLAMA_ASSET="llama-${LLAMA_VERSION}-xcframework.zip"
LLAMA_URL="https://github.com/ggml-org/llama.cpp/releases/download/${LLAMA_VERSION}/${LLAMA_ASSET}"

valid_eval_cache() {
    [[ "$(shasum -a 256 < "$1" | awk '{print $1}')" == "$LLAMA_EVAL_SHA256" ]]
}

# 手動評価 CI のクリーンなチェックアウト専用。通常ビルドの取得済みファイルは上書きしない。
fetch_eval_llama() {
    local cache="Vendor/llama-eval.zip" copy="$DL_DIR/eval.zip" extract="$DL_DIR/llama" rebuilt=0
    if [[ -L Vendor || -e Vendor/build-apple || -L Vendor/build-apple || -L "$cache" \
          || ( -e "$cache" && ! -f "$cache" ) ]]; then
        echo "!! --eval-ci には新しいチェックアウトが必要です。" >&2
        exit 1
    fi
    mkdir -p Vendor
    if [[ -f "$cache" ]] && cp "$cache" "$copy" && valid_eval_cache "$copy"; then
        echo "==> 評価用のキャッシュを照合しました"
    else
        echo "==> 公式の配布物を照合し、評価用のキャッシュを作成します"
        fetch_asset "$LLAMA_URL" "$LLAMA_SHA256" "$DL_DIR/$LLAMA_ASSET"
        # 復元されたファイルが読み取り専用でも、新しい ZIP は別の場所に作成できる。
        copy="$DL_DIR/rebuilt.zip"
        rebuilt=1
        python3 -B Scripts/llama_eval_cache.py "$DL_DIR/$LLAMA_ASSET" --output "$copy"
        if ! valid_eval_cache "$copy"; then
            echo "!! 評価用 SHA-256 が一致しません。" >&2
            exit 1
        fi
    fi

    unzip -q "$copy" -d "$extract"
    local mac="$extract/build-apple/llama.xcframework/macos-arm64_x86_64/llama.framework"
    if [[ ! -s "$extract/build-apple/llama.xcframework/Info.plist" \
          || ! -s "$mac/Headers/llama.h" || ! -s "$mac/llama" ]]; then
        echo "!! macOS 用フレームワークが不完全です。" >&2
        exit 1
    fi
    if (( rebuilt )); then
        mv -f "$copy" "$cache"
    fi
    mv "$extract/build-apple" Vendor/build-apple
}

fetch_llama() {
    local pin="${LLAMA_VERSION} ${LLAMA_SHA256}"
    if valid_llama "$FRAMEWORK" && [ -f "$VERSION_FILE" ] \
        && [ "$(cat "$VERSION_FILE")" = "$pin" ]; then
        echo "==> llama.xcframework は取得済み (${LLAMA_VERSION})"
        return 0
    fi

    echo "==> llama.xcframework (${LLAMA_VERSION}) をダウンロード"
    mkdir -p Vendor
    fetch_asset "$LLAMA_URL" "$LLAMA_SHA256" "$DL_DIR/$LLAMA_ASSET"

    echo "==> 展開"
    local extract="$DL_DIR/llama"
    unzip -q -o "$DL_DIR/$LLAMA_ASSET" -d "$extract"
    if ! valid_llama "$extract/build-apple/llama.xcframework"; then
        echo "!! 展開後に必要な構成が揃っていません: $FRAMEWORK" >&2
        exit 1
    fi

    mkdir -p Vendor/build-apple
    rm -rf "$FRAMEWORK"
    mv "$extract/build-apple/llama.xcframework" "$FRAMEWORK"
    printf '%s\n' "$pin" > "$VERSION_FILE"
    echo "==> 完了: $FRAMEWORK"
}

# ---- Sparkle ----
#   Vendor/Sparkle.xcframework … アプリに埋め込むフレームワーク(Package.swift の binaryTarget)
#   Vendor/sparkle-bin/        … generate_keys / sign_update(鍵生成と appcast の EdDSA 署名に使う)
SPARKLE_FRAMEWORK="Vendor/Sparkle.xcframework"
SPARKLE_VERSION_FILE="Vendor/.sparkle-version"

valid_sparkle() {
    local xc="$1" version="$1/macos-arm64_x86_64/Sparkle.framework/Versions/B"
    [[ -s "$xc/Info.plist" && -s "$version/Sparkle" && -x "$version/Autoupdate" &&
       -x "$version/Updater.app/Contents/MacOS/Updater" && -x "$2/sign_update" && -s "$3" ]]
}

fetch_sparkle() {
    local pin="${SPARKLE_VERSION} ${SPARKLE_SHA256}"
    if valid_sparkle "$SPARKLE_FRAMEWORK" Vendor/sparkle-bin Vendor/sparkle-LICENSE \
        && [ -f "$SPARKLE_VERSION_FILE" ] \
        && [ "$(cat "$SPARKLE_VERSION_FILE")" = "$pin" ]; then
        echo "==> Sparkle.xcframework は取得済み (${SPARKLE_VERSION})"
        return 0
    fi

    local asset="Sparkle-for-Swift-Package-Manager.zip"
    local url="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/${asset}"

    echo "==> Sparkle (${SPARKLE_VERSION}) をダウンロード"
    mkdir -p Vendor
    fetch_asset "$url" "$SPARKLE_SHA256" "$DL_DIR/$asset"

    echo "==> 展開"
    local extract="$DL_DIR/sparkle"
    rm -rf "$extract"
    unzip -q -o "$DL_DIR/$asset" -d "$extract"
    if ! valid_sparkle "$extract/Sparkle.xcframework" "$extract/bin" "$extract/LICENSE"; then
        echo "!! 展開後に想定した構造が見つかりません: $extract" >&2
        exit 1
    fi

    rm -rf "$SPARKLE_FRAMEWORK" Vendor/sparkle-bin Vendor/sparkle-LICENSE
    mv "$extract/Sparkle.xcframework" "$SPARKLE_FRAMEWORK"
    mv "$extract/bin" Vendor/sparkle-bin
    # 帰属表示の原本。THIRD_PARTY_LICENSES.txt の記載を更新するときに突き合わせる
    mv "$extract/LICENSE" Vendor/sparkle-LICENSE

    printf '%s\n' "$pin" > "$SPARKLE_VERSION_FILE"
    echo "==> 完了: $SPARKLE_FRAMEWORK"
}

if [ "$MODE" = "--eval-ci" ]; then
    fetch_eval_llama
    exit 0
fi

fetch_llama
if [ "$MODE" = "all" ]; then
    fetch_sparkle
fi
