# PixPin

macOS 定格截图与本地划词。松开鼠标后画面定格，边框和工具栏立刻出现，文字热区异步贴上。直接拖拽、双击、`⌘C` / `⇧C` 复制，不弹独立结果窗。抓到的画面只留在内存里。

只做 macOS 14+。文字链路是 Apache-2.0 的 **PP-OCRv4 mobile**（`det` + `cls` + `rec` + 字典），用 ONNX Runtime 在本机推理。系统 Vision 引擎是 `OCREngine` 的第二个实现，默认不启用。不从 PixPin 安装包抽取任何权重。

## 为什么是 Swift / AppKit

覆盖层要和屏幕像素对齐，光标要在文字上变成 I-beam，还要申请屏幕录制权限。这些都落在 AppKit 上：

- **不用 Tauri。** 透明窗口里的可点热区要穿过 WebView，I-beam 和命中测试对不齐物理像素。
- **不用 Python。** ScreenCaptureKit 和光标状态机都得再包一层，松开鼠标那一帧先画出边框这件事会多一跳。

## 目录

```
Package.swift                 SwiftPM：AppKit 可执行文件
App/Info.plist                屏幕录制用途说明、LSUIElement、bundle id com.pixpin.ocr
Scripts/package_app.sh        打成带签名的 .app（Xcode Run 也会调用）
Scripts/reset_screen_capture.sh  开发用：清 TCC 里 com.pixpin.ocr 的屏幕录制记录
Scripts/download_models.sh    下载 PP-OCRv4 权重到 Models/（校验 SHA256）
Scripts/fetch_onnxruntime.sh  下载 libonnxruntime.dylib 到 Vendor/
Sources/CClipper2/            vendored Clipper2 2.0.1（BSL-1.0），导出 offsetPolygon
Sources/COnnxRuntime/         ONNX Runtime 1.32.0 的 C API 头文件（MIT），不链接 dylib
Sources/PixPin/
  main.swift
  App/AppDelegate.swift       菜单栏、⇧⌘A、抓帧后的调度
  App/GlobalHotKey.swift      Carbon 全局热键
  Capture/ScreenGrabber.swift ScreenCaptureKit 内存抓帧
  Capture/SelectionCrop.swift 选区像素裁剪 + 四周留白
  Capture/CoordinateMapper.swift
                              逻辑点（左下原点）⇄ 物理像素（左上原点）
  Core/Models.swift           Quad / CharBox / TextLine / OCRResult
  Core/DetectionConfig.swift  全部可调参数
  Scheduler/OCRScheduler.swift
                              actor：串行推理，generation 丢弃过期结果
  OCR/OCREngine.swift         识别协议。CharBox.quad 是选区局部物理像素
  OCR/PPOCREngine.swift       PP-OCRv4：检测、方向、小字放大、CTC
  OCR/DBPostprocess.swift     概率图阈值 + Vatti 膨胀
  OCR/CTCDecoder.swift        贪心 CTC、空格恢复、尖峰摊成热区
  OCR/LayoutAnalyzer.swift    行聚类与段落
  OCR/ImageOps.swift          透视裁正、Lanczos、归一化
  OCR/VisionEngine.swift      备用引擎，默认不启用
  OCR/ORTRuntime.swift        dlopen ONNX Runtime
  OCR/ModelBundle.swift       定位四个模型文件
  OCR/Geometry2D.swift
  Overlay/OverlayController.swift
  Overlay/OverlayWindow.swift 每块屏幕一个全屏透明窗
  Overlay/OverlayView.swift   选区、热区、键盘
  Overlay/OverlayToolbarView.swift
  Overlay/TextLayout.swift    热区换算、命中、划选、复制拼接
  Overlay/Clipboard.swift
  Overlay/OverlayPresenting.swift
  Overlay/OverlayStyle+Chrome.swift
  Polygon/PolygonOffset.swift Clipper2 的 Swift 外壳
Tests/PixPinTests/            坐标、膨胀、CTC、端到端。不申请屏幕录制
Vendor/  Models/  .build/     下载与构建产物，不进 git
```

