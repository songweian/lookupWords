// swift-tools-version: 6.0
//
// PixPin — macOS 定格截图与本地划词。
//
// 三个 target：
//   CClipper2  vendored 的 Clipper2（BSL-1.0），导出 C 接口的多边形偏移
//   COnnxRuntime  只有 ONNX Runtime 的 C API 头文件，不链接 dylib（运行时 dlopen）
//   PixPin     AppKit 可执行文件
//
// 构建前**不需要**跑任何下载脚本：`swift build` 在干净 clone 上就能过。
// 要真的做推理再跑 Scripts/fetch_onnxruntime.sh 把 dylib 放进 Vendor/onnxruntime。
//

import PackageDescription

let package = Package(
    name: "PixPin",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "PixPin", targets: ["PixPin"])
    ],
    targets: [
        // MARK: C++ — Clipper2 多边形偏移
        .target(
            name: "CClipper2",
            path: "Sources/CClipper2",
            exclude: [
                "LICENSE-Clipper2.txt"
            ],
            sources: [
                "clipper.engine.cpp",
                "clipper.offset.cpp",
                "clipper.rectclip.cpp",
                "clipper.triangulation.cpp",
                "pixpin_clipper.cpp"
            ],
            publicHeadersPath: "include",
            cxxSettings: [
                // 让 vendored 源码里的 #include "clipper2/clipper.h" 解析到
                // Sources/CClipper2/clipper2/。这些头是实现细节，不进 publicHeadersPath，
                // 否则 Swift 侧会尝试导入 C++ 头而失败。
                .headerSearchPath(".")
            ]
        ),

        // MARK: C — ONNX Runtime C API 头文件（纯声明，无链接）
        .target(
            name: "COnnxRuntime",
            path: "Sources/COnnxRuntime",
            exclude: [
                "LICENSE-onnxruntime.txt"
            ],
            sources: [
                "pixpin_onnxruntime.c"
            ],
            publicHeadersPath: "include"
        ),

        // MARK: Swift — AppKit 可执行文件
        .executableTarget(
            name: "PixPin",
            dependencies: [
                "CClipper2",
                "COnnxRuntime"
            ],
            path: "Sources/PixPin",
            linkerSettings: [
                // .app 里 libonnxruntime.dylib 躺在 Contents/Frameworks/。
                // 虽然当前走 dlopen 不严格需要 rpath，但留着它，
                // 以后若改成直接链接或 dylib 自身有依赖时不用再动 Package.swift。
                // （SwiftPM 自己已经加了 @loader_path/../Frameworks，别重复加。）
                .unsafeFlags([
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"
                ])
            ]
        ),

        // MARK: 测试
        .testTarget(
            name: "PixPinTests",
            dependencies: ["PixPin"],
            path: "Tests/PixPinTests"
        )
    ],
    cxxLanguageStandard: .cxx17
)
