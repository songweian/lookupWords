//
//  AppDelegate.swift
//  PixPin
//
//  最小可运行的 LSUIElement 应用骨架：菜单栏图标 + 全局快捷键占位。
//  真正的抓帧与覆盖层由 capture / overlay agent 接进来，接入点都用 TODO 标出。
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

    private var statusItem: NSStatusItem?
    private var hotKeyMonitors: [Any] = []
    private var deliveryTask: Task<Void, Never>?

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStatusItem()
        installHotKeyMonitors()
        observeRecognitionResults()
        Self.logger.info("PixPin 启动完成，Clipper2 \(PolygonOffset.clipperVersion, privacy: .public)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyMonitors.forEach(NSEvent.removeMonitor)
        hotKeyMonitors.removeAll()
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

    /// ⇧⌘A 的占位实现。
    ///
    /// 用 `NSEvent` 全局监听，需要「辅助功能」授权；拿不到授权时静默失效，
    /// 菜单栏入口仍然可用，不影响开发调试。
    ///
    /// TODO(overlay agent): 如果需要在任意应用里可靠触发（包括全屏应用），
    /// 把这里换成 Carbon `RegisterEventHotKey` 或 `CGEvent` tap。
    private func installHotKeyMonitors() {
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
            hotKeyMonitors.append(global)
        }

        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            guard matches(event) else { return event }
            fire()
            return nil
        }) {
            hotKeyMonitors.append(local)
        }
    }

    // MARK: - 触发入口

    /// 截图流程的唯一入口。菜单项和全局快捷键都走这里。
    ///
    /// TODO(capture agent): 在这里用 `SCShareableContent` + `SCScreenshotManager.captureImage`
    ///   抓取鼠标所在 `NSScreen` 的整屏 `CGImage`，组装成 ``CapturedFrame``。
    /// TODO(overlay agent): 拿到 ``CapturedFrame`` 后，为每块屏幕创建无边框全屏
    ///   `NSWindow` 显示定格画面与选区；鼠标松开时调用 ``handleSelection(frame:pixelRect:)``。
    @objc func beginCapture(_ sender: Any?) {
        Self.logger.debug("beginCapture 被触发（尚未接入抓帧与覆盖层）")
    }

    /// 选区确定后的调度入口。overlay agent 在 `mouseUp` 里调用它。
    ///
    /// 这里只负责裁剪 + 提交识别，边框和工具栏必须在调用它**之前**就画出来，
    /// 保证定格是瞬时的、不等推理。
    ///
    /// - Parameters:
    ///   - frame: 整屏抓帧结果。
    ///   - pixelRect: 用户选区在**物理像素**坐标系里的矩形（左上原点，未加留白）。
    /// - Returns: 本次请求的 generation；覆盖层用它过滤过期结果。
    @discardableResult
    func handleSelection(frame: CapturedFrame, pixelRect: CGRect) -> UInt64? {
        let padded = frame.mapper.clampedPixelRect(pixelRect, padding: config.cropPadding)
        guard let cropped = frame.cgImage.cropping(to: padded) else {
            Self.logger.error("选区裁剪失败：\(String(describing: padded), privacy: .public)")
            return nil
        }
        // 贴边时真实留白会小于 cropPadding，按实测值传下去。
        let actualPadding = Int(pixelRect.minX - padded.minX)
        let scheduler = self.scheduler
        let image = SendableImage(cropped)
        Task { await scheduler.submit(image: image.cgImage, padding: actualPadding) }
        return nil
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
            // TODO(overlay agent): 把 result.allChars 经 CoordinateMapper.pixelToLogical
            //   转成逻辑点后贴到覆盖层上，并启用 I-beam 命中测试。
        case .failure(let failure):
            Self.logger.error("gen \(delivery.generation) 识别失败：\(failure.message, privacy: .public)")
            // TODO(overlay agent): 工具栏标明"识别不可用"，定格画面保持可用。
        }
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }
}
