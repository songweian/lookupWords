//
//  CaptureOverlayTests.swift
//  PixPinTests
//
//  capture + overlay 两条链路的纯数据用例。
//  **不依赖屏幕录制授权、不依赖模型**：所有 OCRResult 都是手工造的。
//

import CoreGraphics
import Testing

@testable import PixPin

// MARK: - 坐标映射

@Suite("坐标映射 · 多屏与非整数缩放")
struct CoordinateMapperEdgeTests {

    /// 主屏，Retina 2x。
    private let main = CoordinateMapper(
        logicalFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        pixelSize: CGSize(width: 3024, height: 1964),
        scale: 2
    )

    /// 副屏放在主屏左边、且下沿更低：原点两个分量都是负数。
    private let secondary = CoordinateMapper(
        logicalFrame: CGRect(x: -1920, y: -312, width: 1920, height: 1080),
        pixelSize: CGSize(width: 1920, height: 1080),
        scale: 1
    )

    /// 150% 缩放：3024 物理像素摊在 2016 逻辑点上。
    private let scaled150 = CoordinateMapper(
        logicalFrame: CGRect(x: 1512, y: 0, width: 2016, height: 1310),
        pixelSize: CGSize(width: 3024, height: 1965),
        scale: 1.5
    )

    @Test("实测缩放比按轴各算一次，不信传进来的名义值")
    func measuredScale() {
        #expect(abs(main.scaleX - 2) < 1e-12)
        #expect(abs(main.scaleY - 2) < 1e-12)
        #expect(abs(scaled150.scaleX - 1.5) < 1e-12)
        // 1965 / 1310 = 1.5 恰好；换一个带取整误差的组合验证不写死。
        let odd = CoordinateMapper(
            logicalFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            pixelSize: CGSize(width: 1600, height: 1001),
            scale: 1.25
        )
        #expect(abs(odd.scaleX - 1.25) < 1e-12)
        #expect(abs(odd.scaleY - 1.25125) < 1e-12)
    }

    @Test("scale 非法时退回名义值 / 1")
    func degenerateScale() {
        let broken = CoordinateMapper(logicalFrame: .zero, pixelSize: .zero, scale: 0)
        #expect(broken.scaleX == 1)
        #expect(broken.scaleY == 1)

        let noFrame = CoordinateMapper(logicalFrame: .zero, pixelSize: CGSize(width: 100, height: 100), scale: 2)
        #expect(noFrame.scaleX == 2)
        #expect(noFrame.scaleY == 2)
    }

    @Test("主屏：逻辑点 ⇄ 像素 round-trip")
    func roundTripMain() {
        for point in [CGPoint(x: 0, y: 0), CGPoint(x: 1512, y: 982), CGPoint(x: 733.25, y: 411.75)] {
            let back = main.pixelToLogical(main.logicalToPixel(point))
            #expect(abs(back.x - point.x) < 1e-9)
            #expect(abs(back.y - point.y) < 1e-9)
        }
    }

    @Test("副屏负原点：逻辑点 ⇄ 像素 round-trip")
    func roundTripSecondaryNegativeOrigin() {
        let points = [
            CGPoint(x: -1920, y: -312),      // 左下角
            CGPoint(x: -1920, y: 768),       // 左上角
            CGPoint(x: 0, y: 768),           // 右上角
            CGPoint(x: -955.5, y: 123.5)
        ]
        for point in points {
            let pixel = secondary.logicalToPixel(point)
            let back = secondary.pixelToLogical(pixel)
            #expect(abs(back.x - point.x) < 1e-9)
            #expect(abs(back.y - point.y) < 1e-9)
        }
        // 左上角必须落在像素原点上。
        let topLeft = secondary.logicalToPixel(CGPoint(x: -1920, y: 768))
        #expect(abs(topLeft.x) < 1e-9)
        #expect(abs(topLeft.y) < 1e-9)
    }

    @Test("非整数缩放：逻辑点 ⇄ 像素 round-trip")
    func roundTripNonIntegerScale() {
        for point in [CGPoint(x: 1512, y: 0), CGPoint(x: 3528, y: 1310), CGPoint(x: 2000.4, y: 777.7)] {
            let back = scaled150.pixelToLogical(scaled150.logicalToPixel(point))
            #expect(abs(back.x - point.x) < 1e-9)
            #expect(abs(back.y - point.y) < 1e-9)
        }
        // 1.5 倍：往右 100 逻辑点 = 150 物理像素。
        let left = scaled150.logicalToPixel(CGPoint(x: 1512, y: 1310))
        let right = scaled150.logicalToPixel(CGPoint(x: 1612, y: 1310))
        #expect(abs(right.x - left.x - 150) < 1e-9)
    }

