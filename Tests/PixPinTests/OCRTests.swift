//
//  OCRTests.swift
//  PixPinTests
//
//  OCR 链路的单元测试。除了最后一个套件之外全部用造出来的张量 / 框数据，
//  不需要模型、不需要屏幕权限、不需要 ONNX Runtime。
//

import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import PixPin

// MARK: - Vatti 膨胀

@Suite("Vatti 膨胀")
struct UnclipTests {

    /// `delta = area * unclipRatio / perimeter`，圆角外扩，所以四条边应该正好外移 delta。
    @Test(
        "unclip 的膨胀量等于 area * ratio / perimeter",
        arguments: [
            (CGSize(width: 100, height: 20), Float(1.5)),
            (CGSize(width: 240, height: 48), Float(1.5)),
            (CGSize(width: 60, height: 60), Float(1.2)),
            (CGSize(width: 300, height: 16), Float(2.0))
        ]
    )
    func expansionMatchesFormula(size: CGSize, ratio: Float) throws {
        let rectangle = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: size.width, y: 0),
            CGPoint(x: size.width, y: size.height),
            CGPoint(x: 0, y: size.height)
        ]
        let area = Double(size.width * size.height)
        let perimeter = Double(2 * (size.width + size.height))
        let delta = area * Double(ratio) / perimeter

        let expanded = try PolygonOffset.unclip(polygon: rectangle, unclipRatio: ratio)
        let box = expanded.reduce(into: CGRect.null) { $0 = $0.union(CGRect(origin: $1, size: .zero)) }

        // Clipper2 的圆角是折线近似，顶点落在半径为 delta 的圆弧上，容差给 2%。
        let tolerance = max(0.5, delta * 0.02)
        #expect(abs(Double(box.minX) - (-delta)) < tolerance)
        #expect(abs(Double(box.minY) - (-delta)) < tolerance)
        #expect(abs(Double(box.maxX) - (Double(size.width) + delta)) < tolerance)
        #expect(abs(Double(box.maxY) - (Double(size.height) + delta)) < tolerance)
    }

    @Test("PolygonOffset 的面积与周长辅助函数")
    func areaAndPerimeter() {
        let square = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 10, y: 0),
            CGPoint(x: 10, y: 10),
            CGPoint(x: 0, y: 10)
        ]
        #expect(abs(abs(PolygonOffset.signedArea(square)) - 100) < 1e-9)
        #expect(abs(PolygonOffset.perimeter(square) - 40) < 1e-9)
    }

    @Test("退化多边形（面积为 0）抛错而不是返回垃圾")
    func degenerate() {
        let line = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 20, y: 0)]
        #expect(throws: PolygonOffsetError.self) {
            try PolygonOffset.unclip(polygon: line, unclipRatio: 1.5)
        }
    }
}

// MARK: - CTC 解码

@Suite("CTC 解码")
struct CTCDecodeTests {

    /// 类别表：0=blank, 1="A", 2="B", 3="你", 4="，", 5=" "
    private static let charset = ["", "A", "B", "你", "，", " "]

    /// 把一串类别下标铺成 one-hot 风格的 [T, C] 概率矩阵。
    private func probabilities(_ indices: [Int], classes: Int, peak: Float = 0.9) -> [Float] {
        var data = [Float](repeating: 0, count: indices.count * classes)
        let rest = (1 - peak) / Float(classes - 1)
        for (step, index) in indices.enumerated() {
            for klass in 0..<classes {
                data[step * classes + klass] = klass == index ? peak : rest
            }
        }
        return data
    }

    @Test("重复类别合并成一个字符，blank 被丢掉")
    func mergesRepeatsAndBlanks() {
        let decoder = CTCDecoder(charset: Self.charset)
        //  t:  0  1  2  3  4  5  6  7
        //      _  A  A  _  A  B  B  _
        let indices = [0, 1, 1, 0, 1, 2, 2, 0]
        let symbols = decoder.decode(
            probabilities: probabilities(indices, classes: Self.charset.count),
            steps: indices.count,
            classes: Self.charset.count
        )

        #expect(symbols.map(\.text) == ["A", "A", "B"])
        // 第一个 A 跨 t=1..2，blank 之后的 A 是新字符而不是延续。
        #expect(symbols[0].startStep == 1)
        #expect(symbols[0].endStep == 2)
        #expect(symbols[1].startStep == 4)
        #expect(symbols[1].endStep == 4)
        #expect(symbols[2].startStep == 5)
        #expect(symbols[2].endStep == 6)
    }

    @Test("blank 被跳过时相邻的同类别不会被误并")
    func blankSeparatesIdenticalClasses() {
        let decoder = CTCDecoder(charset: Self.charset)
        let indices = [1, 0, 1]
        let symbols = decoder.decode(
            probabilities: probabilities(indices, classes: Self.charset.count),
            steps: indices.count,
            classes: Self.charset.count
        )
        #expect(symbols.count == 2)
        #expect(symbols.allSatisfy { $0.text == "A" })
    }

    @Test("置信度取字符所占时间步里的峰值")
    func confidenceIsPeak() {
        let classes = Self.charset.count
        var data = [Float](repeating: 0.01, count: 3 * classes)
        data[0 * classes + 1] = 0.6
        data[1 * classes + 1] = 0.95
        data[2 * classes + 0] = 0.99
        let symbols = CTCDecoder(charset: Self.charset).decode(
            probabilities: data,
            steps: 3,
            classes: classes
        )
        #expect(symbols.count == 1)
        #expect(abs(symbols[0].confidence - 0.95) < 1e-6)
    }

