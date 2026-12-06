//
//  CTCDecoder.swift
//  PixPin
//
//  rec 模型的 [1, T, C] 概率矩阵 → 带时间步区间的字符序列 → 可命中的热区单元。
//
//  整个划词体验的核心就在这里：只有拿到每个字符在时间轴上的起止，
//  才能把它映回裁剪图的横向位置，进而得到单字 / 单词级别的四点框。
//

import CoreGraphics
import Foundation

/// CTC 贪心解码出来的一个字符，带它在时间轴上占据的闭区间 `[startStep, endStep]`。
struct CTCSymbol: Sendable, Hashable {
    var text: String
    var confidence: Float
    var startStep: Int
    var endStep: Int
}

/// 聚合后的一个热区单元：一个汉字、一个英文单词或一个标点。
///
/// `startFraction` / `endFraction` 是它在裁剪图宽度上的归一化区间，0...1。
struct TextUnit: Sendable, Hashable {
    var text: String
    var kind: CharKind
    var confidence: Float
    var startFraction: Double
    var endFraction: Double
}

/// PP-OCR 的 CTC 贪心解码器。
struct CTCDecoder: Sendable {

    /// 类别下标 → 字符。下标 0 固定是 blank，用空串表示。
    let charset: [String]

    /// blank 段里空格类别的后验峰值超过它，就认定那里真的有一个空格。
    ///
    /// CTC 在词间空白处几乎总是让 blank 赢——空格的概率质量被摊到好几帧上，
    /// 单帧永远顶不过 blank，于是贪心 argmax 会把 "Hello World" 读成 "HelloWorld"。
    /// 但空格类的后验并没有消失：实测词间空白的峰值在 0.1~0.4，而同一个单词内
    /// 字母之间的空白是 0.000，差了三个数量级。直接读这个后验比看 argmax 可靠得多。
    var spaceProbabilityThreshold: Float = 0.08

    /// 用字典文件的行和模型的类别数构造。
    ///
    /// PaddleOCR 的约定：`labels = ['blank'] + dict + [' ']`（`use_space_char=True`）。
    /// 也就是**字典行号 = 类别下标 - 1**，末尾多出来的类别是空格。
    /// 类别数比字典多出 2 个以上时，多余的填空串，解码时会被跳过。
    init(dictionary: [String], classCount: Int) {
        var charset = [""]
        charset.reserveCapacity(classCount)
        charset.append(contentsOf: dictionary)
        if charset.count < classCount {
            charset.append(" ")
        }
        while charset.count < classCount {
            charset.append("")
        }
        if charset.count > classCount {
            charset.removeLast(charset.count - classCount)
        }
        self.charset = charset
    }

    /// 直接给定完整类别表（下标 0 是 blank）。测试用。
    init(charset: [String]) {
        self.charset = charset
    }

    /// 空格在类别表里的下标；字典没带空格时是 nil。
    var spaceIndex: Int? { charset.firstIndex(of: " ") }

