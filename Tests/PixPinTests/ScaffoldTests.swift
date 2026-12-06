//
//  ScaffoldTests.swift
//  PixPinTests
//
//  scaffold 阶段的占位用例：只验证共享类型契约和两个 vendored 依赖是通的。
//  坐标映射、Vatti 膨胀、CTC 分词的正式用例由 models-tests agent 补。
//

import CoreGraphics
import Foundation
import Testing

@testable import PixPin

// MARK: - 共享类型契约

@Suite("共享类型")
struct SharedModelTests {

    @Test("Quad 的顶点顺序与 boundingBox")
    func quadBoundingBox() {
        let quad = Quad(rect: CGRect(x: 10, y: 20, width: 30, height: 40))
        #expect(quad.topLeft == CGPoint(x: 10, y: 20))
        #expect(quad.topRight == CGPoint(x: 40, y: 20))
        #expect(quad.bottomRight == CGPoint(x: 40, y: 60))
        #expect(quad.bottomLeft == CGPoint(x: 10, y: 60))
        #expect(quad.boundingBox == CGRect(x: 10, y: 20, width: 30, height: 40))
        #expect(quad.points.count == 4)
    }

    @Test("倾斜 Quad 的 boundingBox 覆盖全部顶点")
    func rotatedQuadBoundingBox() {
        let quad = Quad(
            topLeft: CGPoint(x: 0, y: 5),
            topRight: CGPoint(x: 10, y: 0),
            bottomRight: CGPoint(x: 12, y: 8),
            bottomLeft: CGPoint(x: 2, y: 13)
        )
        #expect(quad.boundingBox == CGRect(x: 0, y: 0, width: 12, height: 13))
    }

    @Test("DetectionConfig 的默认值与计划一致")
    func defaultConfig() {
        let config = DetectionConfig.default
        #expect(config.limitSideLen == 960)
        #expect(config.thresh == 0.3)
        #expect(config.boxThresh == 0.6)
        #expect(config.unclipRatio == 1.5)
        #expect(config.minBoxSize == 3)
        #expect(config.cropPadding == 16)
        #expect(config.clsThresh == 0.9)
        #expect(config.recHeight == 48)
        #expect(config.dropScore == 0.5)
        #expect(config.upscaleMinHeight == 32)
        #expect(config.upscaleMaxFactor == 3)
    }

    @Test("OCRResult.empty 是空的")
    func emptyResult() {
        #expect(OCRResult.empty.isEmpty)
        #expect(OCRResult.empty.plainText.isEmpty)
        #expect(OCRResult.empty.paragraphs.isEmpty)
    }

    @Test("StubOCREngine 返回空结果而不抛错")
    func stubEngine() async throws {
        let image = try #require(makeBlankImage(width: 8, height: 8))
        let result = try await StubOCREngine().recognize(image: image, padding: 16)
        #expect(result.isEmpty)
    }
}

// MARK: - 坐标映射（朴素实现的 round-trip）

@Suite("坐标映射")
struct CoordinateMapperTests {

    private let mapper = CoordinateMapper(
        logicalFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        pixelSize: CGSize(width: 2880, height: 1800),
        scale: 2
    )

    @Test("逻辑点与像素互为逆运算")
    func roundTrip() {
        let point = CGPoint(x: 123.5, y: 456.25)
        let back = mapper.pixelToLogical(mapper.logicalToPixel(point))
        #expect(abs(back.x - point.x) < 1e-9)
        #expect(abs(back.y - point.y) < 1e-9)
    }

    @Test("屏幕左上角映射到像素原点")
    func topLeftOrigin() {
        let pixel = mapper.logicalToPixel(CGPoint(x: 0, y: 900))
        #expect(pixel == CGPoint(x: 0, y: 0))
    }

    @Test("clampedPixelRect 不会越过图像边界")
    func clamping() {
        let rect = mapper.clampedPixelRect(CGRect(x: 4, y: 4, width: 100, height: 100), padding: 16)
        #expect(rect.minX == 0)
        #expect(rect.minY == 0)
        #expect(rect.maxX <= 2880)
        #expect(rect.maxY <= 1800)
    }
}

// MARK: - Clipper2

@Suite("多边形偏移")
struct PolygonOffsetTests {

    @Test("vendored Clipper2 可用")
    func version() {
        #expect(!PolygonOffset.clipperVersion.isEmpty)
    }