    @Test("矩形 round-trip，Y 轴翻转后 minY/maxY 互换")
    func roundTripRect() {
        let rect = CGRect(x: -1500, y: 200, width: 400, height: 120)
        let pixel = secondary.logicalToPixel(rect)
        // 逻辑 maxY 对应像素 minY。
        #expect(abs(pixel.minY - (768 - 320)) < 1e-9)
        #expect(abs(pixel.minX - 420) < 1e-9)
        let back = secondary.pixelToLogical(pixel)
        #expect(abs(back.minX - rect.minX) < 1e-9)
        #expect(abs(back.minY - rect.minY) < 1e-9)
        #expect(abs(back.width - rect.width) < 1e-9)
        #expect(abs(back.height - rect.height) < 1e-9)
    }

    @Test("Quad 换算保持视觉左上角语义")
    func quadConversion() {
        // 像素空间（左上原点）里的一个字框。
        let pixelQuad = Quad(rect: CGRect(x: 100, y: 200, width: 40, height: 48))
        let logical = scaled150.pixelToLogical(pixelQuad)

        // 逻辑空间 Y 向上：视觉左上角的 y 应当最大。
        #expect(logical.topLeft.y > logical.bottomLeft.y)
        #expect(logical.topLeft.x < logical.topRight.x)
        #expect(abs(logical.topLeft.x - (1512 + 100 / 1.5)) < 1e-9)

        let box = logical.boundingBox
        #expect(abs(box.width - 40 / 1.5) < 1e-9)
        #expect(abs(box.height - 48 / 1.5) < 1e-9)
    }
}

// MARK: - 裁剪留白

@Suite("选区裁剪留白")
struct SelectionCropTests {

    private let mapper = CoordinateMapper(
        logicalFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        pixelSize: CGSize(width: 2880, height: 1800),
        scale: 2
    )

    @Test("画面中间：四周都加满 16px 留白")
    func paddingInMiddle() throws {
        let geometry = try #require(
            SelectionCrop.geometry(mapper: mapper, selection: CGRect(x: 400, y: 300, width: 200, height: 100), padding: 16)
        )
        #expect(geometry.padding == 16)
        #expect(geometry.cropRect == CGRect(x: 384, y: 284, width: 232, height: 132))
        #expect(geometry.selection == CGRect(x: 400, y: 300, width: 200, height: 100))
    }

    @Test("贴左上角：留白被夹到 0，padding 实参跟着变 0")
    func clampedAtTopLeft() throws {
        let geometry = try #require(
            SelectionCrop.geometry(mapper: mapper, selection: CGRect(x: 0, y: 0, width: 200, height: 100), padding: 16)
        )
        #expect(geometry.padding == 0)
        #expect(geometry.cropRect.minX == 0)
        #expect(geometry.cropRect.minY == 0)
        // 右/下仍然有留白。
        #expect(geometry.cropRect.maxX == 216)
        #expect(geometry.cropRect.maxY == 116)
    }

    @Test("只贴左边：左右留白不同时取较小值，保证单一 padding 对两轴都成立")
    func uniformPaddingWhenOnlyOneEdgeTouches() throws {
        let geometry = try #require(
            SelectionCrop.geometry(mapper: mapper, selection: CGRect(x: 5, y: 300, width: 200, height: 100), padding: 16)
        )
        // 左边只剩 5px 可用，所以统一按 5 切。
        #expect(geometry.padding == 5)
        #expect(geometry.cropRect.minX == 0)
        #expect(geometry.cropRect.minY == 295)
    }

    @Test("贴右下角：裁剪不越界")
    func clampedAtBottomRight() throws {
        let geometry = try #require(
            SelectionCrop.geometry(mapper: mapper, selection: CGRect(x: 2780, y: 1750, width: 200, height: 100), padding: 16)
        )
        #expect(geometry.selection.maxX == 2880)
        #expect(geometry.selection.maxY == 1800)
        #expect(geometry.cropRect.maxX == 2880)
        #expect(geometry.cropRect.maxY == 1800)
        #expect(geometry.padding == 16)
    }

    @Test("小数选区先向外整数化")
    func fractionalSelection() throws {
        let geometry = try #require(
            SelectionCrop.geometry(mapper: mapper, selection: CGRect(x: 100.4, y: 200.6, width: 50.2, height: 30.1), padding: 8)
        )
        #expect(geometry.selection == CGRect(x: 100, y: 200, width: 51, height: 31))
        #expect(geometry.padding == 8)
        #expect(geometry.cropRect == CGRect(x: 92, y: 192, width: 67, height: 47))
    }

    @Test("完全落在画面外的选区返回 nil")
    func outsideImage() {
        #expect(SelectionCrop.geometry(mapper: mapper, selection: CGRect(x: 5000, y: 5000, width: 10, height: 10), padding: 16) == nil)
        #expect(mapper.clampedPixelRect(CGRect(x: 5000, y: 5000, width: 10, height: 10), padding: 16) == .zero)
    }

    @Test("clampedPixelRect 返回整数边界且不越界")
    func clampedRectIsIntegral() {
        let rect = mapper.clampedPixelRect(CGRect(x: 10.3, y: 20.7, width: 100.2, height: 40.9), padding: 16)
        #expect(rect == rect.integral)
        #expect(rect.minX >= 0)
        #expect(rect.maxX <= 2880)
        #expect(rect.maxY <= 1800)
    }
}

