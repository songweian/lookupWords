//
//  EndToEndTests.swift
//  PixPinTests
//
//  整条链路的联调用例：造一张模拟「整屏」的图 → 选区裁剪 → OCRScheduler 异步识别
//  → TextLayout 换算热区 → 模拟拖拽划选 → 写剪贴板。
//
//  **不需要屏幕录制授权**：`CapturedFrame` 由 CoreGraphics 画出来的图直接构造，
//  绕开 ScreenCaptureKit。唯一没覆盖的是 `ScreenGrabber` 本身和 AppKit 的鼠标事件派发。
//
//  重点验证的是坐标契约：选区原点非零、缩放不是 1 的时候，
//  热区必须落在屏幕上文字真正所在的位置。
//

import AppKit
import CoreGraphics
import Testing

@testable import PixPin

// MARK: - 不依赖模型的整链路

@Suite("端到端 · 模拟屏幕 → 划选 → 复制")
struct EndToEndPipelineTests {

    /// 2x Retina：1512×982 逻辑点铺在 3024×1964 像素上。
    private static let logicalFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private static let pixelSize = CGSize(width: 3024, height: 1964)

    /// 画在「整屏」上的黑块，整屏物理像素、左上原点。两行，行距 20px 小于
    /// 0.8 × 行高 40px，所以应当聚成一段。
    private static let blocks: [[(text: String, rect: CGRect)]] = [
        [
            ("你", CGRect(x: 640, y: 430, width: 40, height: 40)),
            ("好", CGRect(x: 690, y: 430, width: 40, height: 40)),
            ("世", CGRect(x: 740, y: 430, width: 40, height: 40)),
            ("界", CGRect(x: 790, y: 430, width: 40, height: 40))
        ],
        [
            ("Hello", CGRect(x: 640, y: 490, width: 110, height: 40)),
            ("World", CGRect(x: 770, y: 490, width: 110, height: 40))
        ]
    ]

    /// 选区原点两个分量都非零，这正是启发式判别会猜错的场景。
    private static let selection = CGRect(x: 600, y: 400, width: 300, height: 160)

