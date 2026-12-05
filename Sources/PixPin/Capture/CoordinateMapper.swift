//
//  CoordinateMapper.swift
//  PixPin
//
//  ⚠️ 共享类型契约（签名部分）。
//  这里给的是朴素的乘除 scale 实现，足够让工程编译和单测跑起来；
//  多屏拼接、非整数缩放、镜像显示等边界情况由 capture agent 负责完善，
//  但 **方法名与参数标签不要改**，overlay 与 ocr 都在调它。
//

import CoreGraphics
import Foundation

/// AppKit 全局逻辑点与单屏物理像素缓冲区之间的双向换算。
///
/// 两套坐标系的差别有三处，必须同时处理：
/// 1. **原点位置**：AppKit 全局坐标以主屏左下角为原点、Y 轴向上；
///    `CGImage` 像素缓冲区以图像左上角为原点、Y 轴向下。
/// 2. **原点偏移**：被抓屏幕的 `logicalFrame.origin` 不一定是 (0, 0)（副屏）。
/// 3. **缩放比例**：`scale` 用实测值 `pixelWidth / logicalFrame.width`，不要写死 2。
public struct CoordinateMapper: Sendable, Hashable {

    /// 被抓屏幕在 AppKit 全局坐标里的 frame（逻辑点，左下原点）。
    public let logicalFrame: CGRect

    /// 该屏幕抓帧得到的像素尺寸，取自 `CGImage.width/height`。
    public let pixelSize: CGSize

    /// 物理像素 / 逻辑点的实测比值。
    public let scale: CGFloat

    public init(logicalFrame: CGRect, pixelSize: CGSize, scale: CGFloat) {
        self.logicalFrame = logicalFrame
        self.pixelSize = pixelSize
        self.scale = scale
    }

    // MARK: - 逻辑点 → 物理像素

    /// AppKit 全局点（左下原点）→ 像素缓冲区坐标（左上原点）。
    public func logicalToPixel(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - logicalFrame.minX) * scale,
            y: (logicalFrame.maxY - point.y) * scale
        )
    }

    /// AppKit 全局矩形 → 像素缓冲区矩形。
    ///
    /// 注意 Y 轴翻转后 `minY`/`maxY` 会互换，所以不能对 origin 和 size 分别套用点变换。
    public func logicalToPixel(_ rect: CGRect) -> CGRect {
        let topLeft = logicalToPixel(CGPoint(x: rect.minX, y: rect.maxY))
        return CGRect(
            x: topLeft.x,
            y: topLeft.y,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    // MARK: - 物理像素 → 逻辑点

    /// 像素缓冲区坐标（左上原点）→ AppKit 全局点（左下原点）。
    public func pixelToLogical(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: logicalFrame.minX + point.x / scale,
            y: logicalFrame.maxY - point.y / scale
        )
    }

    /// 像素缓冲区矩形 → AppKit 全局矩形。
    public func pixelToLogical(_ rect: CGRect) -> CGRect {
        let bottomLeft = pixelToLogical(CGPoint(x: rect.minX, y: rect.maxY))
        return CGRect(
            x: bottomLeft.x,
            y: bottomLeft.y,
            width: rect.width / scale,
            height: rect.height / scale
        )
    }

    /// 像素空间的四点框 → AppKit 全局四点框。
    ///
    /// Y 轴翻转会让顺时针变逆时针，所以顶点要重新贴标签：
    /// 像素空间的 topLeft 在逻辑空间里仍然是视觉上的左上角，但它的 y 变大了。
    /// 这里保持 ``Quad`` 的 "左上 → 右上 → 右下 → 左下" 语义不变，
    /// 即仍以视觉左上角作为 `topLeft`。
    public func pixelToLogical(_ quad: Quad) -> Quad {
        Quad(
            topLeft: pixelToLogical(quad.topLeft),
            topRight: pixelToLogical(quad.topRight),
            bottomRight: pixelToLogical(quad.bottomRight),
            bottomLeft: pixelToLogical(quad.bottomLeft)
        )
    }

    // MARK: - 裁剪辅助

    /// 把像素矩形夹到图像边界内，并向四周扩 `padding` 像素。
    ///
    /// 返回的矩形各边都是整数像素，可以直接喂给 `CGImage.cropping(to:)`。
    /// 实际加到的留白可能小于 `padding`（贴边时），所以调用方必须用返回值的
    /// `origin` 反推真实偏移，而不是假定就是 `padding`。
    public func clampedPixelRect(_ rect: CGRect, padding: Int) -> CGRect {
        let bounds = CGRect(origin: .zero, size: pixelSize)
        let padded = rect.insetBy(dx: -CGFloat(padding), dy: -CGFloat(padding))
        return padded.intersection(bounds).integral
    }
}
