//
//  TextLayout.swift
//  PixPin
//
//  把 ``OCRResult`` 摊平成「逻辑坐标下按阅读顺序排好的热区数组」，
//  并提供命中测试、跨行连续划选、复制拼接。
//
//  这里是覆盖层里唯一有算法的部分，所以刻意写成不依赖 AppKit 的纯值类型，
//  单元测试全部用造出来的数据跑，不需要屏幕录制授权也不需要模型。
//

import CoreGraphics
import Foundation

// MARK: - 热区

/// 一个可命中的文本单元在**逻辑坐标**（AppKit 全局，左下原点、Y 向上）里的描述。
public struct TextHotZone: Sendable, Hashable {
    /// 文本内容，与 ``CharBox/text`` 相同。
    public var text: String

    /// 文本类别，决定双击粒度与复制时要不要补空格。
    public var kind: CharKind

    /// 逻辑坐标下的四点框。旋转文本的顶点顺序仍是「视觉左上 → 右上 → 右下 → 左下」。
    public var quad: Quad

    /// `quad` 的轴对齐包围盒，命中测试用它（预先算好，避免每次 mouseMoved 重算）。
    public var rect: CGRect

    /// 在 ``TextLayout/lines`` 里的下标。
    public var lineIndex: Int

    /// 在 ``OCRResult/paragraphs`` 里的下标。
    public var paragraphIndex: Int

    public init(
        text: String,
        kind: CharKind,
        quad: Quad,
        lineIndex: Int,
        paragraphIndex: Int
    ) {
        self.text = text
        self.kind = kind
        self.quad = quad
        self.rect = quad.boundingBox
        self.lineIndex = lineIndex
        self.paragraphIndex = paragraphIndex
    }
}

// MARK: - 版面

/// 逻辑坐标下的热区版面。
///
/// `zones` 是**阅读顺序**的扁平数组：段落顺序 → 段内行顺序 → 行内字顺序。
/// 跨行划选因此可以退化成「对 `zones` 取一段连续下标区间」，和网页里的选择语义一致
/// （不是矩形框选）。
public struct TextLayout: Sendable, Hashable {

    /// 一行文本在 `zones` 里占的区间。
    public struct Line: Sendable, Hashable {
        /// 行内热区在 ``TextLayout/zones`` 里的下标区间。
        public var range: Range<Int>

        /// 整行热区的逻辑包围盒。
        public var rect: CGRect

        /// 整行文本，直接取 ``TextLine/text``（整行被选中时原样复制，和引擎保持一致）。
        public var text: String

        /// 所属段落下标。
        public var paragraphIndex: Int

        public init(range: Range<Int>, rect: CGRect, text: String, paragraphIndex: Int) {
            self.range = range
            self.rect = rect
            self.text = text
            self.paragraphIndex = paragraphIndex
        }
    }

    public let zones: [TextHotZone]
    public let lines: [Line]

    /// 全文纯文本，`Shift+C` 复制的就是它。
    public let plainText: String

    public init(zones: [TextHotZone], lines: [Line], plainText: String) {
        self.zones = zones
        self.lines = lines
        self.plainText = plainText
    }

    /// 没有任何热区的版面。识别还没回来、或者选区里没文字时用它。
    public static let empty = TextLayout(zones: [], lines: [], plainText: "")

    public var isEmpty: Bool { zones.isEmpty }

    /// 热区总数。
    public var count: Int { zones.count }

    /// 全部热区的下标区间，`Cmd+A` 用。
    public var fullRange: ClosedRange<Int>? {
        zones.isEmpty ? nil : 0...(zones.count - 1)
    }

    // MARK: - 从识别结果构造