// MARK: - 热区与划选

@Suite("热区命中与跨行划选")
struct TextLayoutTests {

    /// 1x 的屏幕，逻辑点与像素一一对应，方便手算期望值。
    ///
    /// 屏幕逻辑 frame 是 (0, 0, 400, 200)，所以像素 y 与逻辑 y 的关系是 `logicalY = 200 - pixelY`。
    private let mapper = CoordinateMapper(
        logicalFrame: CGRect(x: 0, y: 0, width: 400, height: 200),
        pixelSize: CGSize(width: 400, height: 200),
        scale: 1
    )

    /// 测试版面见 ``TextLayoutTestFixture/twoParagraphs(mapper:)``：
    ///
    /// ```
    ///            像素 x:  10─30─50─70─90
    /// 第 1 段  行0  y=10..30    你  好  世  界          4 个 ideograph
    ///          行1  y=40..60   Hello World  !          word word punctuation
    /// 第 2 段  行2  y=90..110   再  见                  2 个 ideograph
    /// ```
    private func makeLayout() -> TextLayout {
        TextLayoutTestFixture.twoParagraphs(mapper: mapper)
    }

    /// 像素坐标 → 逻辑坐标，测试里用来表达「鼠标压在第几个字上」。
    private func logical(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        mapper.pixelToLogical(CGPoint(x: x, y: y))
    }

    @Test("版面摊平成阅读顺序，行与段落信息正确")
    func flattening() {
        let layout = makeLayout()
        #expect(layout.count == 9)
        #expect(layout.lines.count == 3)
        #expect(layout.zones.map(\.text) == ["你", "好", "世", "界", "Hello", "World", "!", "再", "见"])
        #expect(layout.lines.map(\.paragraphIndex) == [0, 0, 1])
        #expect(layout.zones[0].paragraphIndex == 0)
        #expect(layout.zones[8].paragraphIndex == 1)
        #expect(layout.lines[1].range == 4..<7)
    }

    @Test("热区坐标换算到逻辑空间（Y 轴翻转）")
    func logicalGeometry() {
        let layout = makeLayout()
        // 第一个字的像素框是 (10, 10, 20, 20)，逻辑 y 应当是 200-30 .. 200-10。
        let rect = layout.zones[0].rect
        #expect(abs(rect.minX - 10) < 1e-9)
        #expect(abs(rect.minY - 170) < 1e-9)
        #expect(abs(rect.maxY - 190) < 1e-9)
    }

