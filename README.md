# PixPin

macOS 定格截图与本地划词。ScreenCaptureKit 内存抓帧，PP-OCRv4（ONNX Runtime）本地识别，
透明覆盖层上直接拖选、双击、复制。

> 当前状态：**scaffold 已完成**。工程骨架、共享类型契约、Clipper2 与 ONNX Runtime 的接入都已就位；
> capture / ocr / overlay 的业务逻辑待填。

## 快速开始

```bash
swift build                       # 不需要任何下载脚本，干净 clone 即可编译
swift test                        # 16 个占位用例
Scripts/fetch_onnxruntime.sh      # 下载 libonnxruntime.dylib 到 Vendor/（约 175MB）
Scripts/package_app.sh release    # 组装 .build/PixPin.app（含 ad-hoc 签名）
open .build/PixPin.app
```

首次运行要到「系统设置 → 隐私与安全性 → 屏幕录制」里勾选 PixPin。
裸 `swift run` 弹不出这个授权对话框，因为 `NSScreenCaptureUsageDescription` 必须在 bundle 里。

## 目录

| 路径 | 内容 |
| --- | --- |
| `Sources/PixPin/Core/` | **共享类型契约**：`Quad` / `CharBox` / `TextLine` / `TextParagraph` / `OCRResult` / `DetectionConfig` |
| `Sources/PixPin/Capture/` | `CoordinateMapper`（朴素实现，待 capture agent 完善） |
| `Sources/PixPin/Scheduler/` | `OCRScheduler`（actor，generation 丢弃过期结果） |
| `Sources/PixPin/OCR/` | `OCREngine` 协议、`StubOCREngine`、`ORTRuntime`（ONNX Runtime 薄封装） |
| `Sources/PixPin/Overlay/` | `OverlayPresenting` 协议，实现待补 |
| `Sources/PixPin/Polygon/` | `PolygonOffset`，Clipper2 的 Swift 外壳 |
| `Sources/CClipper2/` | vendored Clipper2 2.0.1（BSL-1.0）+ 导出 C 接口的 `pixpin_offset_polygon` |
| `Sources/COnnxRuntime/` | vendored ONNX Runtime 1.32.0 C API 头文件（MIT），**不链接 dylib** |
| `App/Info.plist` | `NSScreenCaptureUsageDescription`、`LSUIElement`、bundle id `com.pixpin.ocr` |
| `Vendor/` `Models/` | 下载产物，不进 git |

## 两个外部依赖怎么接的

**Clipper2** 的源码 vendored 在 `Sources/CClipper2/`，编成 SwiftPM 的 C++ target，
对 Swift 只暴露 `include/pixpin_clipper.h` 这一个纯 C 头文件。C++ 异常不会穿过 C 边界。

**ONNX Runtime** 的 dylib **在运行时 `dlopen`**，不参与链接——只有 C API 头文件进了 git。
好处是没下载 dylib 也能 `swift build` / `swift test`，缺库时抛一个带搜索路径的
`ORTError.runtimeUnavailable` 而不是启动即崩。搜索顺序：

1. `PIXPIN_ORT_DYLIB` 环境变量
2. `.app` 的 `Contents/Frameworks/libonnxruntime.dylib`
3. 可执行文件向上六级目录里的 `Vendor/onnxruntime/lib/`
4. dyld 默认搜索 + Homebrew / `/usr/local/lib`

## 许可证

- Clipper2 — Boost Software License 1.0，见 `Sources/CClipper2/LICENSE-Clipper2.txt`
- ONNX Runtime 头文件 — MIT，见 `Sources/COnnxRuntime/LICENSE-onnxruntime.txt`