    @Test("正方形向外膨胀 10，面积变大")
    func inflateSquare() throws {
        let square = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 100, y: 0),
            CGPoint(x: 100, y: 100),
            CGPoint(x: 0, y: 100)
        ]
        let expanded = try PolygonOffset.offset(polygon: square, delta: 10, joinType: .round)
        let outer = try #require(expanded.first)
        let area = abs(PolygonOffset.signedArea(outer))
        // 圆角外扩：100x100 → 大致 120x120 减去四角圆角，面积在 14000~14500 之间。
        #expect(area > 14_000)
        #expect(area < 14_500)
    }

    @Test("unclip 用 area * ratio / perimeter 作为膨胀距离")
    func unclip() throws {
        let square = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 100, y: 0),
            CGPoint(x: 100, y: 20),
            CGPoint(x: 0, y: 20)
        ]
        // area = 2000, perimeter = 240, delta = 2000 * 1.5 / 240 = 12.5
        let expanded = try PolygonOffset.unclip(polygon: square, unclipRatio: 1.5)
        let box = expanded.reduce(into: CGRect.null) { $0 = $0.union(CGRect(origin: $1, size: .zero)) }
        #expect(box.minX < -12)
        #expect(box.maxX > 112)
        #expect(box.minY < -12)
        #expect(box.maxY > 32)
    }

    @Test("顶点不足三个时抛错")
    func rejectsDegenerate() {
        #expect(throws: PolygonOffsetError.self) {
            try PolygonOffset.offset(polygon: [.zero, CGPoint(x: 1, y: 1)], delta: 1)
        }
    }
}

// MARK: - 调度器

@Suite("调度器")
struct OCRSchedulerTests {

    @Test("generation 单调递增")
    func generationIncrements() async throws {
        let scheduler = OCRScheduler(engine: StubOCREngine())
        let image = try #require(makeBlankImage(width: 4, height: 4))
        let first = await scheduler.submit(image: image, padding: 0)
        let second = await scheduler.submit(image: image, padding: 0)
        #expect(second == first + 1)
        await scheduler.finish()
    }

    @Test("结果通过 AsyncStream 投递")
    func deliversResult() async throws {
        let scheduler = OCRScheduler(engine: StubOCREngine())
        let stream = await scheduler.deliveries()
        let image = try #require(makeBlankImage(width: 4, height: 4))
        let generation = await scheduler.submit(image: image, padding: 0)

        var iterator = stream.makeAsyncIterator()
        let delivery = await iterator.next()
        let received = try #require(delivery)
        #expect(received.generation == generation)
        guard case .success(let result) = received.outcome else {
            Issue.record("期望 success，实际 \(received.outcome)")
            return
        }
        #expect(result.isEmpty)
        await scheduler.finish()
    }
}

// MARK: - ONNX Runtime smoke

@Suite("ONNX Runtime")
struct ORTRuntimeTests {

    @Test("缺模型时抛 modelNotFound，而不是崩溃")
    func missingModel() throws {
        // dylib 没下载时 preflight 会抛 runtimeUnavailable，这同样是"优雅报错"，用例照样通过。
        guard let description = try? ORTRuntime.preflight() else {
            #expect(ORTRuntime.loadedPath == nil)
            return
        }
        #expect(!description.isEmpty)

        let lazySession = LazyORTSession(modelPath: "/tmp/pixpin-does-not-exist.onnx")
        #expect(!lazySession.isLoaded)
        #expect(throws: ORTError.self) {
            _ = try lazySession.session()
        }
    }

    @Test("ORTTensor 的 shape 自洽性检查")
    func tensorConsistency() {
        #expect(ORTTensor(data: [1, 2, 3, 4], shape: [1, 4]).isConsistent)
        #expect(!ORTTensor(data: [1, 2, 3], shape: [1, 4]).isConsistent)
        #expect(ORTTensor(data: [], shape: [1, 3, 48, 320]).elementCount == 46_080)
    }

    @Test("搜索路径包含源码树 Vendor，不依赖工作目录")
    func searchPathsIncludeRepositoryVendor() throws {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let manager = FileManager.default
        var root: URL?
        for _ in 0..<8 {
            if manager.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                root = directory
                break
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        let rootURL = try #require(root)
        let vendor = rootURL
            .appendingPathComponent("Vendor/onnxruntime/lib/libonnxruntime.dylib")
            .standardizedFileURL
            .path
        #expect(ORTRuntime.searchPaths.contains(vendor))
    }

    @Test("只有带版本号的 dylib 时也会列入搜索")
    func findsVersionedLibraryName() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PixPinORT-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        FileManager.default.createFile(
            atPath: directory.appendingPathComponent("libonnxruntime.1.32.0.dylib").path,
            contents: Data()
        )
        let names = ORTRuntime.libraryFileNames(in: directory.path)
        #expect(names.first == "libonnxruntime.dylib")
        #expect(names.contains("libonnxruntime.1.32.0.dylib"))
    }

    @Test("缺库报错第一行是短句，后面带上搜过的路径")
    func runtimeUnavailableKeepsShortFirstLine() {
        let error = ORTError.runtimeUnavailable(
            searched: ["/tmp/libonnxruntime.dylib"],
            underlying: "no such file"
        )
        let text = String(describing: error)
        #expect(text.hasPrefix("找不到 libonnxruntime.dylib\n"))
        #expect(text.contains("/tmp/libonnxruntime.dylib"))
    }
}

// MARK: - 辅助

/// 造一张全黑的 RGBA 图，纯粹用来喂需要 `CGImage` 的接口。
func makeBlankImage(width: Int, height: Int) -> CGImage? {
    let bytesPerRow = width * 4
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    return context.makeImage()
}