    @Test("字典行号 = 类别下标 - 1，末位补空格")
    func charsetLayout() {
        let dictionary = ["你", "好", "A"]
        // PaddleOCR：['blank'] + dict + [' ']
        let decoder = CTCDecoder(dictionary: dictionary, classCount: dictionary.count + 2)
        #expect(decoder.charset[0] == "")
        #expect(decoder.charset[1] == "你")
        #expect(decoder.charset[3] == "A")
        #expect(decoder.charset[4] == " ")
    }

    @Test("blank 段里空格后验够高就补一个空格，哪怕 argmax 是 blank")
    func recoversSpaceFromPosterior() {
        // 类别表：0=blank, 1="A", 2="B", 3=" "
        let decoder = CTCDecoder(charset: ["", "A", "B", " "])
        let classes = 4

        func matrix(spacePeak: Float) -> [Float] {
            var data = [Float](repeating: 0.001, count: 5 * classes)
            data[0 * classes + 1] = 0.99                    // A
            data[1 * classes + 0] = 1 - spacePeak / 2       // blank 仍然赢
            data[1 * classes + 3] = spacePeak / 2
            data[2 * classes + 0] = 1 - spacePeak           // blank 仍然赢
            data[2 * classes + 3] = spacePeak
            data[3 * classes + 0] = 0.99
            data[4 * classes + 2] = 0.99                    // B
            return data
        }

        let withSpace = decoder.decode(probabilities: matrix(spacePeak: 0.35), steps: 5, classes: classes)
        #expect(withSpace.map(\.text) == ["A", " ", "B"])
        // 空格只占后验高于峰值一半的那几帧，也就是 t=1、2。
        #expect(withSpace[1].startStep == 1)
        #expect(withSpace[1].endStep == 2)

        // 后验太低（字母之间的正常间隙）就不补。
        let withoutSpace = decoder.decode(probabilities: matrix(spacePeak: 0.02), steps: 5, classes: classes)
        #expect(withoutSpace.map(\.text) == ["A", "B"])
    }

    @Test("行首行尾的空白不算分词点")
    func noLeadingOrTrailingSpace() {
        let decoder = CTCDecoder(charset: ["", "A", " "])
        let classes = 3
        var data = [Float](repeating: 0.001, count: 3 * classes)
        data[0 * classes + 0] = 0.6
        data[0 * classes + 2] = 0.4      // 行首空白，空格后验很高
        data[1 * classes + 1] = 0.99     // A
        data[2 * classes + 0] = 0.6
        data[2 * classes + 2] = 0.4      // 行尾空白
        #expect(decoder.decode(probabilities: data, steps: 3, classes: classes).map(\.text) == ["A"])
    }

    @Test("尖峰区间被摊开铺满整行，相邻热区首尾相接")
    func expandsPeaksToFillLine() {
        let symbols = [
            CTCSymbol(text: "A", confidence: 1, startStep: 2, endStep: 2),
            CTCSymbol(text: "B", confidence: 1, startStep: 6, endStep: 6),
            CTCSymbol(text: "C", confidence: 1, startStep: 10, endStep: 10)
        ]
        let spans = CTCDecoder.expandedSpans(symbols: symbols, steps: 12)
        #expect(spans.count == 3)
        // 首尾贴着行框两端。
        #expect(abs(spans[0].start) < 1e-12)
        #expect(abs(spans[2].end - 1) < 1e-12)
        // 中间的 blank 一人一半：A 的核心是 [2,3)，B 的是 [6,7)，分界线在 4.5。
        #expect(abs(spans[0].end - 4.5 / 12) < 1e-12)
        #expect(abs(spans[1].start - 4.5 / 12) < 1e-12)
        #expect(abs(spans[1].end - 8.5 / 12) < 1e-12)
        // 没有缝隙。
        for (left, right) in zip(spans, spans.dropFirst()) {
            #expect(abs(left.end - right.start) < 1e-12)
        }
    }

    @Test("时间步连成一片时，摊开前后的区间一致")
    func expansionIsIdentityForContiguousSymbols() {
        let symbols = (0..<4).map {
            CTCSymbol(text: "x", confidence: 1, startStep: $0, endStep: $0)
        }
        let spans = CTCDecoder.expandedSpans(symbols: symbols, steps: 4)
        for (index, span) in spans.enumerated() {
            let raw = CTCDecoder.horizontalSpan(
                startStep: index,
                endStep: index,
                steps: 4,
                width: 1
            )
            #expect(abs(span.start - raw.x0) < 1e-12)
            #expect(abs(span.end - raw.x1) < 1e-12)
        }
    }

    @Test("时间步映射到裁剪宽度：x0 = t0/T*W，x1 = (t1+1)/T*W")
    func timeStepToHorizontal() {
        let span = CTCDecoder.horizontalSpan(startStep: 2, endStep: 4, steps: 10, width: 320)
        #expect(abs(span.x0 - 64) < 1e-9)
        #expect(abs(span.x1 - 160) < 1e-9)

        // 最后一个时间步要正好铺到右边界。
        let tail = CTCDecoder.horizontalSpan(startStep: 9, endStep: 9, steps: 10, width: 320)
        #expect(abs(tail.x1 - 320) < 1e-9)
    }
}

// MARK: - 中英混排聚合

@Suite("中英混排聚合")
struct AggregationTests {

    /// "你好 PixPin 2026 测试" 的时间步布局，一个字符占一步。
    private func symbols(for text: String, startingAt offset: Int = 0) -> [CTCSymbol] {
        text.map { String($0) }.enumerated().map { index, character in
            CTCSymbol(
                text: character,
                confidence: 0.9,
                startStep: offset + index,
                endStep: offset + index
            )
        }
    }

