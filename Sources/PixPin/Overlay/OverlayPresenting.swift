//
//  OverlayPresenting.swift
//  PixPin
//
//  覆盖层对外的协议。实现见 Overlay/OverlayController.swift
//  （窗口 OverlayWindow、绘制与交互 OverlayView、热区算法 TextLayout）。
//

import AppKit
import Foundation

/// 覆盖层需要向外提供的能力。``AppDelegate`` 只通过它和 UI 打交道。
///
/// 实现约定：
/// - 每块屏幕一个无边框全屏 ``OverlayWindow``：透明、置顶、
///   `ignoresMouseEvents = false`，选区外半透明压暗。
/// - 热区坐标用**逻辑点**：``CharBox/quad`` 是选区局部物理像素，先加上选区原点换到整屏，
///   再经 ``CoordinateMapper/pixelToLogical(_:)-(Quad)`` 翻成 AppKit 逻辑点，见 ``TextLayout``。
/// - `mouseMoved` 命中文字切 `NSCursor.iBeam`，否则十字光标。
/// - 左键拖拽：从起点字到终点字按**阅读顺序**连续选中，高亮为 `systemBlue` / alpha
///   ``OverlayStyle/highlightAlpha``；双击选中整个 ``CharBox``。
/// - `Cmd+C` 复制当前选中内容，`Shift+C` 复制 ``OCRResult/plainText``，写 `NSPasteboard`。
/// - `Esc` 退出并调用 ``OCRScheduler/cancelAll()``。
@MainActor
public protocol OverlayPresenting: AnyObject {
    /// 立刻显示定格画面与选区边框。必须同步返回，不能等识别。
    ///
    /// 每块抓到画面的屏幕给一帧；没抓到的屏幕只压暗，不参与选区。
    func present(frames: [CapturedFrame])

    /// 识别结果到达后贴上文字热区。可能被调用多次（后到的 generation 更大）。
    func applyRecognition(_ result: OCRResult, generation: UInt64)

    /// 识别失败或模型缺失时，工具栏标明"识别不可用"，定格画面保持可用。
    func markRecognitionUnavailable(reason: String)

    /// 收起覆盖层。
    func dismiss()
}
