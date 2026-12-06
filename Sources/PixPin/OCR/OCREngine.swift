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
    ///     ``Quad`` 坐标里减掉，使 ``CharBox/quad`` 的原点落在**选区左上角**。
    ///     贴边时真实留白可能小于 ``DetectionConfig/cropPadding``，以这个参数为准。
    /// - Returns: 完整的 ``OCRResult``，坐标是**选区局部物理像素**（左上原点、Y 向下）。
    ///   引擎看不到选区在屏幕上的位置，把它平移回整屏是调用方的事，见 ``TextLayout``。
    ///   没有识别到文字时返回 ``OCRResult/empty``，不要抛错。
    /// - Throws: 模型缺失、ONNX Runtime 不可用、图像非法等情况抛出。
    ///   调度器会把错误转成 ``OCROutcome/failure(_:)`` 交给 UI 显示"识别不可用"。
    func recognize(image: CGImage, padding: Int) async throws -> OCRResult
}

/// 永远返回空结果的实现。
///
/// ``OCRScheduler`` 的初始引擎：模型要到 ``ModelBundle/locate(in:)`` 找得到才换成
/// ``PPOCREngine``。没下载模型时就停在这里——定格和工具栏照常，只是没有文字热区，
/// 所以这里刻意不抛错。
public struct StubOCREngine: OCREngine {
    public init() {}

    public func recognize(image: CGImage, padding: Int) async throws -> OCRResult {
        .empty
    }
}
