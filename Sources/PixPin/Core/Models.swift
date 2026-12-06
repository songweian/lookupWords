//
//  Models.swift
//  PixPin
//
//  ⚠️ 共享类型契约 —— 抓帧、识别、覆盖层三条链路都对着这些类型写代码。
//  类型名、字段名、顶点顺序和坐标系约定不要再改；
//  需要扩展时只增加新成员，不要重命名或调整既有语义。
//

import CoreGraphics
import Foundation

// MARK: - 几何

/// 可旋转的四点框。
///
/// 顶点顺序固定为 **左上 → 右上 → 右下 → 左下**（在左上原点、Y 轴向下的坐标系里顺时针）。
/// 文字被旋转或透视时，"左上" 指的是文本阅读方向上的左上角，而不是包围盒的左上角。
/// 检测后处理、CTC 单字框、覆盖层命中测试全都依赖这个顺序，不要重排。
public struct Quad: Sendable, Hashable, Codable {
    public var topLeft: CGPoint
    public var topRight: CGPoint
    public var bottomRight: CGPoint
    public var bottomLeft: CGPoint

    public init(topLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    /// 由轴对齐矩形构造，顶点顺序同上。
    public init(rect: CGRect) {
        self.init(
            topLeft: CGPoint(x: rect.minX, y: rect.minY),
            topRight: CGPoint(x: rect.maxX, y: rect.minY),
            bottomRight: CGPoint(x: rect.maxX, y: rect.maxY),
            bottomLeft: CGPoint(x: rect.minX, y: rect.maxY)
        )
    }

    /// 按 `topLeft, topRight, bottomRight, bottomLeft` 顺序返回四个顶点。
    public var points: [CGPoint] {
        [topLeft, topRight, bottomRight, bottomLeft]
    }

    /// 四个顶点的轴对齐包围盒。
    public var boundingBox: CGRect {
        let xs = [topLeft.x, topRight.x, bottomRight.x, bottomLeft.x]
        let ys = [topLeft.y, topRight.y, bottomRight.y, bottomLeft.y]
        let minX = xs.min() ?? 0
        let minY = ys.min() ?? 0
        return CGRect(x: minX, y: minY, width: (xs.max() ?? 0) - minX, height: (ys.max() ?? 0) - minY)
    }

    /// 上下边中点连线的长度，用作"文本行高"。比包围盒高度更贴合倾斜文本。
    public var textHeight: CGFloat {
        let top = CGPoint(x: (topLeft.x + topRight.x) / 2, y: (topLeft.y + topRight.y) / 2)
        let bottom = CGPoint(x: (bottomLeft.x + bottomRight.x) / 2, y: (bottomLeft.y + bottomRight.y) / 2)
        return hypot(bottom.x - top.x, bottom.y - top.y)
    }

    /// 四个顶点的质心。
    public var center: CGPoint {
        CGPoint(
            x: (topLeft.x + topRight.x + bottomRight.x + bottomLeft.x) / 4,
            y: (topLeft.y + topRight.y + bottomRight.y + bottomLeft.y) / 4
        )
    }

    /// 每个顶点加上 `dx`/`dy` 的平移。裁剪图坐标映射回整屏坐标时用得上。
    public func translated(dx: CGFloat, dy: CGFloat) -> Quad {
        Quad(
            topLeft: CGPoint(x: topLeft.x + dx, y: topLeft.y + dy),
            topRight: CGPoint(x: topRight.x + dx, y: topRight.y + dy),
            bottomRight: CGPoint(x: bottomRight.x + dx, y: bottomRight.y + dy),
            bottomLeft: CGPoint(x: bottomLeft.x + dx, y: bottomLeft.y + dy)
        )
    }

    /// 每个顶点乘以 `factor` 的缩放。物理像素与逻辑点互转时用得上。
    public func scaled(by factor: CGFloat) -> Quad {
        Quad(
            topLeft: CGPoint(x: topLeft.x * factor, y: topLeft.y * factor),
            topRight: CGPoint(x: topRight.x * factor, y: topRight.y * factor),
            bottomRight: CGPoint(x: bottomRight.x * factor, y: bottomRight.y * factor),
            bottomLeft: CGPoint(x: bottomLeft.x * factor, y: bottomLeft.y * factor)
        )
    }
}

// MARK: - OCR 结果

/// 单个热区的文本类别。决定双击选中的粒度和复制时要不要补空格。
public enum CharKind: String, Sendable, Hashable, Codable {
    /// 表意文字（汉字、假名等），一字一框；复制时相邻字直接拼接，不加空格。
    case ideograph
    /// 连续拉丁字母或数字聚合成的一个单词；复制时单词之间加空格。
    case word
    /// 标点符号，单独成框。
    case punctuation
}

/// 一个可命中的最小文本单元：一个汉字、一个英文单词或一个标点。
///
/// 空格本身不生成 `CharBox`，它只在 CTC 解码时用来切分单词。
public struct CharBox: Sendable, Hashable, Codable {
    /// 该热区的文本内容。`.ideograph` / `.punctuation` 通常只有一个 Character。
    public var text: String

