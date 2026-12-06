//
//  LayoutAnalyzer.swift
//  PixPin
//
//  把一堆零散的检测行重组成「行 → 段落」，并产出可直接复制的文本。
//  计划「排版」一节的行为规格实现。
//

import CoreGraphics
import Foundation

/// 行聚类 + 段落切分。
struct LayoutAnalyzer: Sendable {

    /// 垂直重叠超过较矮框高度的这个比例，就算同一行。
    var sameLineOverlapRatio: Double = 0.5

    /// 行间距大于「中位行高 × 这个系数」就另起一段。
    var paragraphGapRatio: Double = 0.8

    init(sameLineOverlapRatio: Double = 0.5, paragraphGapRatio: Double = 0.8) {
        self.sameLineOverlapRatio = sameLineOverlapRatio
        self.paragraphGapRatio = paragraphGapRatio
    }

    /// 把检测行组织成最终结果。
    ///
    /// - Parameter lines: 每个检测框识别出的一行。坐标系任意，只要所有行一致即可
    ///   （调用方在这之前已经把 `cropPadding` 减掉了）。
    /// - Returns: 段落、扁平热区列表和全文。
    func layout(lines: [TextLine]) -> OCRResult {
        let usable = lines.filter { !$0.chars.isEmpty || !$0.text.isEmpty }
        guard !usable.isEmpty else { return .empty }

        let rows = clusterRows(usable).map(merge(row:))
        guard !rows.isEmpty else { return .empty }

        let medianHeight = median(rows.map { Double($0.quad.textHeight) })
        let gapLimit = medianHeight * paragraphGapRatio

        var paragraphs: [TextParagraph] = []
        var current: [TextLine] = []

        for row in rows {
            if let previous = current.last {
                let gap = Double(row.quad.boundingBox.minY) - Double(previous.quad.boundingBox.maxY)
                if gap > gapLimit {
                    paragraphs.append(makeParagraph(current))
                    current = []
                }
            }
            current.append(row)
        }
        if !current.isEmpty {
            paragraphs.append(makeParagraph(current))
        }

        let allChars = paragraphs.flatMap { $0.lines.flatMap(\.chars) }
        let plainText = paragraphs.map(\.text).joined(separator: "\n\n")
        return OCRResult(paragraphs: paragraphs, allChars: allChars, plainText: plainText)
    }

    // MARK: - 行聚类

    /// 按垂直重叠把检测行分组，组内按 x 从左到右排，组间按 y 从上到下排。
    func clusterRows(_ lines: [TextLine]) -> [[TextLine]] {
        let sorted = lines.sorted { $0.quad.boundingBox.midY < $1.quad.boundingBox.midY }
        var rows: [[TextLine]] = []

        for line in sorted {
            let box = line.quad.boundingBox
            var placed = false
            for index in rows.indices {
                let rowBox = rows[index].reduce(CGRect.null) { $0.union($1.quad.boundingBox) }
                let overlap = min(rowBox.maxY, box.maxY) - max(rowBox.minY, box.minY)
                let shorter = min(Double(rowBox.height), Double(box.height))
                if shorter > 0, Double(overlap) > shorter * sameLineOverlapRatio {
                    rows[index].append(line)
                    placed = true
                    break
                }
            }
            if !placed { rows.append([line]) }
        }

        return rows
            .map { $0.sorted { $0.quad.boundingBox.minX < $1.quad.boundingBox.minX } }
            .sorted { lhs, rhs in
                let left = lhs.reduce(CGRect.null) { $0.union($1.quad.boundingBox) }.midY
                let right = rhs.reduce(CGRect.null) { $0.union($1.quad.boundingBox) }.midY
                return left < right
            }
    }

    /// 把同一视觉行的若干检测框并成一条 ``TextLine``。
    ///
    /// 并行的两个框之间要不要补空格，看相邻处是不是都是拉丁字母 / 数字：
    /// "Hello" + "World" 要空格，"你好" + "世界" 不要。
    func merge(row: [TextLine]) -> TextLine {
        guard let first = row.first else {
            return TextLine(chars: [], quad: Quad(rect: .zero), text: "", confidence: 0)
        }
        guard row.count > 1 else { return first }

        var chars: [CharBox] = []
        var text = ""
        var weightedConfidence: Double = 0
        var weight: Double = 0

        for segment in row {
            if !text.isEmpty, needsSpace(between: text, and: segment.text) {
                text += " "
            }
            text += segment.text
            chars.append(contentsOf: segment.chars)
            let segmentWeight = Double(max(1, segment.chars.count))
            weightedConfidence += Double(segment.confidence) * segmentWeight
            weight += segmentWeight
        }

        let last = row[row.count - 1]
        let quad = Quad(
            topLeft: first.quad.topLeft,
            topRight: last.quad.topRight,
            bottomRight: last.quad.bottomRight,
            bottomLeft: first.quad.bottomLeft
        )
        return TextLine(
            chars: chars,
            quad: quad,
            text: text,
            confidence: weight > 0 ? Float(weightedConfidence / weight) : first.confidence
        )
    }

    // MARK: - 私有

    private func makeParagraph(_ lines: [TextLine]) -> TextParagraph {
        TextParagraph(lines: lines, text: lines.map(\.text).joined(separator: "\n"))
    }

    private func needsSpace(between left: String, and right: String) -> Bool {
        guard let tail = left.unicodeScalars.last, let head = right.unicodeScalars.first else {
            return false
        }
        if CharacterClass.isSpace(tail) || CharacterClass.isSpace(head) { return false }
        return CharacterClass.isWordPiece(tail) && CharacterClass.isWordPiece(head)
    }

    private func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }
}
