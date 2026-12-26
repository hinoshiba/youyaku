// swift-tools-version:5.10
import PackageDescription

// 依存グラフを調べる Linux では、ビルド前に取得する Apple 専用バイナリは使わない。
// 通常の SwiftPM パッケージはホストを問わず package に宣言する。
#if os(macOS)
let localFrameworks: [Target] = [
    // llama.cpp 公式リリースの xcframework
    .binaryTarget(
        name: "llama",
        path: "Vendor/build-apple/llama.xcframework"
    ),
    // Sparkle 公式リリースの xcframework。直販版の自動更新に使う
    .binaryTarget(
        name: "Sparkle",
        path: "Vendor/Sparkle.xcframework"
    ),
]
#else
let localFrameworks: [Target] = []
#endif

let package = Package(
    name: "Youyaku",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Youyaku",
            dependencies: localFrameworks.map { .byName(name: $0.name) },
            path: "Sources/Youyaku"
        )
    ] + localFrameworks
)