    @Test("汉字逐字、英文成词、数字成词、空格只分词")
    func mixedScript() {
        let text = "你好 PixPin 2026 测试"
        let steps = text.count
        let (units, rebuilt) = CTCDecoder.aggregate(symbols: symbols(for: text), steps: steps)

        #expect(rebuilt == text)
        #expect(units.map(\.text) == ["你", "好", "PixPin", "2026", "测", "试"])
        #expect(units.map(\.kind) == [.ideograph, .ideograph, .word, .word, .ideograph, .ideograph])

        // 空格自己不生成热区：PixPin 结束于第 8 步（含），2026 从第 10 步开始。
        let pixpin = units[2]
        #expect(abs(pixpin.startFraction - 3.0 / Double(steps)) < 1e-9)
        #expect(abs(pixpin.endFraction - 9.0 / Double(steps)) < 1e-9)
        let digits = units[3]
        #expect(abs(digits.startFraction - 10.0 / Double(steps)) < 1e-9)
        #expect(abs(digits.endFraction - 14.0 / Double(steps)) < 1e-9)
    }

    @Test("标点独立成框，并且会切断单词")
    func punctuationBreaksWords() {
        let text = "Hi，world。"
        let (units, _) = CTCDecoder.aggregate(symbols: symbols(for: text), steps: text.count)
        #expect(units.map(\.text) == ["Hi", "，", "world", "。"])
        #expect(units.map(\.kind) == [.word, .punctuation, .word, .punctuation])
    }

    @Test("字母和数字连写算同一个单词")
    func alphanumericStaysTogether() {
        let (units, _) = CTCDecoder.aggregate(symbols: symbols(for: "PixPin2026"), steps: 10)
        #expect(units.count == 1)
        #expect(units[0].text == "PixPin2026")
        #expect(units[0].kind == .word)
    }

    @Test("单词的置信度是成员字符的均值")
    func wordConfidenceIsMean() {
        let pieces = [
            CTCSymbol(text: "A", confidence: 0.6, startStep: 0, endStep: 0),
            CTCSymbol(text: "B", confidence: 1.0, startStep: 1, endStep: 1)
        ]
        let (units, _) = CTCDecoder.aggregate(symbols: pieces, steps: 2)
        #expect(units.count == 1)
        #expect(abs(units[0].confidence - 0.8) < 1e-6)
    }

    @Test("字符归类")
    func characterClasses() {
        #expect(CharacterClass.isIdeograph("你".unicodeScalars.first!))
        #expect(CharacterClass.isIdeograph("あ".unicodeScalars.first!))
        #expect(!CharacterClass.isIdeograph("，".unicodeScalars.first!))
        #expect(CharacterClass.isWordPiece("Z".unicodeScalars.first!))
        #expect(CharacterClass.isWordPiece("7".unicodeScalars.first!))
        #expect(CharacterClass.isWordPiece("é".unicodeScalars.first!))
        #expect(!CharacterClass.isWordPiece("×".unicodeScalars.first!))
        #expect(CharacterClass.isSpace(" ".unicodeScalars.first!))
        #expect(CharacterClass.isSpace("\u{3000}".unicodeScalars.first!))
    }
}

// MARK: - 时间步 → 四点框

@Suite("字框几何")
struct QuadSliceTests {

    private let line = Quad(rect: CGRect(x: 100, y: 50, width: 200, height: 40))

    @Test("按归一化区间沿上下边插值切子框")
    func sliceHorizontal() {
        let slice = Geometry2D.slice(line, from: 0.25, to: 0.5)
        #expect(slice.topLeft == CGPoint(x: 150, y: 50))
        #expect(slice.topRight == CGPoint(x: 200, y: 50))
        #expect(slice.bottomRight == CGPoint(x: 200, y: 90))
        #expect(slice.bottomLeft == CGPoint(x: 150, y: 90))
    }

    @Test("倾斜行的子框贴着上下边走，不是轴对齐")
    func sliceRotated() {
        let tilted = Quad(
            topLeft: CGPoint(x: 0, y: 0),
            topRight: CGPoint(x: 100, y: 20),
            bottomRight: CGPoint(x: 100, y: 50),
            bottomLeft: CGPoint(x: 0, y: 30)
        )
        let slice = Geometry2D.slice(tilted, from: 0, to: 0.5)
        #expect(slice.topRight == CGPoint(x: 50, y: 10))
        #expect(slice.bottomRight == CGPoint(x: 50, y: 40))
    }

    @Test("180° 矫正过的行要把区间镜像回去，topLeft 仍是阅读方向的左上角")
    func sliceFlipped() {
        // 在倒置图上 [0, 0.25] 的字，在原图里落在右端，并且上下颠倒。
        let slice = Geometry2D.slice(line, from: 0, to: 0.25, flipped: true)
        #expect(slice.topLeft == CGPoint(x: 300, y: 90))
        #expect(slice.topRight == CGPoint(x: 250, y: 90))
        #expect(slice.bottomRight == CGPoint(x: 250, y: 50))
        #expect(slice.bottomLeft == CGPoint(x: 300, y: 50))
        // 镜像后仍然是一个合法的框，面积不变。
        #expect(slice.boundingBox == CGRect(x: 250, y: 50, width: 50, height: 40))
    }