    @Test("命中判定：压在字上命中，缝隙外不命中")
    func hitTesting() {
        let layout = makeLayout()
        // 第 3 个字（"世"）占像素 x 50..70，中心 (60, 20)。
        #expect(layout.hitZone(at: logical(60, 20)) == 2)
        #expect(layout.containsText(at: logical(60, 20)))
        // 第 2 个字（"好"）占 x 30..50。
        #expect(layout.hitZone(at: logical(40, 20)) == 1)

        // 行间空白（像素 y = 35）不命中。
        #expect(layout.hitZone(at: logical(60, 35)) == nil)
        #expect(!layout.containsText(at: logical(60, 35)))

        // 行尾右侧（像素 x = 200）不命中。
        #expect(layout.hitZone(at: logical(200, 20)) == nil)

        // slop 能把贴边的 1px 捞回来：像素 y = 31 刚出框，slop 2 之后命中。
        #expect(layout.hitZone(at: logical(60, 31)) == nil)
        #expect(layout.hitZone(at: logical(60, 31), slop: 2) == 2)
    }

    @Test("宽松命中：缝隙里也能落到最近的字")
    func nearestZone() {
        let layout = makeLayout()
        // 行 0 左边外侧 → 行首。
        #expect(layout.nearestZone(to: logical(0, 20)) == 0)
        // 行 0 右边外侧 → 行尾。
        #expect(layout.nearestZone(to: logical(300, 20)) == 3)
        // 行 1 的垂直范围内、右侧很远 → 行 1 的最后一个单元（标点）。
        #expect(layout.nearestZone(to: logical(380, 50)) == 6)
        // 两段之间的空白（像素 y = 75）更靠近行 1。
        #expect(layout.nearestLine(to: logical(40, 72)) == 1)
        #expect(layout.nearestLine(to: logical(40, 85)) == 2)
    }

    @Test("跨行划选是阅读顺序的连续区间，不是矩形框选")
    func crossLineSelection() throws {
        let layout = makeLayout()
        // 从行 0 的第 3 个字（"世"，像素 x 50..70）拖到行 1 的第 2 个单元（"World"，像素 x 30..50）。
        let range = try #require(layout.selectionRange(from: logical(60, 20), to: logical(40, 50)))
        #expect(range == 2...5)
        #expect(layout.quads(in: range).count == 4)

        // 终点在起点左边：矩形框选会把 "界" 漏掉，阅读顺序划选必须包含它。
        #expect(layout.zones[3].text == "界")
        #expect(layout.text(for: range) == "世界\nHello World")

        // 反向拖拽等价。
        let reversed = try #require(layout.selectionRange(from: logical(40, 50), to: logical(60, 20)))
        #expect(reversed == range)
    }

    @Test("跨段落划选到最后一行")
    func selectionAcrossParagraphs() throws {
        let layout = makeLayout()
        let range = try #require(layout.selectionRange(from: logical(12, 20), to: logical(32, 100)))
        #expect(range == 0...8)
    }

    @Test("双击选中一个单元，没命中就不选")
    func doubleClickSelectsOneZone() {
        let layout = makeLayout()
        // "World" 占像素 x 30..50。
        #expect(layout.zoneRange(at: logical(40, 50)) == 5...5)
        #expect(layout.text(for: 5...5) == "World")
        #expect(layout.zoneRange(at: logical(60, 35)) == nil)
    }

    @Test("fullRange 覆盖全部热区")
    func fullRange() {
        #expect(makeLayout().fullRange == 0...8)
        #expect(TextLayout.empty.fullRange == nil)
        #expect(TextLayout.empty.isEmpty)
    }
}

// MARK: - 复制拼接

@Suite("复制文本拼接")
struct TextLayoutCopyTests {

    private let mapper = CoordinateMapper(
        logicalFrame: CGRect(x: 0, y: 0, width: 400, height: 200),
        pixelSize: CGSize(width: 400, height: 200),
        scale: 1
    )