`CharBox.quad` 是**选区局部物理像素**（已经减去留白，左上原点、Y 向下）。引擎看不到选区在屏幕上的位置。`TextLayout.init(result:mapper:selectionOrigin:)` 由调用方传入选区原点，先加回整屏像素，再换成 AppKit 逻辑点。

## 从零运行

干净 clone 可以编译、可以跑不依赖模型的测试。真识别和打包需要两个下载脚本。GitHub 的 release 和 raw 在这台网络上是 404，脚本走 HuggingFace、jsDelivr 和 PyPI，不要改成直连 GitHub。

```bash
swift build                       # 不需要下载任何东西
swift test                        # 不需要屏幕录制授权；没模型时真模型用例自动跳过

Scripts/fetch_onnxruntime.sh      # libonnxruntime.dylib → Vendor/onnxruntime/（约 175MB）
Scripts/download_models.sh        # PP-OCRv4 四个文件 → Models/（约 16MB，逐个校验 SHA256）
swift test                        # 这时真模型用例也会跑

Scripts/package_app.sh release    # 也可以手动打 .build/PixPin.app
open .build/PixPin.app
```

Xcode 的 Run 和裸 `swift run` 启动的都是没有 bundle 的二进制。`NSScreenCaptureUsageDescription` 只在 `.app` 里生效，TCC 也不会给这种进程一个稳定的「PixPin」条目。`main` 发现自己不在 `PixPin.app/Contents/MacOS/PixPin` 里时，会调用 `Scripts/package_app.sh debug --binary <当前可执行文件>` 生成 `.build/PixPin.app`（bundle id `com.pixpin.ocr`，ad-hoc 签名），用 Launch Services 拉起它，然后退出裸进程。二进制和 `App/Info.plist` 没变就不会重新签名。`swift test` 和 `PixPin --vision-once` 不会转发。

菜单栏图标是 `text.viewfinder`，也可以从菜单里点「开始截图」。第一次：Run 之后到「系统设置 → 隐私与安全性 → 屏幕录制」勾选 **PixPin**，退出菜单栏里的 PixPin，再 Run 一次（授权要重启应用才生效）。刚勾选仍失败，就删掉该条目再勾一次。Xcode 若也出现在列表里，同样勾上。Xcode 控制台里裸进程会马上以退出码 0 结束，真正在跑的是 `.build/PixPin.app`。

断点调试时，调试器跟不上被拉起的 .app。先 Run 一次生成 `.build/PixPin.app`，然后在 Scheme → Run → Info 里把 Executable 改成这个 .app，并勾选 Debug executable。想临时跳过转发、直接调试裸二进制，在 Scheme 的环境变量里加 `PIXPIN_LAUNCHED_BUNDLE=1`（这样仍然没有稳定的屏幕录制身份）。

模型或 dylib 缺失时定格和工具栏照常，工具栏写明「识别不可用」。

### 开发故障排除（屏幕录制 / TCC）

Xcode 每次 Run 都会重新编译。若 `package_app.sh` **重新 ad-hoc 签名**，可执行文件的 **CDHash** 会变；系统设置里勾着的「PixPin」若绑的是**旧签名**，`CGPreflightScreenCaptureAccess` 会一直为 false，而 `SCShareableContent` 在已有拒绝记录时**不会再弹系统窗**（`kTCCServiceScreenCapture does not allow prompting`）。只删设置里的勾选往往不够，需要清掉 TCC 里整条记录。

`Scripts/package_app.sh` 会对 **PixPin 二进制、Info.plist、entitlements、Vendor ORT dylib** 做 SHA256；没变就**沿用** `.build/PixPin.app` 的签名（CDHash 不变）。只改了 `Models/` 时只同步资源，不重签。`debug` 打包**不加** Hardened Runtime，`release` 才加。

首次进入 `.app` GUI 时会在后台调用一次 `CGRequestScreenCaptureAccess()`（日志里有「已请求屏幕录制授权」），先于应用自己的错误框，方便系统弹窗登记当前 bundle。