    @Test("minAreaRect 找得到旋转矩形，orderedQuad 按左上→右上→右下→左下排")
    func minAreaRect() throws {
        // 45° 的正方形，边长 √2 * 10。
        let diamond = [
            CGPoint(x: 10, y: 0),
            CGPoint(x: 20, y: 10),
            CGPoint(x: 10, y: 20),
            CGPoint(x: 0, y: 10)
        ]
        let result = try #require(Geometry2D.minAreaRect(diamond))
        #expect(abs(result.minSide - sqrt(200)) < 1e-6)

        let quad = try #require(Geometry2D.orderedQuad(from: result.corners))
        #expect(quad.topLeft.x <= quad.topRight.x)
        #expect(quad.topLeft.y <= quad.bottomLeft.y)
        #expect(abs(quad.boundingBox.width - 20) < 1e-6)
        #expect(abs(quad.boundingBox.height - 20) < 1e-6)
    }

    @Test("轴对齐点集的 minAreaRect 就是它的包围盒")
    func minAreaRectAxisAligned() throws {
        let points = (0...10).flatMap { x in (0...4).map { CGPoint(x: Double($0 * 0 + x), y: Double($0)) } }
        let result = try #require(Geometry2D.minAreaRect(points))
        let quad = try #require(Geometry2D.orderedQuad(from: result.corners))
        #expect(abs(quad.boundingBox.width - 10) < 1e-6)
        #expect(abs(quad.boundingBox.height - 4) < 1e-6)
        #expect(abs(result.minSide - 4) < 1e-6)
    }
}

// MARK: - DB 后处理

@Suite("DB 后处理")
struct DBPostprocessTests {

    /// 造一张概率图，在给定矩形里填 `inside`，其余填 `outside`。
    private func probabilityMap(
        width: Int,
        height: Int,
        rects: [(CGRect, Float)],
        background: Float = 0.02
    ) -> [Float] {
        var map = [Float](repeating: background, count: width * height)
        for (rect, value) in rects {
            for y in Int(rect.minY)..<Int(rect.maxY) where y >= 0 && y < height {
                for x in Int(rect.minX)..<Int(rect.maxX) where x >= 0 && x < width {
                    map[y * width + x] = value
                }
            }
        }
        return map
    }

    @Test("两块高概率区域各出一个框，并按 unclip 膨胀")
    func findsTwoBoxes() throws {
        let width = 160
        let height = 80
        let map = probabilityMap(
            width: width,
            height: height,
            rects: [
                (CGRect(x: 10, y: 10, width: 60, height: 14), 0.95),
                (CGRect(x: 10, y: 50, width: 60, height: 14), 0.95)
            ]
        )
        let boxes = DBPostprocess(config: .default).boxes(
            from: map,
            mapWidth: width,
            mapHeight: height,
            targetSize: CGSize(width: width, height: height)
        )

        #expect(boxes.count == 2)
        for box in boxes {
            #expect(box.score > 0.9)
            // 原始 60×13 的连通域（像素中心算）膨胀后要明显变大。
            #expect(box.quad.boundingBox.width > 62)
            #expect(box.quad.boundingBox.height > 15)
        }
        let sorted = boxes.sorted { $0.quad.boundingBox.minY < $1.quad.boundingBox.minY }
        #expect(sorted[0].quad.boundingBox.minY < 10)
        #expect(sorted[1].quad.boundingBox.minY > 40)
    }

    @Test("框内均分低于 boxThresh 的候选被丢掉")
    func dropsLowScoreBoxes() {
        let width = 80
        let height = 40
        // 0.4 高于 thresh=0.3，能二值化出来，但低于 boxThresh=0.6。
        let map = probabilityMap(
            width: width,
            height: height,
            rects: [(CGRect(x: 10, y: 10, width: 40, height: 12), 0.4)]
        )
        let postprocess = DBPostprocess(config: .default)
        #expect(postprocess.boxes(
            from: map,
            mapWidth: width,
            mapHeight: height,
            targetSize: CGSize(width: width, height: height)
        ).isEmpty)

        // 把 boxThresh 降到 0.35 就能捞回来——计划里"漏字时降到 0.5"的调参方向。
        var relaxed = postprocess
        relaxed.boxThresh = 0.35
        #expect(!relaxed.boxes(
            from: map,
            mapWidth: width,
            mapHeight: height,
            targetSize: CGSize(width: width, height: height)
        ).isEmpty)
    }

    @Test("概率图尺寸和原图不同时，框按比例映射回去")
    func rescalesToTarget() throws {
        let width = 80
        let height = 40
        let map = probabilityMap(
            width: width,
            height: height,
            rects: [(CGRect(x: 20, y: 10, width: 40, height: 16), 0.95)]
        )
        let boxes = DBPostprocess(config: .default).boxes(
            from: map,
            mapWidth: width,
            mapHeight: height,
            targetSize: CGSize(width: 160, height: 80)
        )
        let box = try #require(boxes.first)
        // 2 倍放大，中心应该落在 (80, 36) 附近。
        #expect(abs(box.quad.center.x - 80) < 4)
        #expect(abs(box.quad.center.y - 36) < 4)
    }

    @Test("boxScore 只统计多边形内部的概率")
    func boxScoreMasksPolygon() {
        let width = 20
        let height = 20
        var map = [Float](repeating: 0, count: width * height)
        for y in 5..<15 {
            for x in 5..<15 { map[y * width + x] = 1 }
        }
        let postprocess = DBPostprocess(config: .default)
        let inside = postprocess.boxScore(
            probability: map,
            width: width,
            height: height,
            polygon: [
                CGPoint(x: 5, y: 5), CGPoint(x: 15, y: 5),
                CGPoint(x: 15, y: 15), CGPoint(x: 5, y: 15)
            ]
        )
        #expect(inside > 0.95)

        let outside = postprocess.boxScore(
            probability: map,
            width: width,
            height: height,
            polygon: [
                CGPoint(x: 0, y: 0), CGPoint(x: 4, y: 0),
                CGPoint(x: 4, y: 4), CGPoint(x: 0, y: 4)
            ]
        )
        #expect(outside < 0.01)
    }

    @Test("检测输入尺寸：长边压到 limitSideLen，两边补到 32 的倍数")
    func detectionInputSize() {
        let large = PPOCREngine.detectionInputSize(
            for: CGSize(width: 1920, height: 1080),
            limitSideLen: 960
        )
        #expect(large.width == 960)
        #expect(large.height == 544)
        #expect(large.width.isMultiple(of: 32))
        #expect(large.height.isMultiple(of: 32))

        // 小图不放大，只补齐到 32 的倍数。
        let small = PPOCREngine.detectionInputSize(
            for: CGSize(width: 100, height: 30),
            limitSideLen: 960
        )
        #expect(small.width == 96)
        #expect(small.height == 32)
    }
}

