// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SendWord",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "SendWord", targets: ["SendWord"]),
    ],
    dependencies: [
        // 检查和安装更新。
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
        // DSH 会话的 Zstandard 压缩帧，随程序编译，无需运行外部命令。
        .package(url: "https://github.com/facebook/zstd.git", from: "1.6.0"),
    ],
    targets: [
        // 不含界面的核心逻辑：读通知数据库、解析记录、匹配规则、发送 WebHook。
        .target(
            name: "RelayCore",
            dependencies: [.product(name: "libzstd", package: "zstd")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // 菜单栏 App 和设置窗口。
        .executableTarget(
            name: "SendWord",
            dependencies: [
                "RelayCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ]
        ),
        .testTarget(
            name: "RelayCoreTests",
            dependencies: ["RelayCore", .product(name: "libzstd", package: "zstd")]
        ),
        .testTarget(
            name: "SendWordTests",
            dependencies: ["SendWord"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
