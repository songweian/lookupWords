//
//  OverlayPlaceholder.swift
//  PixPin
//
//  覆盖层的落点说明。这里只有协议和 TODO，实现由 overlay agent 补齐。
//  保留这个文件是为了让 Overlay/ 目录在 scaffold 阶段就存在，并把接口约定写死。
//

import AppKit
import Foundation

/// 覆盖层需要向外提供的能力。``AppDelegate`` 只通过它和 UI 打交道。
///
/// TODO(overlay agent): 用「每块屏幕一个无边框全屏 NSWindow」实现这个协议。
/// 要点（来自计划）：
/// - 窗口透明、置顶、`ignoresMouseEvents = false`，选区外半透明压暗。
/// - 热区坐标用**逻辑点**，由 ``CoordinateMapper/pixelToLogical(_:)-(Quad)`` 从
///   ``CharBox/quad`` 的整屏物理像素转换而来。
/// - `mouseMoved` 命中文字切 `NSCursor.iBeam`，否则十字光标。
/// - 左键拖拽：与拖拽矩形相交的 ``CharBox`` 高亮为 `systemBlue` / alpha
///   ``OverlayStyle/highlightAlpha``；双击选中整个 ``CharBox``。
/// - `Cmd+C` 复制当前选中内容，`Shift+C` 复制 ``OCRResult/plainText``，写 `NSPasteboard`。
/// - `Esc` 退出并调用 ``OCRScheduler/cancelAll()``。
@MainActor
public protocol OverlayPresenting: AnyObject {
    /// 立刻显示定格画面与选区边框。必须同步返回，不能等识别。
    func present(frame: CapturedFrame)

    /// 识别结果到达后贴上文字热区。可能被调用多次（后到的 generation 更大）。
    func applyRecognition(_ result: OCRResult, generation: UInt64)

    /// 识别失败或模型缺失时，工具栏标明"识别不可用"，定格画面保持可用。
    func markRecognitionUnavailable(reason: String)

    /// 收起覆盖层。
    func dismiss()
}