// MARK: - 行聚类与段落切分

@Suite("版面排序")
struct LayoutTests {

    private func line(_ text: String, x: Double, y: Double, width: Double, height: Double = 20) -> TextLine {
        let quad = Quad(rect: CGRect(x: x, y: y, width: width, height: height))
        let chars = text.map {
            CharBox(
                text: String($0),
                quad: quad,
                confidence: 0.9,
                kind: CharacterClass.isIdeograph($0.unicodeScalars.first!) ? .ideograph : .word
            )
        }
        return TextLine(chars: chars, quad: quad, text: text, confidence: 0.9)
    }

    @Test("垂直重叠超过较矮框一半的框归为同一行，行内按 x 排序")
    func clustersRows() {
        let analyzer = LayoutAnalyzer()
        let rows = analyzer.clusterRows([
            line("right", x: 200, y: 12, width: 60),
            line("left", x: 10, y: 10, width: 60),
            line("below", x: 10, y: 100, width: 60)
        ])

        #expect(rows.count == 2)
        #expect(rows[0].map(\.text) == ["left", "right"])
        #expect(rows[1].map(\.text) == ["below"])
    }

    @Test("同一行的英文片段并起来要补空格，汉字片段不补")
    func mergesRowSegments() {
        let analyzer = LayoutAnalyzer()
        let english = analyzer.merge(row: [
            line("Hello", x: 0, y: 0, width: 50),
            line("World", x: 60, y: 0, width: 50)
        ])
        #expect(english.text == "Hello World")

        let chinese = analyzer.merge(row: [
            line("你好", x: 0, y: 0, width: 40),
            line("世界", x: 50, y: 0, width: 40)
        ])
        #expect(chinese.text == "你好世界")
        #expect(chinese.quad.boundingBox == CGRect(x: 0, y: 0, width: 90, height: 20))
    }

    @Test("行间距大于中位行高的 0.8 倍就另起一段")
    func splitsParagraphs() {
        let analyzer = LayoutAnalyzer()
        // 行高 20，紧挨的两行间隔 4（< 16），第三行间隔 40（> 16）。
        let result = analyzer.layout(lines: [
            line("第一段第一行", x: 0, y: 0, width: 120),
            line("第一段第二行", x: 0, y: 24, width: 120),
            line("第二段", x: 0, y: 88, width: 60)
        ])

        #expect(result.paragraphs.count == 2)
        #expect(result.paragraphs[0].lines.count == 2)
        #expect(result.paragraphs[0].text == "第一段第一行\n第一段第二行")
        #expect(result.paragraphs[1].text == "第二段")
        #expect(result.plainText == "第一段第一行\n第一段第二行\n\n第二段")
    }

    @Test("allChars 的顺序与段落展开后的阅读顺序一致")
    func flattensInReadingOrder() {
        let result = LayoutAnalyzer().layout(lines: [
            line("丙", x: 0, y: 60, width: 20),
            line("乙", x: 40, y: 0, width: 20),
            line("甲", x: 0, y: 0, width: 20)
        ])
        #expect(result.allChars.map(\.text) == ["甲", "乙", "丙"])
    }

    @Test("空输入返回 OCRResult.empty")
    func emptyInput() {
        #expect(LayoutAnalyzer().layout(lines: []).isEmpty)
    }
}

// MARK: - 图像前处理

@Suite("图像前处理")
struct ImageOpsTests {

    @Test("透视裁正把旋转的区域摆正，尺寸按参数给定")
    func rectifySize() throws {
        let source = try #require(makeStripeImage(width: 64, height: 64))
        let quad = Quad(
            topLeft: CGPoint(x: 8, y: 8),
            topRight: CGPoint(x: 56, y: 16),
            bottomRight: CGPoint(x: 56, y: 40),
            bottomLeft: CGPoint(x: 8, y: 32)
        )
        let crop = try #require(ImageOps.rectify(source, quad: quad, width: 48, height: 24))
        #expect(crop.width == 48)
        #expect(crop.height == 24)
    }

    @Test("透视裁正取到的是框内的像素")
    func rectifyContent() throws {
        // 左半黑、右半白。取右半边应该得到全白。
        let source = try #require(makeHalfImage(width: 40, height: 20))
        let right = Quad(rect: CGRect(x: 20, y: 0, width: 20, height: 20))
        let crop = try #require(ImageOps.rectify(source, quad: right, width: 20, height: 20))
        let buffer = try #require(PixelBuffer(image: crop))
        // 跳过边界两列，避免插值带进来的过渡色。
        for y in 2..<18 {
            for x in 2..<18 {
                #expect(buffer.bytes[(y * 20 + x) * 4] > 200)
            }
        }
    }

