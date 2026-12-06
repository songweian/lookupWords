//
//  AppDelegate.swift
//  PixPin
//
//  LSUIElement 应用：菜单栏图标 + Carbon 全局快捷键 + 抓帧 + 覆盖层 + 识别调度。
//
//  一次完整流程：
//    ⇧⌘A / 菜单 → beginCapture → ScreenGrabber 抓整屏（只在内存）
//      → OverlayController.present 显示定格 → 用户拖拽选区
//      → mouseUp 当帧画出边框与工具栏 → handleSelection 裁剪 + 提交 OCRScheduler
//      → 结果异步回来 → OverlayController.applyRecognition 贴热区
//

import AppKit
import Foundation
import OSLog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    static let logger = Logger(subsystem: "com.pixpin.ocr", category: "app")

    /// 识别调度器。全局只有一个，所有选区共用，靠 generation 丢弃过期结果。
    let scheduler = OCRScheduler(engine: StubOCREngine())

    /// 检测与识别的参数。后续可以从 UserDefaults 读。
    var config = DetectionConfig.default

    /// 定格覆盖层。
    let overlay = OverlayController()

    private var statusItem: NSStatusItem?
    private var hotKey: GlobalHotKey?
    private var fallbackMonitors: [Any] = []
    private var deliveryTask: Task<Void, Never>?

    /// 抓帧是异步的，防止连按快捷键时抓两次。
    private var isCapturing = false

    /// 识别整体不可用的原因（模型没下载、ONNX Runtime 缺失等）。
    ///
    /// 非 nil 时根本不往调度器提交任务，直接让工具栏显示「识别不可用」——
    /// 定格、边框、复制全部截图的路径都不受影响。
    private var recognitionUnavailableReason: String?

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        overlay.handler = self
        installStatusItem()
        installHotKey()
        installRecognitionEngine()
        observeRecognitionResults()
        Self.logger.info("PixPin 启动完成，Clipper2 \(PolygonOffset.clipperVersion, privacy: .public)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKey?.invalidate()
        hotKey = nil
        fallbackMonitors.forEach(NSEvent.removeMonitor)
        fallbackMonitors.removeAll()
        overlay.dismiss()
        deliveryTask?.cancel()
        let scheduler = self.scheduler
        Task { await scheduler.finish() }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: - 菜单栏

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(
            systemSymbolName: "text.viewfinder",
            accessibilityDescription: "PixPin"
        )
        item.button?.toolTip = "PixPin — 定格截图与划词"

        let menu = NSMenu()
        let capture = NSMenuItem(
            title: "开始截图",
            action: #selector(beginCapture(_:)),
            keyEquivalent: "a"
        )
        capture.keyEquivalentModifierMask = [.command, .shift]
        capture.target = self
        menu.addItem(capture)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出 PixPin", action: #selector(quit(_:)), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    // MARK: - 全局快捷键

    /// ⇧⌘A。优先 Carbon `RegisterEventHotKey`（不需要授权、全屏应用里也能触发），
    /// 注册失败再退回 `NSEvent` 监听（需要辅助功能授权）。
    private func installHotKey() {
        do {
            hotKey = try GlobalHotKey(
                keyCode: GlobalHotKey.captureKeyCode,
                modifiers: GlobalHotKey.captureModifiers,
                displayName: "⇧⌘A"
            ) { [weak self] in
                self?.beginCapture(nil)
            }
            Self.logger.info("已注册全局快捷键 ⇧⌘A（Carbon）")
        } catch {
            Self.logger.error("Carbon 热键注册失败，退回 NSEvent 监听：\(String(describing: error), privacy: .public)")
            installFallbackMonitors()
        }
    }

    private func installFallbackMonitors() {
        let matches: @Sendable (NSEvent) -> Bool = { event in
            event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift]
                && event.charactersIgnoringModifiers?.lowercased() == "a"
        }

        let fire: @Sendable () -> Void = {
            MainActor.assumeIsolated {
                _ = NSApp.sendAction(#selector(AppDelegate.beginCapture(_:)), to: nil, from: nil)
            }
        }

        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { event in
            guard matches(event) else { return }
            fire()
        }) {
            fallbackMonitors.append(global)
        }

        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            guard matches(event) else { return event }
            fire()
            return nil
        }) {
            fallbackMonitors.append(local)
        }
    }

    // MARK: - 识别引擎

    /// 把调度器的 ``StubOCREngine`` 换成真引擎。
    ///
    /// 只读模型目录、不加载权重（三个 session 都是懒加载的），所以启动没有可感知延迟。
    /// 找不到模型就保留 stub 并记下原因，定格流程照常可用。
    private func installRecognitionEngine() {
        do {
            guard let engine = try PPOCREngine.locating(config: config) else {
                recognitionUnavailableReason = "模型未安装，先跑 Scripts/download_models.sh"
                Self.logger.notice("未找到 PP-OCRv4 模型，识别功能关闭")
                return
            }
            let scheduler = self.scheduler
            Task { await scheduler.setEngine(engine) }
            Self.logger.info("已启用 PP-OCRv4 引擎")
        } catch {
            recognitionUnavailableReason = String(describing: error)
            Self.logger.error("PP-OCRv4 引擎初始化失败：\(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - 触发入口

    /// 截图流程的唯一入口。菜单项和全局快捷键都走这里。
    ///
    /// 抓帧必须在覆盖层出现**之前**完成，否则会把自己的压暗层抓进去。
    @objc func beginCapture(_ sender: Any?) {
        guard !isCapturing else { return }

        // 已经有定格在屏上就先收起（同时会 cancelAll 掉在途识别）。
        if overlay.isVisible { overlay.dismiss() }

        let targets = ScreenGrabber.targets()
        guard !targets.isEmpty else {
            Self.logger.error("没有可用显示器")
            return
        }

        isCapturing = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isCapturing = false }
            let outcome = await ScreenGrabber.captureAvailable(targets)
            guard !outcome.frames.isEmpty else {
                self.presentCaptureFailure(outcome.error ?? ScreenGrabError.noScreens)
                return
            }
            self.overlay.present(frames: outcome.frames)
        }
    }

    /// 选区确定后的调度入口。``OverlayController`` 在边框画完之后调用它。
    ///
    /// 这里只负责裁剪 + 提交识别，边框和工具栏已经在调用它**之前**画出来了，
    /// 保证定格是瞬时的、不等推理。
    ///
    /// - Parameters:
    ///   - frame: 整屏抓帧结果。
    ///   - pixelRect: 用户选区在**物理像素**坐标系里的矩形（左上原点，未加留白）。
    func handleSelection(frame: CapturedFrame, pixelRect: CGRect) {
        // 模型缺失：直接标明识别不可用，不去占用调度器。定格画面保持可用。
        if let reason = recognitionUnavailableReason {
            overlay.markRecognitionUnavailable(reason: reason)
            return
        }

        guard let crop = SelectionCrop.make(
            frame: frame,
            selection: pixelRect,
            padding: config.cropPadding
        ) else {
            Self.logger.error("选区裁剪失败：\(String(describing: pixelRect), privacy: .public)")
            overlay.markRecognitionUnavailable(reason: "选区无效")
            return
        }

        Self.logger.debug(
            "提交识别：选区 \(String(describing: crop.selection), privacy: .public) 留白 \(crop.padding)"
        )
        let scheduler = self.scheduler
        let image = SendableImage(crop.image)
        let padding = crop.padding
        Task { await scheduler.submit(image: image.cgImage, padding: padding) }
    }

    // MARK: - 结果消费

    private func observeRecognitionResults() {
        let scheduler = self.scheduler
        deliveryTask = Task { [weak self] in
            for await delivery in await scheduler.deliveries() {
                self?.apply(delivery)
            }
        }
    }

    private func apply(_ delivery: OCRScheduler.Delivery) {
        switch delivery.outcome {
        case .success(let result):
            Self.logger.debug("gen \(delivery.generation) 识别到 \(result.allChars.count) 个热区")
            overlay.applyRecognition(result, generation: delivery.generation)
        case .failure(let failure):
            Self.logger.error("gen \(delivery.generation) 识别失败：\(failure.message, privacy: .public)")
            overlay.markRecognitionUnavailable(reason: failure.message)
        }
    }

    // MARK: - 失败提示

    /// 抓帧失败基本只有一个原因：没给「屏幕录制」授权。直接把用户送到那一页。
    private func presentCaptureFailure(_ error: ScreenGrabError) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法截取屏幕"

        guard error.looksLikePermissionDenied else {
            alert.informativeText = error.errorDescription ?? String(describing: error)
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }

        alert.informativeText = """
            PixPin 还没拿到「屏幕录制」权限。
            请在「系统设置 → 隐私与安全性 → 屏幕录制」里勾选 PixPin，然后重新触发截图。
            """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }
}

// MARK: - OverlaySelectionHandling

extension AppDelegate: OverlaySelectionHandling {

    func overlayController(
        _ controller: OverlayController,
        didSelect pixelRect: CGRect,
        in frame: CapturedFrame
    ) {
        handleSelection(frame: frame, pixelRect: pixelRect)
    }

    func overlayControllerDidDismiss(_ controller: OverlayController) {
        let scheduler = self.scheduler
        Task { await scheduler.cancelAll() }
    }
}