    private func makeFrame() throws -> CapturedFrame {
        let image = try #require(
            makeBlockScreen(pixelSize: Self.pixelSize, blocks: Self.blocks.flatMap { $0.map(\.rect) })
        )
        return CapturedFrame(
            cgImage: image,
            screenID: 1,
            logicalFrame: Self.logicalFrame,
            scale: 2
        )
    }

    /// 整屏物理像素 → AppKit 全局逻辑点。测试里用它独立算出「鼠标该压在哪」，
    /// 而不是从 `layout` 自己的热区反推，否则整体偏移的 bug 会被一起带过去。
    private func logical(_ frame: CapturedFrame, _ point: CGPoint) -> CGPoint {
        frame.mapper.pixelToLogical(point)
    }

    private func engine() -> BlockOCREngine {
        BlockOCREngine(lines: Self.blocks.map { $0.map(\.text) })
    }

    @Test("裁剪几何：选区被原样保留，四周加满 16px 留白")
    func cropGeometry() throws {
        let frame = try makeFrame()
        let crop = try #require(
            SelectionCrop.make(frame: frame, selection: Self.selection, padding: DetectionConfig.default.cropPadding)
        )
        #expect(crop.padding == 16)
        #expect(crop.selection == Self.selection)
        #expect(crop.image.width == 332)
        #expect(crop.image.height == 192)
    }

    @Test("走完整条链路：热区落在屏幕上文字真正所在的位置")
    func hotZonesLandOnScreenText() async throws {
        let frame = try makeFrame()
        let crop = try #require(
            SelectionCrop.make(frame: frame, selection: Self.selection, padding: DetectionConfig.default.cropPadding)
        )

        // 经调度器跑一遍，顺便验证 generation 与投递。
        let scheduler = OCRScheduler(engine: engine())
        let stream = await scheduler.deliveries()
        let generation = await scheduler.submit(image: crop.image, padding: crop.padding)

        var iterator = stream.makeAsyncIterator()
        let delivery = try #require(await iterator.next())
        #expect(delivery.generation == generation)
        guard case .success(let result) = delivery.outcome else {
            Issue.record("期望识别成功，实际 \(delivery.outcome)")
            return
        }
        await scheduler.finish()

        // 引擎返回的是选区局部像素：第一个字画在整屏 (640, 430)，选区原点 (600, 400)。
        let first = try #require(result.allChars.first)
        #expect(abs(first.quad.boundingBox.minX - 40) < 1.5)
        #expect(abs(first.quad.boundingBox.minY - 30) < 1.5)

        let layout = TextLayout(
            result: result,
            mapper: frame.mapper,
            selectionOrigin: crop.selection.origin
        )
        #expect(layout.count == 6)
        #expect(layout.lines.count == 2)
        #expect(layout.plainText == "你好世界\nHello World")

        // 每个热区都要盖住它那块黑块在逻辑坐标里的位置。
        for (index, block) in Self.blocks.flatMap({ $0 }).enumerated() {
            let expected = frame.mapper.pixelToLogical(block.rect)
            let actual = layout.zones[index].rect
            #expect(layout.zones[index].text == block.text)
            #expect(abs(actual.minX - expected.minX) < 1.5)
            #expect(abs(actual.minY - expected.minY) < 1.5)
            #expect(abs(actual.width - expected.width) < 1.5)
            #expect(abs(actual.height - expected.height) < 1.5)
        }

        // 2x 缩放：40 物理像素宽的汉字在逻辑坐标里只有 20 点。
        #expect(abs(layout.zones[0].rect.width - 20) < 1.5)
    }

    @Test("模拟拖拽划选跨行，复制出来的文本与剪贴板一致")
    func dragSelectAndCopy() async throws {
        let frame = try makeFrame()
        let layout = try await makeLayout(frame: frame)

        // 鼠标压在「世」的中心：整屏像素 (760, 450)。
        let fromPixel = CGPoint(x: 760, y: 450)
        // 拖到「Hello」的中心：整屏像素 (695, 510)。
        let toPixel = CGPoint(x: 695, y: 510)

        #expect(layout.hitZone(at: logical(frame, fromPixel)) == 2)
        #expect(layout.hitZone(at: logical(frame, toPixel)) == 4)

        let range = try #require(
            layout.selectionRange(from: logical(frame, fromPixel), to: logical(frame, toPixel))
        )
        #expect(range == 2...4)

        let text = layout.text(for: range)
        #expect(text == "世界\nHello")

        // 复制走的是 ⌘C 那条真实路径，只是写进一个独立的剪贴板，不动用户的。
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pixpin.tests.copy"))
        #expect(Clipboard.write(text, to: pasteboard))
        #expect(pasteboard.string(forType: .string) == text)

        // ⇧C 复制全部。
        #expect(Clipboard.write(layout.plainText, to: pasteboard))
        #expect(pasteboard.string(forType: .string) == "你好世界\nHello World")
    }

    @Test("双击选中一个单元；行间空隙不命中但能落到最近的字")
    func doubleClickAndLooseHit() async throws {
        let frame = try makeFrame()
        let layout = try await makeLayout(frame: frame)

        // 「World」中心：整屏像素 (825, 510)。
        #expect(layout.zoneRange(at: logical(frame, CGPoint(x: 825, y: 510))) == 5...5)
        #expect(layout.text(for: 5...5) == "World")

        // 两行之间的空白（像素 y = 480）不算命中，但宽松命中要落到上面那行。
        let gap = logical(frame, CGPoint(x: 760, y: 480))
        #expect(layout.hitZone(at: gap) == nil)
        #expect(layout.nearestZone(to: gap) == 2)
    }

    @Test("漏掉选区原点的话热区会整体偏出去——这就是契约要显式传的原因")
    func missingSelectionOriginIsDetectable() async throws {
        let frame = try makeFrame()
        let result = try await engine().recognize(
            image: try #require(
                SelectionCrop.make(frame: frame, selection: Self.selection, padding: 16)
            ).image,
            padding: 16
        )

        let wrong = TextLayout(result: result, mapper: frame.mapper)
        // 选区原点是 (600, 400) 物理像素 = (300, 200) 逻辑点，整体偏这么多。
        #expect(wrong.hitZone(at: logical(frame, CGPoint(x: 760, y: 450))) == nil)
        let shifted = logical(frame, CGPoint(x: 760 - 600, y: 450 - 400))
        #expect(wrong.hitZone(at: shifted) == 2)
    }

    private func makeLayout(frame: CapturedFrame) async throws -> TextLayout {
        let crop = try #require(SelectionCrop.make(frame: frame, selection: Self.selection, padding: 16))
        let result = try await engine().recognize(image: crop.image, padding: crop.padding)
        return TextLayout(result: result, mapper: frame.mapper, selectionOrigin: crop.selection.origin)
    }
}

