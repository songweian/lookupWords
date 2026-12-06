//
//  OverlayController.swift
//  PixPin
//
//  ``OverlayPresenting`` 的实现：每块屏幕一个 ``OverlayWindow``，
//  选区落在哪块屏幕上，就由那块屏幕的 ``OverlayView`` 负责文字交互。
//
//  识别结果从 ``AppDelegate`` 转进来，这里负责把物理像素坐标换算成逻辑热区
//  （``TextLayout``），并按 generation 丢弃过期投递。
//

import AppKit
import Foundation
import OSLog

/// 覆盖层把选区与退出事件回报给外部（实际上就是 ``AppDelegate``）。
@MainActor
protocol OverlaySelectionHandling: AnyObject {
    /// 用户松开鼠标、覆盖层已经画好边框与工具栏之后调用。
    ///
    /// 实现方应当在这里裁剪并提交识别；**不要**在这里做任何同步的重活。
    func overlayController(
        _ controller: OverlayController,
        didSelect pixelRect: CGRect,
        in frame: CapturedFrame
    )

    /// 覆盖层收起（Esc、取消、复制全部之后）。实现方应当 `cancelAll()`。
    func overlayControllerDidDismiss(_ controller: OverlayController)
}

@MainActor
final class OverlayController: NSObject, OverlayPresenting {

    static let logger = Logger(subsystem: "com.pixpin.ocr", category: "overlay")

    var style: OverlayStyle = .default

    weak var handler: (any OverlaySelectionHandling)?

    private var windows: [OverlayWindow] = []
    private var views: [OverlayView] = []

    /// 产生当前选区的那个 view（多屏时只有一个屏幕在交互）。
    private weak var activeView: OverlayView?

    /// 当前选区所在的抓帧。
    private var activeFrame: CapturedFrame?

    /// 已经贴上去的最大 generation。只接受更新的结果，老的直接丢。
    private var appliedGeneration: UInt64 = 0

    /// 是否在等识别结果。收起覆盖层后到达的投递会被忽略。
    private var isAwaitingRecognition = false

    var isVisible: Bool { !windows.isEmpty }

    // MARK: - OverlayPresenting

    /// 为每块屏幕建一个全屏窗口。抓到画面的屏幕显示定格图，没抓到的只压暗。
    func present(frames: [CapturedFrame]) {
        dismiss()
        guard !frames.isEmpty else { return }

        let byDisplay = Dictionary(frames.map { ($0.screenID, $0) }, uniquingKeysWith: { first, _ in first })
        let mouse = NSEvent.mouseLocation
        var keyWindow: OverlayWindow?

        for screen in NSScreen.screens {
            guard let target = ScreenGrabber.target(for: screen) else { continue }
            let frame = byDisplay[target.displayID]

            let view = OverlayView(style: style)
            view.controller = self
            view.capturedFrame = frame
            view.screenLogicalFrame = frame?.logicalFrame ?? screen.frame

            let window = OverlayWindow(screenFrame: screen.frame)
            view.frame = CGRect(origin: .zero, size: screen.frame.size)
            view.autoresizingMask = [.width, .height]
            window.contentView = view

            windows.append(window)
            views.append(view)
            window.orderFrontRegardless()

            // 优先把鼠标所在的屏幕设为 key window，键盘事件才落在用户看的那块屏上。
            if keyWindow == nil || screen.frame.contains(mouse) {
                keyWindow = window
            }
        }

        guard let key = keyWindow else {
            dismiss()
            return
        }
        NSApp.activate()
        key.makeKeyAndOrderFront(nil)
        key.makeFirstResponder(key.contentView)
    }

    /// 识别结果到达：换算成逻辑热区贴到产生选区的那个 view 上。
    func applyRecognition(_ result: OCRResult, generation: UInt64) {
        guard isAwaitingRecognition,
              let view = activeView,
              let frame = activeFrame
        else { return }
        guard generation >= appliedGeneration else {
            Self.logger.debug("丢弃过期结果 gen \(generation) < \(self.appliedGeneration)")
            return
        }
        appliedGeneration = generation

        let layout = TextLayout(
            result: result,
            mapper: frame.mapper,
            selectionOrigin: view.selectionPixelRect.origin
        )
        Self.logger.debug("gen \(generation) 贴上 \(layout.count) 个热区")
        view.applyLayout(layout)
    }

    /// 模型缺失 / 推理失败：定格画面保持可用。
    func markRecognitionUnavailable(reason: String) {
        guard isAwaitingRecognition, let view = activeView else { return }
        view.markRecognitionUnavailable(reason: Self.shortened(reason))
    }

    func dismiss() {
        guard !windows.isEmpty else { return }
        for window in windows {
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        views.removeAll()
        activeView = nil
        activeFrame = nil
        isAwaitingRecognition = false
        appliedGeneration = 0
        NSCursor.arrow.set()
        handler?.overlayControllerDidDismiss(self)
    }

    // MARK: - OverlayView 回调

    /// 选区定格完成。此时边框与工具栏已经上屏，这里只负责把选区换算成像素并转交。
    func overlayView(_ view: OverlayView, didFreeze selectionRect: CGRect) {
        guard let frame = view.capturedFrame else { return }

        let globalRect = view.toGlobal(selectionRect)
        let pixelRect = frame.mapper.logicalToPixel(globalRect).integral

        activeView = view
        activeFrame = frame
        view.selectionPixelRect = pixelRect
        isAwaitingRecognition = true
        appliedGeneration = 0

        // 其它屏幕的覆盖层不再参与交互，避免误触出第二个选区。
        for other in views where other !== view {
            other.capturedFrame = nil
            other.needsDisplay = true
        }

        handler?.overlayController(self, didSelect: pixelRect, in: frame)
    }

    func overlayViewDidRequestDismiss(_ view: OverlayView) {
        dismiss()
    }

    // MARK: - 私有

    /// 失败原因可能是很长的 ONNX 报错。工具栏只用第一行短句，完整路径留在日志里。
    private static func shortened(_ reason: String) -> String {
        let firstLine = reason.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? reason
        let flattened = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard flattened.count > 60 else { return flattened }
        return String(flattened.prefix(60)) + "…"
    }
}
