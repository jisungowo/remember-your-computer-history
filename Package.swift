// swift-tools-version:6.0
// 本地历史记录器。无第三方依赖。测试以可执行检查目标运行（本机工具链无 XCTest/Testing）。
import PackageDescription

let package = Package(
    name: "MacHistory",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RecorderStore", targets: ["RecorderStore"]),
        .library(name: "RecorderCapture", targets: ["RecorderCapture"]),
    ],
    targets: [
        .target(name: "RecorderStore"),
        .target(name: "RecorderCapture", dependencies: ["RecorderStore"]),
        .executableTarget(name: "recorder-store-checks", dependencies: ["RecorderStore"],
                          path: "Tests/RecorderStoreChecks"),
        .executableTarget(name: "recorder-capture-checks", dependencies: ["RecorderCapture", "RecorderStore"],
                          path: "Tests/RecorderCaptureChecks"),
        // 从隐藏窗口采集，写成文件，再读回来核对。
        .executableTarget(name: "recorder-e2e", dependencies: ["RecorderCapture", "RecorderStore"],
                          path: "Tests/RecorderE2E"),
        .executableTarget(name: "MacHistory", dependencies: ["RecorderStore", "RecorderCapture"],
                          path: "App/Sources"),
    ],
    swiftLanguageModes: [.v5]
)