// MARK: - 真模型整链路

@Suite("端到端 · 真模型", .enabled(if: RealModelFixture.isAvailable))
struct EndToEndRealModelTests {

    private static let logicalFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private static let pixelSize = CGSize(width: 3024, height: 1964)

    /// 文字贴在整屏的这个像素位置，两个分量都非零。
    private static let textOrigin = CGPoint(x: 712, y: 528)

    private struct Scene {
        var frame: CapturedFrame
        var crop: SelectionCrop
        /// 渲染出来的文字块在整屏像素里占的矩形，含字体自带的上下留白。
        var textPixelRect: CGRect
        /// 真正有墨迹的那块整屏像素矩形。用它卡热区位置比 `textPixelRect` 紧得多。
        var inkPixelRect: CGRect
    }

    /// 把渲染好的文字贴进一张 3024×1964 的白底「整屏」，再按选区裁出来。
    private func makeScene(lines: [String], fontSize: CGFloat) throws -> Scene {
        let sample = try #require(RealModelFixture.render(lines: lines, fontSize: fontSize, padding: 0))
        let screen = try #require(
            makeScreenImage(pixelSize: Self.pixelSize, content: sample.image, atPixelOrigin: Self.textOrigin)
        )
        let frame = CapturedFrame(cgImage: screen, screenID: 1, logicalFrame: Self.logicalFrame, scale: 2)

