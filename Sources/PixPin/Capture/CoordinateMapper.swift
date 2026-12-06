//
//  CoordinateMapper.swift
//  PixPin
//
//  ⚠️ 共享类型契约。方法名与参数标签不要改，覆盖层与裁剪层都在调它。
//  覆盖的情形：多屏负原点、非整数缩放（125% / 150%）、
//  宽高比例略有差异的实测缩放、以及贴边裁剪的夹逼。
//

import CoreGraphics
import Foundation

/// AppKit 全局逻辑点与单屏物理像素缓冲区之间的双向换算。
///
/// 两套坐标系的差别有三处，必须同时处理：
/// 1. **原点位置**：AppKit 全局坐标以主屏左下角为原点、Y 轴向上；
///    `CGImage` 像素缓冲区以图像左上角为原点、Y 轴向下。
/// 2. **原点偏移**：被抓屏幕的 `logicalFrame.origin` 不一定是 (0, 0)（副屏可以是负数）。
/// 3. **缩放比例**：用实测值，不要写死 2。非整数缩放模式下 `pixelWidth / width` 与
///    `pixelHeight / height` 可能因为取整差了千分之几，所以两个轴各算一次，
///    这样 `logicalToPixel` 与 `pixelToLogical` 严格互逆。
public struct CoordinateMapper: Sendable, Hashable {

    /// 被抓屏幕在 AppKit 全局坐标里的 frame（逻辑点，左下原点）。
    public let logicalFrame: CGRect

    /// 该屏幕抓帧得到的像素尺寸，取自 `CGImage.width/height`。
    public let pixelSize: CGSize

    /// 物理像素 / 逻辑点的实测比值。调用方传进来的名义值，仅作兜底与对外展示。
    public let scale: CGFloat

    public init(logicalFrame: CGRect, pixelSize: CGSize, scale: CGFloat) {
        self.logicalFrame = logicalFrame
        self.pixelSize = pixelSize
        self.scale = scale
    }

    // MARK: - 实测缩放

    /// `scale` 非法（0、负数、NaN）时的兜底比值。
    private var fallbackScale: CGFloat {
        scale.isFinite && scale > 0 ? scale : 1
    }

    /// 水平方向的实测缩放比 = `pixelSize.width / logicalFrame.width`。
    public var scaleX: CGFloat {
        let logical = abs(logicalFrame.width)
        guard logical > 0, pixelSize.width > 0, pixelSize.width.isFinite else { return fallbackScale }
        return pixelSize.width / logical
    }

    /// 垂直方向的实测缩放比 = `pixelSize.height / logicalFrame.height`。
    public var scaleY: CGFloat {
        let logical = abs(logicalFrame.height)
        guard logical > 0, pixelSize.height > 0, pixelSize.height.isFinite else { return fallbackScale }
        return pixelSize.height / logical
    }

    /// 像素缓冲区的边界，整数化到不超过实际尺寸。
    public var pixelBounds: CGRect {
        CGRect(
            x: 0,
            y: 0,
            width: pixelSize.width.isFinite ? pixelSize.width.rounded(.down) : 0,
            height: pixelSize.height.isFinite ? pixelSize.height.rounded(.down) : 0
        )
    }

    // MARK: - 逻辑点 → 物理像素

    /// AppKit 全局点（左下原点）→ 像素缓冲区坐标（左上原点）。
    public func logicalToPixel(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - logicalFrame.minX) * scaleX,
            y: (logicalFrame.maxY - point.y) * scaleY
        )
    }

    /// AppKit 全局矩形 → 像素缓冲区矩形。
    ///
    /// 注意 Y 轴翻转后 `minY`/`maxY` 会互换，所以不能对 origin 和 size 分别套用点变换。
    public func logicalToPixel(_ rect: CGRect) -> CGRect {
        let standard = rect.standardized
        let topLeft = logicalToPixel(CGPoint(x: standard.minX, y: standard.maxY))
        return CGRect(
            x: topLeft.x,
            y: topLeft.y,
            width: standard.width * scaleX,
            height: standard.height * scaleY
        )
    }

    // MARK: - 物理像素 → 逻辑点

    /// 像素缓冲区坐标（左上原点）→ AppKit 全局点（左下原点）。
    public func pixelToLogical(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: logicalFrame.minX + point.x / scaleX,
            y: logicalFrame.maxY - point.y / scaleY
        )
    }

    /// 像素缓冲区矩形 → AppKit 全局矩形。
    public func pixelToLogical(_ rect: CGRect) -> CGRect {
        let standard = rect.standardized
        let bottomLeft = pixelToLogical(CGPoint(x: standard.minX, y: standard.maxY))
        return CGRect(
            x: bottomLeft.x,
            y: bottomLeft.y,
            width: standard.width / scaleX,
            height: standard.height / scaleY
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
    ///
    /// 矩形完全落在图像外、或图像尺寸非法时返回 `.zero`（不会返回 `.null`，
    /// 免得调用方把无穷大矩形传进 CoreGraphics）。
    public func clampedPixelRect(_ rect: CGRect, padding: Int) -> CGRect {
        let bounds = pixelBounds
        guard bounds.width >= 1, bounds.height >= 1 else { return .zero }

        let base = rect.standardized
        guard !base.isNull, !base.isInfinite else { return .zero }

        let inset = CGFloat(max(0, padding))
        let padded = base.insetBy(dx: -inset, dy: -inset).integral
        let clipped = padded.intersection(bounds)
        return clipped.isNull || clipped.isEmpty ? .zero : clipped
    }
}