    @Test("nchw 的归一化与通道布局")
    func normalization() throws {
        let image = try #require(makeHalfImage(width: 4, height: 2))
        let buffer = try #require(PixelBuffer(image: image))
        let tensor = buffer.nchw(mean: SIMD3<Float>(0.5, 0.5, 0.5), std: SIMD3<Float>(0.5, 0.5, 0.5))
        #expect(tensor.count == 3 * 4 * 2)
        // 左半黑 → (0/255 - 0.5)/0.5 = -1；右半白 → +1。
        #expect(abs(tensor[0] - (-1)) < 1e-5)
        #expect(abs(tensor[3] - 1) < 1e-5)
        // 第二个通道（G）从 plane 开始，布局是 NCHW 不是 NHWC。
        #expect(abs(tensor[8] - (-1)) < 1e-5)
    }

    @Test("Lanczos 放大按倍数改尺寸")
    func lanczos() throws {
        let image = try #require(makeStripeImage(width: 20, height: 10))
        let scaled = try #require(ImageOps.lanczosScale(image, factor: 3))
        #expect(scaled.width == 60)
        #expect(scaled.height == 30)
        // 倍数 ≤ 1 时原样返回。
        #expect(ImageOps.lanczosScale(image, factor: 1)?.width == 20)
    }

    @Test("旋转 180° 把左右对调")
    func rotate180() throws {
        let image = try #require(makeHalfImage(width: 20, height: 10))
        let rotated = try #require(ImageOps.rotate180(image))
        let buffer = try #require(PixelBuffer(image: rotated))
        // 原图左黑右白，转完应该左白右黑。
        #expect(buffer.bytes[(5 * 20 + 2) * 4] > 200)
        #expect(buffer.bytes[(5 * 20 + 17) * 4] < 60)
    }
}

// MARK: - 真模型自验（没有模型就跳过）

@Suite("PP-OCRv4 真模型", .enabled(if: RealModelFixture.isAvailable))
struct PPOCRRealModelTests {

    @Test("中英混排：文字正确、单字框对得上、英文聚合成词")
    func recognizesMixedScript() async throws {
        let bundle = try #require(RealModelFixture.bundle)
        let engine = try PPOCREngine(bundle: bundle)

        let padding = 16
        let sample = try #require(
            RealModelFixture.render(text: "你好 PixPin 2026 测试", fontSize: 56, padding: padding)
        )
        let result = try await engine.recognize(image: sample.image, padding: padding)

        #expect(!result.isEmpty)
        #expect(result.plainText == "你好 PixPin 2026 测试")

        let texts = result.allChars.map(\.text)
        #expect(texts == ["你", "好", "PixPin", "2026", "测", "试"])

        let kinds = result.allChars.map(\.kind)
        #expect(kinds == [.ideograph, .ideograph, .word, .word, .ideograph, .ideograph])

        // 坐标系：padding 已经减掉，所以框应该落在"画文字那块区域"里。
        // sample.textBounds 是去掉留白之后、文字真正占的矩形。
        for box in result.allChars {
            let rect = box.quad.boundingBox
            #expect(rect.minX > -8)
            #expect(rect.maxX < sample.textBounds.maxX + 8)
            #expect(rect.minY > -8)
            #expect(rect.maxY < sample.textBounds.maxY + 8)
        }

        // 热区按阅读顺序从左到右，且前一个的右边界不越过后一个的左边界。
        let rects = result.allChars.map(\.quad.boundingBox)
        for (left, right) in zip(rects, rects.dropFirst()) {
            #expect(left.minX < right.minX)
            #expect(left.maxX <= right.minX + 1)
        }

        // 汉字框大致是方的（宽高比 0.6~1.4），英文单词框明显更宽。
        for box in result.allChars where box.kind == .ideograph {
            let ratio = Double(box.quad.boundingBox.width / box.quad.boundingBox.height)
            #expect(ratio > 0.6 && ratio < 1.4)
        }
        let firstIdeograph = try #require(result.allChars.first { $0.kind == .ideograph })
        let firstWord = try #require(result.allChars.first { $0.kind == .word })
        #expect(firstWord.quad.boundingBox.width > firstIdeograph.quad.boundingBox.width * 2)