        let textRect = CGRect(
            origin: Self.textOrigin,
            size: CGSize(width: sample.image.width, height: sample.image.height)
        )
        let crop = try #require(
            SelectionCrop.make(frame: frame, selection: textRect.insetBy(dx: -24, dy: -24), padding: 16)
        )
        let ink = try #require(darkPixelBounds(of: sample.image))
        return Scene(
            frame: frame,
            crop: crop,
            textPixelRect: textRect,
            inkPixelRect: ink.offsetBy(dx: Self.textOrigin.x, dy: Self.textOrigin.y)
        )
    }

    @Test("抓帧 → 选区 → PP-OCRv4 → 热区 → 划选 → 复制")
    func fullPipeline() async throws {
        let scene = try makeScene(lines: ["你好 PixPin 2026 测试"], fontSize: 48)
        let engine = try PPOCREngine(bundle: try #require(RealModelFixture.bundle))

        let scheduler = OCRScheduler(engine: engine)
        let stream = await scheduler.deliveries()
        await scheduler.submit(image: scene.crop.image, padding: scene.crop.padding)

        var iterator = stream.makeAsyncIterator()
        let delivery = try #require(await iterator.next())
        guard case .success(let result) = delivery.outcome else {
            Issue.record("期望识别成功，实际 \(delivery.outcome)")
            return
        }
        await scheduler.finish()

        let layout = TextLayout(
            result: result,
            mapper: scene.frame.mapper,
            selectionOrigin: scene.crop.selection.origin
        )
        #expect(layout.plainText == "你好 PixPin 2026 测试")
        #expect(layout.zones.map(\.text) == ["你", "好", "PixPin", "2026", "测", "试"])

        // 热区必须落在文字真正占的那块屏幕区域里（逻辑坐标），而不是选区左上角或屏幕原点。
        let textLogical = scene.frame.mapper.pixelToLogical(scene.textPixelRect)
        let expected = textLogical.insetBy(dx: -8, dy: -8)
        for zone in layout.zones {
            #expect(expected.contains(zone.rect.origin))
            #expect(expected.contains(CGPoint(x: zone.rect.maxX, y: zone.rect.maxY)))
        }

        // 热区对的是检测框，不是 CoreText 的排版框。PingFang 的 ascent 在字形上方
        // 留出没有墨水的空白，DB 框再经 unclip 向外扩一点，所以和墨迹包围盒会差几个逻辑点。
        // 2x 下 4 个逻辑点 = 8 个物理像素。真坐标 bug 落不进这个容差：
        // 留白被减两次是 16px = 8 逻辑点，Y 翻转或漏加选区原点会差出上百点。
        // 这里比的是墨迹（maxY 是逻辑坐标里的上沿），不是含 ascent 的 textPixelRect。
        let hull = layout.zones.reduce(CGRect.null) { $0.union($1.rect) }
        let ink = scene.frame.mapper.pixelToLogical(scene.inkPixelRect)
        #expect(abs(hull.minX - ink.minX) < 4)
        #expect(abs(hull.maxY - ink.maxY) < 4)

        // 用「第一个字的屏幕像素位置」独立算出的鼠标点必须命中第一个热区。
        let firstGlyph = CGPoint(
            x: Self.textOrigin.x + layout.zones[0].rect.width,
            y: Self.textOrigin.y + scene.textPixelRect.height / 2
        )
        #expect(layout.hitZone(at: scene.frame.mapper.pixelToLogical(firstGlyph), slop: 2) == 0)

        // 从「好」拖到「2026」：阅读顺序上的连续区间。
        let range = try #require(
            layout.selectionRange(from: layout.zones[1].quad.center, to: layout.zones[3].quad.center)
        )
        #expect(range == 1...3)
        // 部分选中按计划的拼接规则走：汉字直接相连，相邻单词之间才补空格。
        // 空格自己不是热区，所以「好」和「PixPin」之间的那个空格不会被复制出来。
        let text = layout.text(for: range)
        #expect(text == "好PixPin 2026")

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pixpin.tests.realmodel"))
        #expect(Clipboard.write(text, to: pasteboard))
        #expect(pasteboard.string(forType: .string) == text)
    }

    @Test("多行：行序从上到下，热区的逻辑 Y 随行号递减")
    func multiLineOrdering() async throws {
        let scene = try makeScene(lines: ["第一行文字", "第二行文字"], fontSize: 44)
        let engine = try PPOCREngine(bundle: try #require(RealModelFixture.bundle))
        let result = try await engine.recognize(image: scene.crop.image, padding: scene.crop.padding)

        let layout = TextLayout(
            result: result,
            mapper: scene.frame.mapper,
            selectionOrigin: scene.crop.selection.origin
        )
        #expect(layout.plainText == "第一行文字\n第二行文字")
        #expect(layout.lines.count == 2)
        // 逻辑坐标 Y 向上：第二行在屏幕下方，所以它的 Y 更小。
        #expect(layout.lines[0].rect.minY > layout.lines[1].rect.maxY)

        let all = try #require(layout.fullRange)
        #expect(layout.text(for: all) == "第一行文字\n第二行文字")
    }
}

// MARK: - 测试用引擎

/// 不依赖模型的 ``OCREngine``：把图里的黑色方块当成一个个「字」。
///
/// 它严格按契约行事——先在**传入图像**的像素坐标里找块，返回前减掉 `padding`，
/// 所以「留白减两次」「忘了减留白」这类错误会被如实放大到热区位置上。
struct BlockOCREngine: OCREngine {

    /// 每行每块的文本，按阅读顺序给。行数、块数要和图里画的对得上。
    let lines: [[String]]

    func recognize(image: CGImage, padding: Int) async throws -> OCRResult {
        guard let buffer = PixelBuffer(image: image) else { return .empty }
        let rows = Self.rows(of: Self.darkBlobs(in: buffer))
        guard rows.count == lines.count else { return .empty }

        let shift = -CGFloat(padding)
        let textLines = zip(rows, lines).map { boxes, texts -> TextLine in
            let chars = zip(boxes, texts).map { box, text in
                CharBox(
                    text: text,
                    quad: Quad(rect: box).translated(dx: shift, dy: shift),
                    confidence: 1,
                    kind: Self.kind(of: text)
                )
            }
            let hull = boxes.reduce(CGRect.null) { $0.union($1) }
            return TextLine(
                chars: chars,
                quad: Quad(rect: hull).translated(dx: shift, dy: shift),
                text: TextLayout.joined(chars.map { ($0.text, $0.kind) }),
                confidence: 1
            )
        }
        return LayoutAnalyzer().layout(lines: textLines)
    }

