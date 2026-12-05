//
//  OCREngine.swift
//  PixPin
//
//  ⚠️ 共享类型契约。PPOCREngine / VisionEngine 都要实现这个 protocol。
//

import CoreGraphics
import Foundation

/// 一次识别请求的抽象入口。
///
/// 实现必须是 `Sendable`，因为 ``OCRScheduler`` 会在后台 Task 里调用它。
/// 同一个 `OrtSession` 的并发执行由实现自己串行化（建议内部用 actor 或锁）。
public protocol OCREngine: Sendable {
    /// 识别一张**已经裁好的**图。
    ///
    /// - Parameters:
    ///   - image: 选区裁剪出来的物理像素图。调用方（``OCRScheduler``）已经按
    ///     ``DetectionConfig/cropPadding`` 加过留白，这里不要再加。
    ///   - padding: 上面那块留白的实际像素数。实现必须在返回前把它从所有
    ///     ``Quad`` 坐标里减掉，使 ``CharBox/quad`` 回到**裁剪前的整屏物理像素**坐标系。
    ///     贴边时真实留白可能小于 ``DetectionConfig/cropPadding``，以这个参数为准。
    /// - Returns: 完整的 ``OCRResult``。没有识别到文字时返回 ``OCRResult/empty``，不要抛错。
    /// - Throws: 模型缺失、ONNX Runtime 不可用、图像非法等情况抛出。
    ///   调度器会把错误转成 ``OCROutcome/failure(_:)`` 交给 UI 显示"识别不可用"。
    func recognize(image: CGImage, padding: Int) async throws -> OCRResult
}

/// 编译期占位实现：永远返回空结果。
///
/// 作用有两个：
/// 1. 让 ``OCRScheduler`` 在 `PPOCREngine` 落地之前就能构造出来并跑通；
/// 2. 用户没下载模型时的降级路径——定格和工具栏照常，只是没有文字热区。
public struct StubOCREngine: OCREngine {
    public init() {}

    public func recognize(image: CGImage, padding: Int) async throws -> OCRResult {
        // TODO(ocr agent): 换成 PPOCREngine。这里刻意不抛错，
        // 因为"没有模型"不该让定格流程失败。
        _ = image
        _ = padding
        return .empty
    }
}