        // "你" 是第一个字，它的框应该从行首开始，宽度接近一个字高。
        #expect(firstIdeograph.text == "你")
        #expect(firstIdeograph.quad.boundingBox.minX < 12)
    }

    @Test("纯英文：按空格切成多个单词热区")
    func recognizesEnglishWords() async throws {
        let bundle = try #require(RealModelFixture.bundle)
        let engine = try PPOCREngine(bundle: bundle)
        let sample = try #require(RealModelFixture.render(text: "Hello World", fontSize: 56, padding: 16))
        let result = try await engine.recognize(image: sample.image, padding: 16)

        #expect(result.allChars.map(\.text) == ["Hello", "World"])
        #expect(result.allChars.allSatisfy { $0.kind == .word })
        #expect(result.plainText == "Hello World")
    }

    @Test("整块倒置的文本被 cls 转正，热区仍是阅读方向的左上原点")
    func recognizesUpsideDownText() async throws {
        let bundle = try #require(RealModelFixture.bundle)
        let engine = try PPOCREngine(bundle: bundle)

        let upright = try #require(RealModelFixture.render(text: "Hello World", fontSize: 56, padding: 16))
        let flipped = try #require(ImageOps.rotate180(upright.image))
        let result = try await engine.recognize(image: flipped, padding: 16)

        #expect(result.allChars.map(\.text) == ["Hello", "World"])

        // 契约里 topLeft 指的是**阅读方向**的左上角，不是包围盒的左上角。
        // 整页倒过来之后，阅读方向的左上角在屏幕上就落在右下，所以这两个不等号是反的。
        for box in result.allChars {
            #expect(box.quad.topLeft.y > box.quad.bottomLeft.y)
            #expect(box.quad.topLeft.x > box.quad.topRight.x)
            #expect(box.quad.textHeight > 10)
        }
        // 阅读顺序上 Hello 在 World 前面，但屏幕上它在右边。
        let hello = try #require(result.allChars.first)
        let world = try #require(result.allChars.last)
        #expect(hello.quad.center.x > world.quad.center.x)
    }

    @Test("行距正常的两行聚成一段，行序从上到下")
    func recognizesTwoLines() async throws {
        let bundle = try #require(RealModelFixture.bundle)
        let engine = try PPOCREngine(bundle: bundle)
        let sample = try #require(
            RealModelFixture.render(lines: ["第一行文字", "第二行文字"], fontSize: 48, padding: 16)
        )
        let result = try await engine.recognize(image: sample.image, padding: 16)

        #expect(result.paragraphs.count == 1)
        #expect(result.paragraphs[0].lines.count == 2)
        #expect(result.plainText == "第一行文字\n第二行文字")
        // 第二行整体在第一行下面。
        let first = result.paragraphs[0].lines[0].quad.boundingBox
        let second = result.paragraphs[0].lines[1].quad.boundingBox
        #expect(first.maxY <= second.minY + 2)
    }

    @Test("行距拉大到超过中位行高的 0.8 倍就切成两段")
    func splitsParagraphsOnWideGap() async throws {
        let bundle = try #require(RealModelFixture.bundle)
        let engine = try PPOCREngine(bundle: bundle)
        let sample = try #require(
            RealModelFixture.render(
                lines: ["第一行文字", "第二行文字"],
                fontSize: 48,
                padding: 16,
                extraLeading: 48
            )
        )
        let result = try await engine.recognize(image: sample.image, padding: 16)

        #expect(result.paragraphs.count == 2)
        #expect(result.plainText == "第一行文字\n\n第二行文字")
    }

    @Test("ONNX Runtime 自检通过")
    func preflight() throws {
        let description = try ORTRuntime.preflight()
        #expect(description.contains("ONNX Runtime"))
    }
}

// MARK: - Vision 备用引擎

// 每个用例都会拉起一次 `PixPin --vision-once`。Neural Engine 同时只吃得下一次
// 识别，套件里再并行渲染就会把子进程打成 e5rt，所以这里串行。
@Suite("Vision 引擎", .serialized)
struct VisionEngineTests {

    @Test("识别英文并按单词切热区")
    func recognizesEnglish() async throws {
        let sample = try #require(RealModelFixture.render(text: "Hello World", fontSize: 56, padding: 16))
        let result = try await VisionEngine().recognize(image: sample.image, padding: 16)

        #expect(result.plainText.contains("Hello"))
        #expect(result.allChars.contains { $0.text == "Hello" && $0.kind == .word })
        #expect(result.allChars.contains { $0.text == "World" && $0.kind == .word })

        // padding 已经减掉：框不会越过整图范围（左边界就是 -padding）。
        // Vision 的行框经常直接贴到图像边缘，比 PP-OCR 松得多，所以只校验不越界。
        for box in result.allChars {
            #expect(box.quad.boundingBox.minX >= -16)
            #expect(box.quad.boundingBox.maxX <= sample.textBounds.maxX + 16)
        }
    }

    @Test("中英混排：汉字逐字、英文成词")
    func recognizesMixedScript() async throws {
        let sample = try #require(
            RealModelFixture.render(text: "你好 PixPin 2026 测试", fontSize: 56, padding: 16)
        )
        let result = try await VisionEngine().recognize(image: sample.image, padding: 16)

        #expect(result.plainText == "你好 PixPin 2026 测试")
        #expect(result.allChars.map(\.text) == ["你", "好", "PixPin", "2026", "测", "试"])
        #expect(result.allChars.map(\.kind) == [
            .ideograph, .ideograph, .word, .word, .ideograph, .ideograph
        ])
        // Vision 的单字框是从整行框里按字符范围插值出来的，位置只能算近似，
        // 这里只校验顺序和大致落点，不像 PP-OCR 那样卡紧。
        let centers = result.allChars.map { Double($0.quad.center.x) }
        #expect(centers == centers.sorted())
    }

    @Test("空白图返回空结果而不抛错")
    func blankImage() async throws {
        let image = try #require(makeBlankImage(width: 64, height: 32))
        #expect(try await VisionEngine().recognize(image: image, padding: 0).isEmpty)
    }
}

@Suite("模型目录")
struct ModelBundleLocationTests {

    /// 从测试源文件向上找仓库根，不走 `ModelBundle` 自己的实现，避免和被测代码共用同一个 bug。
    private func repositoryRoot() -> URL? {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let manager = FileManager.default
        for _ in 0..<8 {
            if manager.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                return directory
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { return nil }
            directory = parent
        }
        return nil
    }

    @Test("从源码树定位仓库根 Models，不依赖工作目录")
    func findsRepositoryModelsFromSourceTree() throws {
        let root = try #require(repositoryRoot())
        let models = root.appendingPathComponent("Models").standardizedFileURL
        let candidates = ModelBundle.searchDirectories.map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        }
        #expect(candidates.contains(models.path))
        #expect(ModelBundle.unavailableReason.contains(models.path))