    private static func kind(of text: String) -> CharKind {
        guard let scalar = text.unicodeScalars.first else { return .punctuation }
        if CharacterClass.isIdeograph(scalar) { return .ideograph }
        return CharacterClass.isWordPiece(scalar) ? .word : .punctuation
    }

    /// 四连通洪水填充找出所有深色连通域的外接矩形（图像像素，左上原点）。
    private static func darkBlobs(in buffer: PixelBuffer) -> [CGRect] {
        let width = buffer.width
        let height = buffer.height
        var visited = [Bool](repeating: false, count: width * height)
        var blobs: [CGRect] = []

        func isDark(_ index: Int) -> Bool { buffer.bytes[index * 4] < 128 }

        for seed in 0..<(width * height) where !visited[seed] && isDark(seed) {
            visited[seed] = true
            var stack = [seed]
            var minX = width, maxX = 0, minY = height, maxY = 0

            while let current = stack.popLast() {
                let x = current % width
                let y = current / width
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)

                if x > 0 { push(current - 1) }
                if x < width - 1 { push(current + 1) }
                if y > 0 { push(current - width) }
                if y < height - 1 { push(current + width) }
            }

            func push(_ index: Int) {
                guard !visited[index], isDark(index) else { return }
                visited[index] = true
                stack.append(index)
            }

            blobs.append(
                CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            )
        }
        return blobs
    }

    /// 垂直重叠超过较矮框一半的归为同一行；行内按 x 排，行间按 y 排。
    private static func rows(of blobs: [CGRect]) -> [[CGRect]] {
        var rows: [[CGRect]] = []
        for blob in blobs.sorted(by: { $0.midY < $1.midY }) {
            if let index = rows.indices.first(where: { index in
                let hull = rows[index].reduce(CGRect.null) { $0.union($1) }
                let overlap = min(hull.maxY, blob.maxY) - max(hull.minY, blob.minY)
                return overlap > min(hull.height, blob.height) / 2
            }) {
                rows[index].append(blob)
            } else {
                rows.append([blob])
            }
        }
        return rows.map { $0.sorted { $0.minX < $1.minX } }
    }
}

// MARK: - 辅助图像

/// 白底「整屏」图，在给定的**像素**矩形（左上原点）里填黑块。
func makeBlockScreen(pixelSize: CGSize, blocks: [CGRect]) -> CGImage? {
    let width = Int(pixelSize.width)
    let height = Int(pixelSize.height)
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
    context.fill(CGRect(x: 0, y: 0, width: pixelSize.width, height: pixelSize.height))
    context.setFillColor(gray: 0, alpha: 1)
    // CGContext 是 Y 向上的，像素矩形的 minY 对应上边。
    for block in blocks {
        context.fill(
            CGRect(x: block.minX, y: pixelSize.height - block.maxY, width: block.width, height: block.height)
        )
    }
    return context.makeImage()
}

/// 图里所有深色像素的外接矩形（图像像素，左上原点）。整张图都是白的时候返回 nil。
func darkPixelBounds(of image: CGImage) -> CGRect? {
    guard let buffer = PixelBuffer(image: image) else { return nil }
    var minX = buffer.width, maxX = -1, minY = buffer.height, maxY = -1
    for y in 0..<buffer.height {
        for x in 0..<buffer.width where buffer.bytes[(y * buffer.width + x) * 4] < 128 {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    guard maxX >= minX, maxY >= minY else { return nil }
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

/// 把 `content` 贴到一张白底「整屏」图的指定**像素**位置（左上原点）。
func makeScreenImage(pixelSize: CGSize, content: CGImage, atPixelOrigin origin: CGPoint) -> CGImage? {
    let width = Int(pixelSize.width)
    let height = Int(pixelSize.height)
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
    context.fill(CGRect(x: 0, y: 0, width: pixelSize.width, height: pixelSize.height))
    context.draw(
        content,
        in: CGRect(
            x: origin.x,
            y: pixelSize.height - origin.y - CGFloat(content.height),
            width: CGFloat(content.width),
            height: CGFloat(content.height)
        )
    )
    return context.makeImage()
}
