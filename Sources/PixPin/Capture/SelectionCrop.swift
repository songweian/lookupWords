//
//  SelectionCrop.swift
//  PixPin
//
//  选区 → 带留白的像素裁剪。纯内存操作，不落盘。
//
//  为什么要单独一层：``OCREngine/recognize(image:padding:)`` 只收一个 `padding`，
//  它会把这个值从所有坐标里减掉好让原点落在选区左上角，所以**左边和上边的留白必须相等**。
//  贴边选区上 `clampedPixelRect` 给出的左/上留白可能不一样（比如贴左边 0、离上边 16），
//  这里统一取两者的较小值重切，保证送进引擎的 `padding` 是真的。
//

import CoreGraphics
import Foundation

/// 裁剪的几何结果，不含像素。可以脱离 `CGImage` 单独测。
public struct SelectionCropGeometry: Sendable, Hashable {
    /// 整数化并夹到图像内的选区（整屏物理像素，左上原点）。
    public let selection: CGRect

    /// 真正要裁的矩形：选区 + 留白，已夹到图像内（整屏物理像素）。
    public let cropRect: CGRect

    /// 左边与上边实际加到的留白像素数，两者相等。右/下的留白可能更大，不影响坐标反推。
    public let padding: Int

    public init(selection: CGRect, cropRect: CGRect, padding: Int) {
        self.selection = selection
        self.cropRect = cropRect
        self.padding = padding
    }
}

/// 选区裁剪结果。`image` 是 `CGImage.cropping(to:)` 的产物，共享原图内存。
public struct SelectionCrop: @unchecked Sendable {
    public let image: CGImage
    public let geometry: SelectionCropGeometry

    public init(image: CGImage, geometry: SelectionCropGeometry) {
        self.image = image
        self.geometry = geometry
    }

    /// 选区在整屏像素里的矩形。它的 `origin` 就是覆盖层要交给 ``TextLayout`` 的平移量。
    public var selection: CGRect { geometry.selection }

    /// 送给 ``OCREngine`` 的 `padding` 实参。
    public var padding: Int { geometry.padding }
}

extension SelectionCrop {

    /// 只算几何，不碰像素。
    ///
    /// - Returns: 选区与图像没有有效交集时返回 `nil`。
    public static func geometry(
        mapper: CoordinateMapper,
        selection: CGRect,
        padding: Int
    ) -> SelectionCropGeometry? {
        let bounds = mapper.pixelBounds
        guard bounds.width >= 1, bounds.height >= 1 else { return nil }

        let requested = selection.standardized
        guard !requested.isNull, !requested.isInfinite else { return nil }

        // 选区本身先整数化（向外取整）再夹进图像。
        let clampedSelection = requested.integral.intersection(bounds)
        guard !clampedSelection.isNull, clampedSelection.width >= 1, clampedSelection.height >= 1 else {
            return nil
        }

        let padded = mapper.clampedPixelRect(clampedSelection, padding: padding)
        guard padded.width >= 1, padded.height >= 1 else { return nil }

        // 左/上留白取较小值，保证单一 padding 对两个轴都成立。
        let left = clampedSelection.minX - padded.minX
        let top = clampedSelection.minY - padded.minY
        let uniform = max(0, min(left, top)).rounded(.down)

        let origin = CGPoint(x: clampedSelection.minX - uniform, y: clampedSelection.minY - uniform)
        let crop = CGRect(
            x: origin.x,
            y: origin.y,
            width: padded.maxX - origin.x,
            height: padded.maxY - origin.y
        ).integral.intersection(bounds)
        guard !crop.isNull, crop.width >= 1, crop.height >= 1 else { return nil }

        return SelectionCropGeometry(
            selection: clampedSelection,
            cropRect: crop,
            padding: Int(uniform)
        )
    }

    /// 从整屏抓帧里切出选区（含留白）。
    public static func make(
        frame: CapturedFrame,
        selection: CGRect,
        padding: Int
    ) -> SelectionCrop? {
        guard let geometry = geometry(mapper: frame.mapper, selection: selection, padding: padding),
              let cropped = frame.cgImage.cropping(to: geometry.cropRect)
        else { return nil }
        return SelectionCrop(image: cropped, geometry: geometry)
    }
}
