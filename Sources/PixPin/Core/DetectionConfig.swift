//
//  DetectionConfig.swift
//  PixPin
//
//  ⚠️ 共享类型契约。所有可调旋钮集中在这里；各处只读，不要就地改默认值。
//

import Foundation

/// PP-OCRv4 整条链路（检测 → 方向 → 识别）的可调参数。
///
/// 默认值来自计划的「默认参数」一节，与 PaddleOCR mobile 的官方推荐一致。
/// 调优顺序：漏字先加大 ``cropPadding``，再把 ``boxThresh`` 降到 0.5；
/// 框套太松才把 ``unclipRatio`` 收到 1.2；小字发糊只动 ``upscaleMinHeight``。
public struct DetectionConfig: Sendable, Hashable, Codable {

    // MARK: 检测（det.onnx）

    /// 送进检测网络前，图像长边被缩到的上限（像素）。调大更准但更慢；
    /// 即使启用了小字放大也保持 960，否则整图被放大会明显拖慢推理。
    public var limitSideLen: Int = 960

    /// 概率图二值化阈值。调低会捞回更多淡色/细笔画文字，但噪点也更多。
    public var thresh: Float = 0.3

    /// 候选框内概率均值的下限，低于它整个框丢掉。漏字时从 0.6 降到 0.5，别再往下。
    public var boxThresh: Float = 0.6

    /// Vatti 膨胀比例。膨胀距离 = `area * unclipRatio / perimeter`。
    /// 调大框更宽松（容易粘连相邻行），框套太松时收到 1.2。
    public var unclipRatio: Float = 1.5

    /// 膨胀后框的最短边下限（像素），小于它视为噪点丢弃。
    public var minBoxSize: Int = 3

    /// 选区裁剪时四周额外留的像素留白，避免贴边文字被切掉半个笔画。
    /// 这些留白在输出 ``CharBox/quad`` 之前会被减掉。漏字时优先加大这个值。
    public var cropPadding: Int = 16

    // MARK: 方向分类（cls.onnx）

    /// 方向分类置信度阈值。只有判为 180° 且置信度 ≥ 它时才真的把文本块转正，
    /// 避免模型不确定时把正常文字转反。
    public var clsThresh: Float = 0.9

    // MARK: 识别（rec.onnx）

    /// 识别网络的输入高度（像素），所有文本块都会等比缩放到这个高度。
    /// PP-OCRv4 mobile 的权重就是按 48 训练的，不要改。
    public var recHeight: Int = 48

    /// 整行平均置信度的下限，低于它的行不进入排版，也不生成热区。
    public var dropScore: Float = 0.5

    /// 文本块裁剪高度低于它时先做 Lanczos 放大再送识别。小字发糊就调高这个值。
    public var upscaleMinHeight: Int = 32

    /// 小字放大的倍数上限，防止极小的框被放大成巨图拖慢识别。
    public var upscaleMaxFactor: Int = 3

    public init() {}

    /// 全部用计划里的默认值。
    public static let `default` = DetectionConfig()
}

/// 覆盖层的外观与交互常量。纯外观的那些在 Overlay/OverlayStyle+Chrome.swift 里补成计算属性。
public struct OverlayStyle: Sendable, Hashable {
    /// 划词高亮的不透明度，配合 `NSColor.systemBlue` 使用。
    public var highlightAlpha: CGFloat = 0.28

    /// 选区之外的压暗不透明度。
    public var dimAlpha: CGFloat = 0.35

    /// 命中测试时给热区四周放宽的逻辑点数，手抖也能点中小字。
    public var hitTestSlop: CGFloat = 2

    public init() {}

    public static let `default` = OverlayStyle()
}
