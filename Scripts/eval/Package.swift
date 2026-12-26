// swift-tools-version:5.10
import PackageDescription

// Youyaku プロンプト評価ハーネス。
// Sources/eval/ には出荷ソース(Refiner / LlamaEngine / Sanitizer)への
// リポジトリ相対 symlink が置いてあり、それを直接コンパイルする。
// つまりここで測る挙動はアプリの挙動そのもの。

// 依存グラフを調べる Linux では、ビルド前に取得する Apple 専用バイナリは使わない。
// 通常の SwiftPM パッケージはホストを問わず package に宣言する。
#if os(macOS)
let localFrameworks: [Target] = [
    .binaryTarget(
        name: "llama",
        path: "../../Vendor/build-apple/llama.xcframework"
    ),
]
#else
let localFrameworks: [Target] = []
#endif

let package = Package(
    name: "youyaku-eval",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "eval",
            dependencies: localFrameworks.map { .byName(name: $0.name) },
            path: "Sources/eval"
        )
    ] + localFrameworks
)