    @Test("同行：汉字直接相连，相邻单词之间加空格，标点不加空格")
    func inlineJoining() {
        #expect(
            TextLayout.joined([("你", .ideograph), ("好", .ideograph)]) == "你好"
        )
        #expect(
            TextLayout.joined([("Hello", .word), ("World", .word)]) == "Hello World"
        )
        #expect(
            TextLayout.joined([("Hello", .word), ("World", .word), ("!", .punctuation)]) == "Hello World!"
        )
        #expect(
            TextLayout.joined([("混", .ideograph), ("Mixed", .word), ("排", .ideograph)]) == "混Mixed排"
        )
    }

    @Test("行间 \\n、段间 \\n\\n；全选等于 plainText")
    func multiLineJoining() throws {
        let layout = TextLayoutTestFixture.twoParagraphs(mapper: mapper)
        let all = try #require(layout.fullRange)
        #expect(layout.text(for: all) == "你好世界\nHello World!\n\n再见")
        #expect(layout.text(for: all) == layout.plainText)
    }

    @Test("部分选中：跨行时每行各自按规则拼")
    func partialSelection() {
        let layout = TextLayoutTestFixture.twoParagraphs(mapper: mapper)
        // 行 0 的后两个字 + 行 1 的前两个单词。
        #expect(layout.text(for: 2...5) == "世界\nHello World")
        // 行 1 末尾 + 跨段落到行 2。
        #expect(layout.text(for: 6...8) == "!\n\n再见")
        // 单个单元。
        #expect(layout.text(for: 4...4) == "Hello")
    }

    @Test("整行被完整选中时直接用引擎给的 TextLine.text")
    func wholeLineUsesEngineText() {
        let layout = TextLayoutTestFixture.twoParagraphs(mapper: mapper)
        #expect(layout.text(for: 4...6) == layout.lines[1].text)
    }

    @Test("区间越界会被夹到有效范围；空版面返回空串")
    func clampingAndEmpty() {
        let layout = TextLayoutTestFixture.twoParagraphs(mapper: mapper)
        #expect(layout.text(for: -5...100) == layout.plainText)
        #expect(TextLayout.empty.text(for: 0...3).isEmpty)
        #expect(TextLayout.empty.quads(in: 0...3).isEmpty)
    }

    @Test("只有 allChars、没有 paragraphs 时退化成单行")
    func flatCharsOnly() {
        let chars = [
            CharBox(text: "A", quad: Quad(rect: CGRect(x: 0, y: 0, width: 10, height: 10)), confidence: 1, kind: .word),
            CharBox(text: "B", quad: Quad(rect: CGRect(x: 10, y: 0, width: 10, height: 10)), confidence: 1, kind: .word)
        ]
        let result = OCRResult(paragraphs: [], allChars: chars, plainText: "")
        let layout = TextLayout(result: result, mapper: mapper)
        #expect(layout.count == 2)
        #expect(layout.lines.count == 1)
        #expect(layout.plainText == "A B")
    }
}

// MARK: - 选区原点平移

@Suite("识别结果的选区原点平移")
struct SelectionOriginTests {

    private let mapper = CoordinateMapper(
        logicalFrame: CGRect(x: 0, y: 0, width: 400, height: 200),
        pixelSize: CGSize(width: 400, height: 200),
        scale: 1
    )

    /// 引擎给的是选区局部像素：三个 20×20 的字排在 `(originX, originY)` 起。
    private func result(originX: CGFloat, originY: CGFloat) -> OCRResult {
        let chars = (0..<3).map { index in
            CharBox(
                text: "字",
                quad: Quad(rect: CGRect(x: originX + CGFloat(index) * 20, y: originY, width: 20, height: 20)),
                confidence: 1,
                kind: .ideograph
            )
        }
        let line = TextLine(
            chars: chars,
            quad: Quad(rect: CGRect(x: originX, y: originY, width: 60, height: 20)),
            text: "字字字",
            confidence: 1
        )
        return OCRResult(
            paragraphs: [TextParagraph(lines: [line], text: "字字字")],
            allChars: chars,
            plainText: "字字字"
        )
    }

    @Test("选区原点加回去之后热区落在屏幕上的正确位置")
    func addsSelectionOrigin() {
        // 选区在整屏像素 (120, 60)，字在选区内偏 (5, 10) → 整屏像素 (125, 70, 20, 20)。
        let layout = TextLayout(
            result: result(originX: 5, originY: 10),
            mapper: mapper,
            selectionOrigin: CGPoint(x: 120, y: 60)
        )
        let rect = layout.zones[0].rect
        #expect(abs(rect.minX - 125) < 1e-9)
        // 逻辑 y = 200 - 像素 y。
        #expect(abs(rect.minY - 110) < 1e-9)
        #expect(abs(rect.maxY - 130) < 1e-9)
    }

    @Test("选区贴着屏幕左上角时平移量为零")
    func selectionAtOrigin() {
        let layout = TextLayout(result: result(originX: 5, originY: 10), mapper: mapper)
        let rect = layout.zones[0].rect
        #expect(abs(rect.minX - 5) < 1e-9)
        #expect(abs(rect.maxY - (200 - 10)) < 1e-9)
    }