反复改代码、勾选仍「无法截取屏幕」时，按顺序做：

1. 在终端执行：`Scripts/reset_screen_capture.sh`（或 `tccutil reset ScreenCapture com.pixpin.ocr`）
2. **完全退出**菜单栏里的 PixPin（不是只停 Xcode）
3. Xcode 重新 Run；**第一次启动或点截图**时等系统屏幕录制弹窗，勾选后若仍无效再退出并重开一次

验证签名是否稳定：连续两次 `Scripts/package_app.sh debug`（二进制未变）时，脚本输出的 **CDHash 应相同**。

## 快捷键

| 按键 | 作用 |
| --- | --- |
| ⇧⌘A | 开始截图。Carbon 全局热键，不需要辅助功能授权 |
| 拖拽后松开 | 定格选区。边框和「复制全部 / 取消」当帧出现，识别在后台跑 |
| Esc | 退出定格 |
| 在文字上拖拽 | 按阅读顺序划选（不是矩形框选），高亮为 systemBlue、alpha 0.28 |
| 双击 | 选中光标下的单词或单个汉字 |
| ⌘A | 全选已识别的文字 |
| ⌘C | 复制当前选中 |
| ⇧C | 复制全部段落文本 |

选区外是半透明压暗。鼠标在文字上是 I-beam，否则是十字。同行汉字直接拼接，英文单词之间加空格，段落之间加换行。空格本身不是热区。

## 关键调优参数

默认值在 `DetectionConfig`，和计划里的一套一致。各处只读这份默认值，不要在调用点改掉。

| 参数 | 默认 | 含义 | 往哪边调 |
| --- | --- | --- | --- |
| `limitSideLen` | 960 | 送进检测网络前，图像长边的上限 | **保持 960**。调大更准但整图推理变慢 |
| `thresh` | 0.3 | 概率图二值化阈值 | 调低能捞回淡字和细笔画，噪点也变多 |
| `boxThresh` | 0.6 | 框内概率均值的下限，低于它整框丢掉 | 漏字时降到 **0.5**，别再往下 |
| `unclipRatio` | 1.5 | Vatti 膨胀比例。距离 = `area * unclipRatio / perimeter` | 框套太松时收到 **1.2**。调大容易把相邻行粘在一起 |
| `minBoxSize` | 3 | 膨胀后最短边的下限（像素），更小的当噪点丢掉 | 一般不用动 |
| `cropPadding` | 16 | 选区四周额外留的像素，避免贴边切掉半个笔画 | **漏字时优先加大**。输出热区前会减掉 |
| `clsThresh` | 0.9 | 只有判成 180° 且置信度不低于它才旋转 | 调低会把拿不准的正常文字转反 |
| `recHeight` | 48 | 识别网络的输入高度 | 权重按 48 训练的，不要改 |
| `dropScore` | 0.5 | 整行平均置信度下限，低于它不进排版、不生成热区 | 漏掉整行再考虑降 |
| `upscaleMinHeight` | 32 | 文本块高度低于它时，先 Lanczos 放大再送识别 | **小字发糊只调高这个** |
| `upscaleMaxFactor` | 3 | 上面那次放大的倍数上限 | 防止极小的框被放成巨图 |

排查顺序：

1. **漏字**：先加大 `cropPadding`，或者把 `boxThresh` 略降到 0.5。先别动 `unclipRatio`。
2. **框太松**、相邻字粘在一起：再把 `unclipRatio` 收到 1.2。
3. **小字发糊**：只提高 `upscaleMinHeight`（必要时连着看 `upscaleMaxFactor`）。检测长边继续保持 960，不要靠放大整张图来救小字。

## 三处有意偏离计划

计划里的检测归一化、CTC 时间轴和贪心解码，实现时有三处没有照抄。理由都写在 `Sources/PixPin/OCR/` 的注释里。

**1. 检测用 ImageNet 归一化，而不是 `(x/255 - 0.5) / 0.5`。**