    /// 文本框的四点坐标。
    ///
    /// **坐标系：选区局部物理像素，左上角为原点，Y 轴向下，已减掉检测留白。**
    /// 引擎只拿得到裁剪图和留白大小，看不到选区在屏幕上的位置，所以原点就是选区左上角。
    /// 消费方（overlay）先加上选区原点换到整屏像素，再经
    /// `CoordinateMapper.pixelToLogical` 换成 AppKit 逻辑点，见 ``TextLayout``。
    public var quad: Quad

    /// CTC 解码得到的置信度，0...1。
    public var confidence: Float

    /// 文本类别，见 ``CharKind``。
    public var kind: CharKind

    public init(text: String, quad: Quad, confidence: Float, kind: CharKind) {
        self.text = text
        self.quad = quad
        self.confidence = confidence
        self.kind = kind
    }
}

/// 一行文本：同一个检测框识别出来的一串 ``CharBox``。
public struct TextLine: Sendable, Hashable, Codable {
    /// 行内热区，已按阅读顺序（从左到右）排好。
    public var chars: [CharBox]

    /// 整行的四点框，坐标系同 ``CharBox/quad``（选区局部物理像素，左上原点）。
    public var quad: Quad

    /// 整行文本。汉字直接拼接，英文单词之间按需补空格，与 `chars` 的内容一致。
    public var text: String

    /// 整行平均置信度，0...1。低于 ``DetectionConfig/dropScore`` 的行会在排版前被丢掉。
    public var confidence: Float

    public init(chars: [CharBox], quad: Quad, text: String, confidence: Float) {
        self.chars = chars
        self.quad = quad
        self.text = text
        self.confidence = confidence
    }
}

/// 一个段落：行间距小于中位行高 0.8 倍的若干连续 ``TextLine``。
public struct TextParagraph: Sendable, Hashable, Codable {
    /// 段内文本行，已按从上到下排序。
    public var lines: [TextLine]

    /// 段落文本，行与行之间用 `\n` 连接。
    public var text: String

    public init(lines: [TextLine], text: String) {
        self.lines = lines
        self.text = text
    }
}

/// 一次识别的完整产物。
public struct OCRResult: Sendable, Hashable, Codable {
    /// 按阅读顺序排好的段落。
    public var paragraphs: [TextParagraph]

    /// 所有段落里全部 ``CharBox`` 的扁平列表，供覆盖层做命中测试。
    /// 顺序与 `paragraphs` 展开后的阅读顺序一致。
    public var allChars: [CharBox]

    /// 全文纯文本，段落之间用 `\n\n` 连接。`Shift+C` 复制的就是它。
    public var plainText: String

    public init(paragraphs: [TextParagraph], allChars: [CharBox], plainText: String) {
        self.paragraphs = paragraphs
        self.allChars = allChars
        self.plainText = plainText
    }

    /// 空结果。模型缺失、识别失败或选区里没有文字时用它，覆盖层照常显示但没有热区。
    public static let empty = OCRResult(paragraphs: [], allChars: [], plainText: "")

    /// 没有任何可命中的热区。
    public var isEmpty: Bool { allChars.isEmpty }
}

// MARK: - 抓帧

/// 一次整屏抓帧的结果，只存在内存里，不落盘。
///
/// `CGImage` 是不可变的 CoreFoundation 对象，跨 actor 传递是安全的，
/// 但它没有 `Sendable` 标注，所以这里用 `@unchecked Sendable`。
public struct CapturedFrame: @unchecked Sendable {
    /// 整屏像素数据。宽高就是物理像素尺寸，不要用 `NSScreen` 推算。
    public var cgImage: CGImage

    /// 抓取来源显示器的 `CGDirectDisplayID`。多屏时用它把覆盖层窗口和帧对上。
    public var screenID: CGDirectDisplayID

    /// 该显示器在 AppKit 全局坐标里的 frame（逻辑点，左下原点）。
    public var logicalFrame: CGRect

    /// 物理像素 / 逻辑点的实测比值 = `CGFloat(cgImage.width) / logicalFrame.width`。
    /// Retina 是 2，但非整数缩放模式会是 1.5 之类，不要写死。
    public var scale: CGFloat

    public init(cgImage: CGImage, screenID: CGDirectDisplayID, logicalFrame: CGRect, scale: CGFloat) {
        self.cgImage = cgImage
        self.screenID = screenID
        self.logicalFrame = logicalFrame
        self.scale = scale
    }

    /// 物理像素尺寸，直接取自 `cgImage`。
    public var pixelSize: CGSize {
        CGSize(width: cgImage.width, height: cgImage.height)
    }

    /// 与本帧配套的坐标换算器。
    public var mapper: CoordinateMapper {
        CoordinateMapper(logicalFrame: logicalFrame, pixelSize: pixelSize, scale: scale)
    }
}