    /// 把识别结果换算到逻辑坐标。
    ///
    /// 两步平移：先加上选区原点，把引擎给的选区局部像素变成整屏像素，
    /// 再由 `mapper` 翻转 Y 轴、除以缩放比，变成 AppKit 全局逻辑点。
    ///
    /// - Parameters:
    ///   - result: 识别结果。``CharBox/quad`` 是**选区局部物理像素**，左上原点、Y 向下。
    ///   - mapper: 抓帧配套的换算器。
    ///   - selectionOrigin: 选区左上角在整屏物理像素里的位置，也就是上面那一步的平移量。
    public init(
        result: OCRResult,
        mapper: CoordinateMapper,
        selectionOrigin: CGPoint = .zero
    ) {
        var zones: [TextHotZone] = []
        var lines: [Line] = []
        zones.reserveCapacity(result.allChars.count)

        for spec in TextLayout.lineSpecs(of: result) {
            let lineIndex = lines.count
            let start = zones.count
            for char in spec.chars {
                let logical = mapper.pixelToLogical(
                    char.quad.translated(dx: selectionOrigin.x, dy: selectionOrigin.y)
                )
                zones.append(
                    TextHotZone(
                        text: char.text,
                        kind: char.kind,
                        quad: logical,
                        lineIndex: lineIndex,
                        paragraphIndex: spec.paragraphIndex
                    )
                )
            }
            guard zones.count > start else { continue }
            let rect = zones[start..<zones.count]
                .reduce(CGRect.null) { $0.union($1.rect) }
            lines.append(
                Line(
                    range: start..<zones.count,
                    rect: rect,
                    text: spec.text,
                    paragraphIndex: spec.paragraphIndex
                )
            )
        }

        self.zones = zones
        self.lines = lines
        self.plainText = result.plainText.isEmpty
            ? lines.enumerated().reduce(into: "") { text, pair in
                if pair.offset > 0 {
                    text += pair.element.paragraphIndex == lines[pair.offset - 1].paragraphIndex ? "\n" : "\n\n"
                }
                text += pair.element.text
            }
            : result.plainText
    }

    private struct LineSpec {
        var chars: [CharBox]
        var text: String
        var paragraphIndex: Int
    }

    /// 优先用 `paragraphs` 的行/段结构；引擎只填了 `allChars` 时退化成单行单段。
    private static func lineSpecs(of result: OCRResult) -> [LineSpec] {
        guard result.paragraphs.isEmpty else {
            var specs: [LineSpec] = []
            for (paragraphIndex, paragraph) in result.paragraphs.enumerated() {
                for line in paragraph.lines where !line.chars.isEmpty {
                    specs.append(
                        LineSpec(
                            chars: line.chars,
                            text: line.text.isEmpty ? joined(line.chars.map { ($0.text, $0.kind) }) : line.text,
                            paragraphIndex: paragraphIndex
                        )
                    )
                }
            }
            return specs
        }
        guard !result.allChars.isEmpty else { return [] }
        return [
            LineSpec(
                chars: result.allChars,
                text: joined(result.allChars.map { ($0.text, $0.kind) }),
                paragraphIndex: 0
            )
        ]
    }

    // MARK: - 命中测试