    /// 贪心解码一条 `[T, C]` 的概率矩阵。
    ///
    /// 主干规则和 PaddleOCR 的 `CTCLabelDecode` 一致：
    /// 逐时间步取 argmax，blank（下标 0）丢掉，和前一步相同的类别算同一个字符的延续。
    /// 字符的置信度取它所占时间步里的概率峰值。
    ///
    /// 在此之上多做一件事：两个字符之间的 blank 段里，如果空格类的后验峰值超过
    /// ``spaceProbabilityThreshold``，就补一个空格符号。理由见那个属性的注释。
    ///
    /// - Parameters:
    ///   - probabilities: 行主序的 `[T, C]`，已经过 softmax（PP-OCR 的导出模型自带）。
    ///   - steps: T。
    ///   - classes: C，必须等于 ``charset`` 的长度。
    func decode(probabilities: [Float], steps: Int, classes: Int) -> [CTCSymbol] {
        guard steps > 0, classes > 0, probabilities.count >= steps * classes else { return [] }

        let spaceIndex = self.spaceIndex
        var symbols: [CTCSymbol] = []
        var previousIndex = -1

        // 当前这段 blank 的起点，以及段内空格类后验的峰值。
        var blankRunStart = 0
        var blankSpacePeak: Float = 0

        func flushBlankRun(endingBefore step: Int) {
            defer { blankSpacePeak = 0 }
            // 只在两个字符之间补空格；行首行尾的空白不是分词点。
            guard let spaceIndex, !symbols.isEmpty else { return }
            guard blankSpacePeak >= spaceProbabilityThreshold, blankRunStart < step else { return }

            // 空格只占后验高于峰值一半的那几帧，剩下的空白留给两边的字符去分。
            let half = blankSpacePeak / 2
            var start = -1
            var end = -1
            for candidate in blankRunStart..<step
            where probabilities[candidate * classes + spaceIndex] >= half {
                if start < 0 { start = candidate }
                end = candidate
            }
            guard start >= 0 else { return }
            symbols.append(
                CTCSymbol(text: " ", confidence: blankSpacePeak, startStep: start, endStep: end)
            )
        }

        for step in 0..<steps {
            let base = step * classes
            var bestIndex = 0
            var bestProbability = probabilities[base]
            for index in 1..<classes where probabilities[base + index] > bestProbability {
                bestProbability = probabilities[base + index]
                bestIndex = index
            }

            defer { previousIndex = bestIndex }

            if bestIndex == 0 {
                if let spaceIndex {
                    blankSpacePeak = max(blankSpacePeak, probabilities[base + spaceIndex])
                }
                continue
            }

            if bestIndex == previousIndex, var last = symbols.last, last.endStep == step - 1 {
                // 同一个字符横跨多帧：延长区间，置信度取峰值。
                last.endStep = step
                last.confidence = max(last.confidence, bestProbability)
                symbols[symbols.count - 1] = last
                blankRunStart = step + 1
                continue
            }

            flushBlankRun(endingBefore: step)
            blankRunStart = step + 1

            let text = bestIndex < charset.count ? charset[bestIndex] : ""
            guard !text.isEmpty else { continue }
            symbols.append(
                CTCSymbol(text: text, confidence: bestProbability, startStep: step, endStep: step)
            )
        }

        return symbols
    }

    /// 时间步区间 → 裁剪图里的横向像素区间。
    ///
    /// 计划规定的均匀时间轴映射：`x0 = t_start / T * W`，`x1 = (t_end + 1) / T * W`。
    static func horizontalSpan(
        startStep: Int,
        endStep: Int,
        steps: Int,
        width: Double
    ) -> (x0: Double, x1: Double) {
        guard steps > 0 else { return (0, width) }
        let x0 = Double(startStep) / Double(steps) * width
        let x1 = Double(endStep + 1) / Double(steps) * width
        return (x0, x1)
    }

    /// 把尖峰状的时间步区间摊开，铺满整条文本框，返回归一化的 `[start, end]`。
    ///
    /// CTC 是尖峰输出：一个字通常只在 1~2 帧上冒头，其余帧全是 blank。
    /// 直接拿 ``horizontalSpan(startStep:endStep:steps:width:)`` 的结果当热区的话，
    /// 一个 56px 宽的汉字只会得到 8px 的框，鼠标根本点不中，拖拽划选还会漏缝。
    ///
    /// 这里保留那个公式算出的区间作为「核心区间」，再把相邻核心区间之间的 blank
    /// 一人一半分掉，首尾补到文本框两端。实测下来字框和字形能对上，
    /// 并且相邻热区首尾相接，拖过去不会有死区。
    static func expandedSpans(symbols: [CTCSymbol], steps: Int) -> [(start: Double, end: Double)] {
        guard steps > 0, !symbols.isEmpty else { return [] }
        let total = Double(steps)

        var spans: [(start: Double, end: Double)] = []
        spans.reserveCapacity(symbols.count)

        for index in symbols.indices {
            let start: Double
            if index == 0 {
                start = 0
            } else {
                start = (Double(symbols[index - 1].endStep + 1) + Double(symbols[index].startStep)) / 2
            }
            let end: Double
            if index == symbols.count - 1 {
                end = total
            } else {
                end = (Double(symbols[index].endStep + 1) + Double(symbols[index + 1].startStep)) / 2
            }
            spans.append((min(start, end) / total, max(start, end) / total))
        }
        return spans
    }

