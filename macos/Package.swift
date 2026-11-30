// swift-tools-version: 5.9
// PiMac macOS 原生端（SwiftUI，纯 SPM，不依赖 .xcodeproj）
//
// 结构：
//   PiMacKit   —— Bridge 协议模型 + BridgeClient + 领域层（SessionStore / PermissionCenter / WorkspaceStore）
//   PiMacApp   —— SwiftUI 可执行 target
//   PiMacSmoke —— 无头冒烟工具（CI / 终端里验证 BridgeClient 全链路）
//   PiMacKitTests —— 纯逻辑单测（增量 seq 去重、Markdown 降级、工具摘要）

import PackageDescription

let package = Package(
    name: "PiMac",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PiMacKit", targets: ["PiMacKit"]),
        .executable(name: "PiMacApp", targets: ["PiMacApp"]),
        .executable(name: "PiMacSmoke", targets: ["PiMacSmoke"]),
    ],
    targets: [
        .target(name: "PiMacKit", path: "Sources/PiMacKit"),
        .executableTarget(name: "PiMacApp", dependencies: ["PiMacKit"], path: "Sources/PiMacApp"),
        .executableTarget(name: "PiMacSmoke", dependencies: ["PiMacKit"], path: "Sources/PiMacSmoke"),
        .testTarget(name: "PiMacKitTests", dependencies: ["PiMacKit"], path: "Tests/PiMacKitTests"),
    ]
)