        let names = [
            ModelBundle.FileName.detection,
            ModelBundle.FileName.classification,
            ModelBundle.FileName.recognition,
            ModelBundle.FileName.dictionary,
        ]
        let installed = names.allSatisfy { name in
            FileManager.default.fileExists(atPath: models.appendingPathComponent(name).path)
        }
        guard installed else { return }

        let bundle = try #require(ModelBundle.locate(in: models.path))
        #expect(URL(fileURLWithPath: bundle.detection).lastPathComponent == ModelBundle.FileName.detection)
        #expect(URL(fileURLWithPath: bundle.recognition).lastPathComponent == ModelBundle.FileName.recognition)
        #expect(URL(fileURLWithPath: bundle.dictionary).lastPathComponent == ModelBundle.FileName.dictionary)
        #expect(
            URL(fileURLWithPath: bundle.classification ?? "").lastPathComponent
                == ModelBundle.FileName.classification
        )
    }

    @Test("临时目录里凑齐文件名就能定位，不读权重内容")
    func locatesBundleInTemporaryDirectory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PixPinModelBundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(ModelBundle.locate(in: directory.path) == nil)

        func touch(_ name: String) {
            FileManager.default.createFile(
                atPath: directory.appendingPathComponent(name).path,
                contents: Data()
            )
        }
        touch(ModelBundle.FileName.detection)
        touch(ModelBundle.FileName.recognition)
        touch(ModelBundle.FileName.dictionary)

        let partial = try #require(ModelBundle.locate(in: directory.path))
        #expect(partial.classification == nil)

        touch(ModelBundle.FileName.classification)
        let complete = try #require(ModelBundle.locate(in: directory.path))
        #expect(complete.detection.hasSuffix(ModelBundle.FileName.detection))
        #expect(complete.recognition.hasSuffix(ModelBundle.FileName.recognition))
        #expect(complete.dictionary.hasSuffix(ModelBundle.FileName.dictionary))
        #expect(complete.classification?.hasSuffix(ModelBundle.FileName.classification) == true)
    }
}

/// 真模型测试用到的夹具：定位模型、渲染测试图。
enum RealModelFixture {

    /// 四个模型文件都在、并且 ONNX Runtime 的 dylib 也能加载时才跑真模型用例。
    static let isAvailable: Bool = {
        guard bundle != nil else { return false }
        return (try? ORTRuntime.preflight()) != nil
    }()

    static let bundle: ModelBundle? = ModelBundle.locate()

    struct Sample {
        var image: CGImage
        /// 去掉四周留白之后，文字那块区域在"减完 padding"的坐标系里的矩形。
        var textBounds: CGRect
    }

    /// 用 CoreText 画一行黑字白底。字体挑 PingFang SC，中英文都能覆盖。
    static func render(text: String, fontSize: CGFloat, padding: Int) -> Sample? {
        render(lines: [text], fontSize: fontSize, padding: padding)
    }

    /// 多行版本。`extraLeading` 是在字体自带行高之外额外加的行距，用来制造段落间距。
    static func render(
        lines texts: [String],
        fontSize: CGFloat,
        padding: Int,
        extraLeading: CGFloat = 0
    ) -> Sample? {
        guard !texts.isEmpty else { return nil }
        let font = CTFontCreateWithName("PingFang SC" as CFString, fontSize, nil)

        let lines = texts.map { text -> CTLine in
            let attributed = NSAttributedString(
                string: text,
                attributes: [
                    kCTFontAttributeName as NSAttributedString.Key: font,
                    kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 0, alpha: 1)
                ]
            )
            return CTLineCreateWithAttributedString(attributed)
        }
        let bounds = lines.map { CTLineGetBoundsWithOptions($0, []) }
        let lineHeight = ceil(bounds.map(\.height).max() ?? 0)
        let leading = (texts.count > 1) ? ceil(extraLeading) : 0
        let textWidth = ceil(bounds.map(\.width).max() ?? 0)
        let textHeight = lineHeight * CGFloat(texts.count) + leading * CGFloat(texts.count - 1)
        guard textWidth > 0, textHeight > 0 else { return nil }

        let width = Int(textWidth) + 2 * padding
        let height = Int(textHeight) + 2 * padding
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        context.setAllowsAntialiasing(true)
        context.setShouldSmoothFonts(true)

        // CGContext 是 Y 向上的，所以第一行画在最上面 = y 最大处。
        for (index, line) in lines.enumerated() {
            let fromBottom = CGFloat(texts.count - 1 - index) * (lineHeight + leading)
            context.textPosition = CGPoint(
                x: CGFloat(padding),
                y: CGFloat(padding) + fromBottom - bounds[index].minY
            )
            CTLineDraw(line, context)
        }

        guard let image = context.makeImage() else { return nil }
        return Sample(
            image: image,
            textBounds: CGRect(x: 0, y: 0, width: textWidth, height: textHeight)
        )
    }
}

// MARK: - 辅助图像

/// 左半黑、右半白的 RGBA 图。
func makeHalfImage(width: Int, height: Int) -> CGImage? {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { return nil }
    context.setFillColor(gray: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: CGFloat(width) / 2, height: CGFloat(height)))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: CGFloat(width) / 2, y: 0, width: CGFloat(width) / 2, height: CGFloat(height)))
    return context.makeImage()
}

/// 横向条纹图，用来看缩放有没有真的发生。
func makeStripeImage(width: Int, height: Int) -> CGImage? {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { return nil }
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
    context.setFillColor(gray: 0, alpha: 1)
    for row in stride(from: 0, to: height, by: 4) {
        context.fill(CGRect(x: 0, y: CGFloat(row), width: CGFloat(width), height: 2))
    }
    return context.makeImage()
}