PP-OCRv4 det 权重的训练配置（PaddleOCR `NormalizeImage` 的默认值）是 ImageNet 均值方差：均值 `(0.485, 0.456, 0.406)`，标准差 `(0.229, 0.224, 0.225)`。换成 0.5/0.5 之后概率图会偏，文本框边界跟着变，自验样例里就多切出一个空格。检测按权重自己的配置走；cls / rec 仍是 `(x/255 - 0.5) / 0.5`。

**2. CTC 尖峰不直接当热区，按中点摊开。**

计划的均匀时间轴是 `x0 = t_start / T * W`、`x1 = (t_end + 1) / T * W`。CTC 是尖峰输出，一个字通常只在 1～2 帧上冒头，一个 56px 宽的汉字用这个公式只能得到大约 8px 的框，点不中，拖拽还有缝。实现保留这个公式算出的区间当核心，再把相邻核心之间的 blank 按中点一人一半，首尾补到文本框两端。字框和字形对得上，相邻热区首尾相接。

**3. 空格从 space 类后验恢复，阈值 0.08。**

贪心 CTC 在词间空白几乎总是让 blank 赢，空格的概率摊在好几帧上，单帧顶不过 blank，于是 "Hello World" 会被读成 "HelloWorld"。空格类的后验还在：词间峰值大约 0.1～0.4，单词内部的空白是 0。blank 段里 space 类后验峰值 ≥ 0.08 就补一个空格。空格只用来分词，不生成热区，但会留在整行文本里。

## 两个外部依赖怎么接的

**Clipper2** 的源码在 `Sources/CClipper2/`，编成 SwiftPM 的 C++ target，对 Swift 只暴露 `include/pixpin_clipper.h`。C++ 异常不过 C 边界。

**ONNX Runtime** 的 dylib 在运行时 `dlopen`，不参与链接。没下载 dylib 也能 `swift build` / `swift test`；缺库时抛带搜索路径的 `ORTError.runtimeUnavailable`。搜索顺序：

1. `PIXPIN_ORT_DYLIB`
2. `.app` 的 `Contents/Frameworks/libonnxruntime.dylib`
3. 可执行文件向上六级目录里的 `Vendor/onnxruntime/lib/`
4. `@rpath`、dyld 默认搜索、`/opt/homebrew/lib`、`/usr/local/lib`

模型搜索顺序：`PIXPIN_MODELS_DIR` → `.app` 的 `Contents/Resources/Models` → 编译期源码路径回退到的仓库根 `Models/` → 可执行文件向上六级的 `Models/` → 当前目录的 `Models/`。Xcode 的产物在 DerivedData，靠源码路径才能找到仓库里的权重。

## 模型

`Scripts/download_models.sh` 把四个文件放到 `Models/`（不进 git，逐个校验 SHA256）：

| 文件 | 大小 | 用途 |
| --- | --- | --- |
| `ch_PP-OCRv4_det_infer.onnx` | 4.5 MiB | DBNet 文本检测 |
| `ch_ppocr_mobile_v2.0_cls_infer.onnx` | 572 KiB | 0°/180° 方向分类 |
| `ch_PP-OCRv4_rec_infer.onnx` | 10.4 MiB | SVTR-LCNet 识别（CTC，6625 类） |
| `ppocr_keys_v1.txt` | 26 KiB | 中文字典，6623 行 |

渠道：HuggingFace `SWHL/RapidOCR` → `hf-mirror.com` → ModelScope `RapidAI/RapidOCR`。字典走 jsDelivr 的 GitHub 镜像，兜底从 PyPI 的 `paddleocr` wheel 里取。权重是 Apache-2.0 的 PaddleOCR PP-OCRv4 mobile，ONNX 由 RapidOCR 导出。

## 许可证

- Clipper2 — Boost Software License 1.0，见 `Sources/CClipper2/LICENSE-Clipper2.txt`
- ONNX Runtime 头文件 — MIT，见 `Sources/COnnxRuntime/LICENSE-onnxruntime.txt`
- PP-OCRv4 权重 / `ppocr_keys_v1.txt` — Apache-2.0（PaddleOCR），运行时下载，不进仓库
