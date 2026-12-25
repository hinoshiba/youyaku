# Youyaku for iPhone / iPad

macOS 版 Youyaku の iOS 版。音声を話すとローカルLLMが整った指示文に変換します。モデルはアプリ内のカタログからダウンロードできます。

macOS 版との違いは「出力方法」です。iOS はサンドボックスの制約で他アプリへの自動貼り付けができないため、**アプリを開く → 話す → 整形 → コピー / 共有** という流れになります。

履歴には整形に使ったモードとモデル名が残ります。整形が失敗して原文をコピーした場合や、結果の表示後に別のモデルを選んだ場合も、コピー操作では整形結果やモデル名を書き換えません。

## macOS 版とのコード共有

プラットフォーム非依存のコア(設定・履歴・LLMエンジン・整形ロジック・モデル管理・音声認識・波形・ローカライズ)は macOS 版の `../Sources/Youyaku/` のファイルをそのまま共有し、`#if os(iOS)` で差分だけを吸収しています。UI とアプリ状態(`ios/Youyaku/`)は iOS 向けに書き下ろしています。

## セットアップ(初回のみ・要管理者パスワード)

Xcode のライセンス同意とツールチェーン選択が必要です:

```bash
sudo xcodebuild -license accept
sudo xcode-select -s /Applications/Xcode.app
```

## ビルド

```bash
cd ios
./build.sh "iPhone 16"          # シミュレータ向けにビルド
./build.sh "iPhone 16" run      # ビルド後にシミュレータで起動
```

`project.yml` がプロジェクト設定の正本です。ローカルXcodeでそのまま開けるよう、生成した `Youyaku.xcodeproj` もリポジトリに含めます。`project.yml` を変更したら `xcodegen generate` を実行し、両方を同じ変更に含めてください。`build.sh` はローカルビルド前にプロジェクトを再生成します。

Xcode で開く場合:

```bash
./Scripts/fetch-vendor.sh --ios
cd ios && xcodegen generate && open Youyaku.xcodeproj
```

## アプリ切り替え時のプライバシー確認

アプリから直接スイッチャーを開く操作中も、音声入力の結果や履歴などを「Youyaku」の表示で覆います。画面がアクティブになると元の表示に戻ります。

1. 個人情報を含まない見本の結果を開き、画面下からスワイプして途中で指を止めます。アプリを切り替えずに戻る場合と、スイッチャーを開いてから戻る場合の両方で確認します。
2. 履歴タブで見本の文章の一部を検索します。直接スイッチャーを開いた場合にも、ホーム画面に戻ってから開いた場合にも、文章や検索語がプレビューに表示されないことを確認します。
3. 復帰後も検索語と検索結果が残り、操作できることを確認します。共有シートを開いた状態でも繰り返し、共有をキャンセルします。iPadでは縦向きと横向きで試します。
4. モデル未選択で前提文のない初期状態では、権限確認など一時的な中断時に音声入力の案内が見えることを確認します。この画面もホームに戻ると覆われます。前提文を設定した場合は、切り替え中に前提名が見えないことも確認します。

この処理は通常のスクリーンショットや画面収録、共有先のアプリでの表示を制限しません。

## App Storeへの提出

リリース担当者のMacでXcodeの **Product > Archive** を実行し、Organizerから検証・提出します。
依存取得、version/buildの確認、既存署名identityの選択は[App Store提出手順](../docs/RELEASE-iOS.md)を参照してください。
PRでは署名なしのビルドを使い、Apple Accountやメンテナのcredentialは不要です。

## 必要環境

- iOS 17 以降(iPhone / iPad)
- Xcode 16 以降
- メモリに注意: 4B モデル(約2.5GB)は多くの iPhone で強制終了され得ます。カタログでは端末RAMに対して大きすぎるモデル(RAMの45%超)はダウンロード不可、ややきついモデル(RAMの30〜45%)には不安定警告を表示します。iPhone は Qwen3 0.6B / 1.7B、メモリの大きい iPad Pro なら 4B も、が目安です。

## 構成

```
ios/
├── project.yml            # xcodegen のプロジェクト定義(真の設定)
├── build.sh               # 生成 → ビルド → 任意で起動
└── Youyaku/
    ├── YouyakuApp.swift        # @main / TabView(音声入力・モデル・履歴・設定)
    ├── AppModel.swift      # セッション状態機械(録音→整形→結果、iOS向け)
    ├── Info.plist          # マイク / 音声認識の使用目的
    ├── Views/              # DictateView / ModelsView / HistoryView / SettingsView
    └── Support/            # 権限・クリップボード・共有シート・触覚
```