    @Test("字框坐标落在两种约定的交集里也不会猜错")
    func noHeuristicAmbiguity() {
        // 局部坐标 (125, 70) 同时也是一个合法的整屏坐标——启发式判别在这里必翻车。
        // 显式平移下结果唯一：整屏像素 (245, 130)。
        let layout = TextLayout(
            result: result(originX: 125, originY: 70),
            mapper: mapper,
            selectionOrigin: CGPoint(x: 120, y: 60)
        )
        #expect(abs(layout.zones[0].rect.minX - 245) < 1e-9)
        #expect(abs(layout.zones[0].rect.maxY - (200 - 130)) < 1e-9)
    }

    @Test("非整数缩放下平移先在像素空间做，再整体除以缩放比")
    func translationHappensInPixelSpace() {
        // 1512 逻辑点铺 3024 像素，scale = 2。
        let retina = CoordinateMapper(
            logicalFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            pixelSize: CGSize(width: 3024, height: 1964),
            scale: 2
        )
        let layout = TextLayout(
            result: result(originX: 5, originY: 10),
            mapper: retina,
            selectionOrigin: CGPoint(x: 600, y: 400)
        )
        // 整屏像素 (605, 410, 20, 20) → 逻辑 x = 302.5，逻辑 y = 982 - 215 .. 982 - 205。
        let rect = layout.zones[0].rect
        #expect(abs(rect.minX - 302.5) < 1e-9)
        #expect(abs(rect.width - 10) < 1e-9)
        #expect(abs(rect.minY - (982 - 215)) < 1e-9)
        #expect(abs(rect.maxY - (982 - 205)) < 1e-9)
    }
}

// MARK: - 辅助

/// 造版面的公共夹具。与 ``TextLayoutTests`` 里的那份结构一致。
@Suite("屏幕录制授权")
struct ScreenCapturePermissionTests {

    /// 测试宿主不是 PixPin.app。`ensureAccess` 必须在碰 CoreGraphics 之前返回，
    /// 否则 `swift test` 会弹出屏幕录制授权。
    @Test("swift test 不申请屏幕录制")
    @MainActor
    func testsDoNotRequestScreenCapture() {
        #expect(!ScreenCapturePermission.shouldPrimeAccessOnLaunch)
        let access = ScreenCapturePermission.ensureAccess()
        switch access {
        case .skippedNonInteractive, .notPackagedApp:
            break
        case .granted, .denied:
            Issue.record("测试进程申请了屏幕录制")
        }
        #expect(!ScreenCapturePermission.primeAccessOnLaunch())
    }
}

enum TextLayoutTestFixture {

    static func twoParagraphs(mapper: CoordinateMapper) -> TextLayout {
        let line0 = line(at: 10, pieces: [("你", .ideograph), ("好", .ideograph), ("世", .ideograph), ("界", .ideograph)])
        let line1 = line(at: 40, pieces: [("Hello", .word), ("World", .word), ("!", .punctuation)])
        let line2 = line(at: 90, pieces: [("再", .ideograph), ("见", .ideograph)])

        let p0 = TextParagraph(lines: [line0, line1], text: line0.text + "\n" + line1.text)
        let p1 = TextParagraph(lines: [line2], text: line2.text)
        let result = OCRResult(
            paragraphs: [p0, p1],
            allChars: [line0, line1, line2].flatMap(\.chars),
            plainText: p0.text + "\n\n" + p1.text
        )
        return TextLayout(result: result, mapper: mapper)
    }

    static func line(at pixelTop: CGFloat, pieces: [(String, CharKind)]) -> TextLine {
        var chars: [CharBox] = []
        for (index, piece) in pieces.enumerated() {
            let rect = CGRect(x: 10 + CGFloat(index) * 20, y: pixelTop, width: 20, height: 20)
            chars.append(CharBox(text: piece.0, quad: Quad(rect: rect), confidence: 0.9, kind: piece.1))
        }
        let box = chars.reduce(CGRect.null) { $0.union($1.quad.boundingBox) }
        return TextLine(
            chars: chars,
            quad: Quad(rect: box),
            text: TextLayout.joined(pieces.map { ($0.0, $0.1) }),
            confidence: 0.9
        )
    }
}
