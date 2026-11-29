// swift-tools-version: 6.0

import PackageDescription
import Foundation

let temariLibraries = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent(".build/temari").path

let package = Package(
    name: "LXMusicIOSNative",
    // 系统 chrome（sheet 关闭键、菜单系统项等）随此声明走简体中文。
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v15),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "LXMusicIOSNative",
            targets: ["LXMusicIOSNative"]
        ),
    ],
    targets: [
        .target(
            name: "LXTemari",
            path: "Sources/LXTemari",
            linkerSettings: [
                .linkedLibrary("temari"),
                .unsafeFlags(["-L\(temariLibraries)/ios"], .when(platforms: [.iOS])),
                .unsafeFlags(["-L\(temariLibraries)/host"], .when(platforms: [.macOS, .linux])),
            ]
        ),
        // UserApi 脚本引擎（ObjC++/JavaScriptCore，T16 自 RN 包装剥离迁入）。
        // SwiftPM 不支持 Swift/C 混编 target，引擎独立成 target；__APPLE__ 守卫使其
        // 在 Linux host（swift test）上编译为空翻译单元。LXUserApiZlib.c 为纯 C，
        // Linux host 单测与 Apple 引擎共用同一 zlib 计算核心（T1 BR-007 超集）。
        .target(
            name: "LXUserApiEngine",
            path: "Sources/LXUserApiEngine",
            linkerSettings: [
                // LXUserApiEngine（ObjC++/JSC）所需系统框架；仅 Apple 平台
                //（Linux host swift test 的链接不接受 -framework）。
                .linkedFramework("JavaScriptCore", .when(platforms: [.iOS, .macOS])),
                .linkedFramework("Security", .when(platforms: [.iOS, .macOS])),
                // 系统 zlib（LXUserApiZlib.c）：iOS 系统库 libz / Linux zlib1g。
                .linkedLibrary("z"),
            ]
        ),
        .target(
            name: "LXMusicIOSNative",
            dependencies: ["LXUserApiEngine", "LXTemari"],
            path: "Sources/LXMusicIOSNative",
            resources: [
                // userapi 三资源（T4 逐字节副本）随 App bundle 分发（T16）。
                .process("Resources/userapi"),
            ]
        ),
        .testTarget(
            name: "LXMusicIOSNativeTests",
            dependencies: ["LXMusicIOSNative", "LXUserApiEngine", "LXTemari"],
            path: "Tests/LXMusicIOSNativeTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