    /// 严格命中：逻辑点落在某个热区（四周放宽 `slop`）里。鼠标光标切 I-beam 用这个。
    ///
    /// 多个热区重叠时取中心最近的那个。
    public func hitZone(at point: CGPoint, slop: CGFloat = 0) -> Int? {
        var best: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, zone) in zones.enumerated() {
            let probe = slop > 0 ? zone.rect.insetBy(dx: -slop, dy: -slop) : zone.rect
            guard probe.contains(point) else { continue }
            let distance = hypot(point.x - zone.rect.midX, point.y - zone.rect.midY)
            if distance < bestDistance {
                bestDistance = distance
                best = index
            }
        }
        return best
    }

    /// 是否命中文字。
    public func containsText(at point: CGPoint, slop: CGFloat = 0) -> Bool {
        hitZone(at: point, slop: slop) != nil
    }

    /// 宽松命中：先找最近的行，再在行内找最近的字。
    ///
    /// 划选时鼠标经常落在字间空隙、行间空隙或行尾之外，这时要给出一个
    /// 「用户心里想的那个字」而不是放弃，否则拖拽会断续。
    public func nearestZone(to point: CGPoint) -> Int? {
        guard !zones.isEmpty else { return nil }
        if let hit = hitZone(at: point) { return hit }
        guard let lineIndex = nearestLine(to: point) else { return nil }

        let line = lines[lineIndex]
        guard !line.range.isEmpty else { return nil }
        if point.x <= line.rect.minX { return line.range.lowerBound }
        if point.x >= line.rect.maxX { return line.range.upperBound - 1 }

        var best = line.range.lowerBound
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for index in line.range {
            let rect = zones[index].rect
            let distance: CGFloat
            if point.x < rect.minX {
                distance = rect.minX - point.x
            } else if point.x > rect.maxX {
                distance = point.x - rect.maxX
            } else {
                distance = 0
            }
            if distance < bestDistance {
                bestDistance = distance
                best = index
            }
        }
        return best
    }

    /// 垂直距离优先、水平距离破平的最近行。
    public func nearestLine(to point: CGPoint) -> Int? {
        var best: Int?
        var bestScore = CGFloat.greatestFiniteMagnitude
        for (index, line) in lines.enumerated() where !line.range.isEmpty {
            let vertical: CGFloat
            if point.y < line.rect.minY {
                vertical = line.rect.minY - point.y
            } else if point.y > line.rect.maxY {
                vertical = point.y - line.rect.maxY
            } else {
                vertical = 0
            }
            let horizontal: CGFloat
            if point.x < line.rect.minX {
                horizontal = line.rect.minX - point.x
            } else if point.x > line.rect.maxX {
                horizontal = point.x - line.rect.maxX
            } else {
                horizontal = 0
            }
            // 垂直权重远大于水平：先锁定行，再在行内挑位置。
            let score = vertical * 10_000 + horizontal
            if score < bestScore {
                bestScore = score
                best = index
            }
        }
        return best
    }

    // MARK: - 划选

    /// 从 `from` 拖到 `to` 对应的连续热区区间（按阅读顺序，不是矩形框选）。
    ///
    /// 反向拖拽（从后往前）与正向等价。
    public func selectionRange(from: CGPoint, to: CGPoint) -> ClosedRange<Int>? {
        guard let anchor = nearestZone(to: from), let head = nearestZone(to: to) else { return nil }
        return min(anchor, head)...max(anchor, head)
    }

    /// 双击：选中命中的那一个热区（一个汉字、一个英文单词或一个标点）。
    public func zoneRange(at point: CGPoint, slop: CGFloat = 0) -> ClosedRange<Int>? {
        guard let index = hitZone(at: point, slop: slop) else { return nil }
        return index...index
    }

    /// 整行的热区区间。
    public func lineRange(_ lineIndex: Int) -> ClosedRange<Int>? {
        guard lines.indices.contains(lineIndex) else { return nil }
        let range = lines[lineIndex].range
        guard !range.isEmpty else { return nil }
        return range.lowerBound...(range.upperBound - 1)
    }

    /// 区间内每个热区的四点框，用于画高亮。
    public func quads(in range: ClosedRange<Int>) -> [Quad] {
        guard let clamped = clamp(range) else { return [] }
        return zones[clamped].map(\.quad)
    }

    // MARK: - 复制拼接

    /// 把一段热区区间拼成可复制的文本。
    ///
    /// 规则（与计划一致）：
    /// - 同一行内：``CharKind/ideograph`` 与 ``CharKind/punctuation`` 直接相连；
    ///   相邻两个 ``CharKind/word`` 之间补一个空格。
    /// - 整行被完整选中时直接用 ``TextLine/text``，保证和引擎自己的拼法一致。
    /// - 换行：同段落内 `\n`，跨段落 `\n\n`（与 ``OCRResult/plainText`` 的拼法相同，
    ///   所以全选的结果等于 `plainText`）。
    public func text(for range: ClosedRange<Int>) -> String {
        guard let clamped = clamp(range) else { return "" }

        var output = ""
        var previousLineIndex: Int?
        var cursor = clamped.lowerBound

        while cursor <= clamped.upperBound {
            let lineIndex = zones[cursor].lineIndex
            let line = lines[lineIndex]
            let lineEnd = min(clamped.upperBound, line.range.upperBound - 1)

            if let previous = previousLineIndex {
                let samePara = lines[previous].paragraphIndex == line.paragraphIndex
                output += samePara ? "\n" : "\n\n"
            }

            let coversWholeLine = cursor == line.range.lowerBound && lineEnd == line.range.upperBound - 1
            if coversWholeLine {
                output += line.text
            } else {
                output += TextLayout.joined(zones[cursor...lineEnd].map { ($0.text, $0.kind) })
            }

            previousLineIndex = lineIndex
            cursor = lineEnd + 1
        }
        return output
    }

    /// 按 ``CharKind`` 规则拼接同一行里的若干片段。
    static func joined(_ pieces: [(text: String, kind: CharKind)]) -> String {
        var output = ""
        var previousKind: CharKind?
        for piece in pieces {
            if previousKind == .word, piece.kind == .word { output += " " }
            output += piece.text
            previousKind = piece.kind
        }
        return output
    }

    // MARK: - 私有

    private func clamp(_ range: ClosedRange<Int>) -> ClosedRange<Int>? {
        guard !zones.isEmpty else { return nil }
        let lower = max(0, range.lowerBound)
        let upper = min(zones.count - 1, range.upperBound)
        guard lower <= upper else { return nil }
        return lower...upper
    }
}