    /// 把解码出来的字符序列聚合成热区单元，并给出整行文本。
    ///
    /// 聚合规则（计划「识别与单字框」一节）：
    /// - 汉字 / 假名 / 谚文各自独立成框，`kind == .ideograph`；
    /// - 连续的拉丁字母或数字合并成一个完整单词，`kind == .word`；
    /// - 其余可见字符是标点，独立成框，`kind == .punctuation`；
    /// - 空格只用来切分单词，**不生成热区**，但会保留在整行文本里。
    ///
    /// - Parameter steps: 解码时用的 T，用来把时间步换算成归一化横向比例。
    static func aggregate(symbols: [CTCSymbol], steps: Int) -> (units: [TextUnit], text: String) {
        guard steps > 0, !symbols.isEmpty else { return ([], "") }
        let spans = expandedSpans(symbols: symbols, steps: steps)

        var units: [TextUnit] = []
        var text = ""

        var pendingWord = ""
        var pendingStart: Double = 0
        var pendingEnd: Double = 0
        var pendingConfidences: [Float] = []

        func flushWord() {
            guard !pendingWord.isEmpty else { return }
            let mean = pendingConfidences.reduce(0, +) / Float(pendingConfidences.count)
            units.append(
                TextUnit(
                    text: pendingWord,
                    kind: .word,
                    confidence: mean,
                    startFraction: pendingStart,
                    endFraction: pendingEnd
                )
            )
            pendingWord = ""
            pendingConfidences.removeAll(keepingCapacity: true)
        }

        for (index, symbol) in symbols.enumerated() {
            text += symbol.text
            guard let scalar = symbol.text.unicodeScalars.first else { continue }
            let span = spans[index]

            if CharacterClass.isSpace(scalar) {
                flushWord()
                continue
            }

            if CharacterClass.isWordPiece(scalar) {
                if pendingWord.isEmpty {
                    pendingStart = span.start
                    pendingWord = symbol.text
                } else {
                    pendingWord += symbol.text
                }
                pendingEnd = span.end
                pendingConfidences.append(symbol.confidence)
                continue
            }

            flushWord()
            units.append(
                TextUnit(
                    text: symbol.text,
                    kind: CharacterClass.isIdeograph(scalar) ? .ideograph : .punctuation,
                    confidence: symbol.confidence,
                    startFraction: span.start,
                    endFraction: span.end
                )
            )
        }
        flushWord()

        return (units, text)
    }
}

/// 字符归类。只看首个 Unicode 标量——字典里的条目都是单字符。
enum CharacterClass {

    /// 空格类：ASCII 空格、不换行空格、全角空格。
    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\u{00A0}" || scalar == "\u{3000}" || scalar == "\t"
    }

    /// 表意文字：CJK 统一表意及扩展、兼容表意、假名、谚文。这些一字一框。
    static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF,     // 平假名 / 片假名
             0x3400...0x4DBF,     // CJK 扩展 A
             0x4E00...0x9FFF,     // CJK 统一表意
             0xAC00...0xD7AF,     // 谚文音节
             0xF900...0xFAFF,     // CJK 兼容表意
             0x20000...0x2FA1F:   // CJK 扩展 B~F
            return true
        default:
            return false
        }
    }

    /// 可以并进一个单词的字符：拉丁字母（含带变音符号的）和阿拉伯数字。
    static func isWordPiece(_ scalar: Unicode.Scalar) -> Bool {
        // 0xD7 是乘号、0xF7 是除号，夹在拉丁补充区里但不是字母。
        if scalar.value == 0x00D7 || scalar.value == 0x00F7 { return false }
        switch scalar.value {
        case 0x30...0x39,         // 0-9
             0x41...0x5A,         // A-Z
             0x61...0x7A,         // a-z
             0x00C0...0x024F,     // 拉丁补充 / 扩展 A、B
             0x1E00...0x1EFF:     // 拉丁扩展附加
            return true
        default:
            return false
        }
    }
}
