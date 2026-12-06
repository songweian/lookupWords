//
//  VisionEngine.swift
//  PixPin
//
//  ``OCREngine`` 的第二个实现，走 macOS 自带的 Vision Framework。
//  **默认不启用**——PP-OCRv4 才是默认引擎。这里的价值是零依赖的备用路径：
//  没下模型、或者 ONNX Runtime 不可用时还能有文字。
//
//  ⚠️ 已知局限：Vision 给不到真正的单字框。
//  `VNRecognizedText` 只提供 `boundingBox(for: Range<String.Index>)`，按字符**范围**
//  反查一个矩形，而这个矩形是 Vision 从整行框里按字符在识别结果中的位置插值出来的，
//  并不是检测阶段真的量到的字形外框。表现上：
//    - 等宽/排版规整的文本（尤其纯英文）误差小；
//    - 中英混排、字宽差异大时，单字热区会有几个像素到十几个像素的偏移；
//    - 连写、合字（ﬁ 之类）拆不开，范围会退化成整个合字的框。
//  需要像素级准确的单字热区就用 ``PPOCREngine``。
//

import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Vision Framework 版的识别引擎。无状态。
///
/// 默认修订版走 Apple Neural Engine，并且会自动判别中英文。
/// 同一进程里这个修订版成功过一次之后，再 `perform` 会抛
/// `e5rtError`（`create_precompiled_compute_operation`，code 13），连修订版 2 也跟着失败。
/// 所以每次识别都拉起一个新进程，进程里只跑一次。纯色图、全透明图没有笔画，直接返回空。
public struct VisionEngine: OCREngine {

    /// 子进程一次只许一个。同进程里的锁盖住测试并发；子进程退出后 Neural Engine 才放开。
    private static let workerLock = NSLock()

    /// 识别语言提示，按优先级排。``automaticallyDetectsLanguage`` 为 true 时只是个提示。
    ///
    /// ⚠️ 关掉自动判别、把 `zh-Hans` 排在第一位的话，纯英文图会被按中文模型读，
    /// 实测 "Hello World" 会被读成 "Hello Woria"、置信度掉到 0.3。所以默认开自动判别。
    public var languages: [String]

    /// 让 Vision 自己判别语种。默认开——见 ``languages`` 的说明。
    public var automaticallyDetectsLanguage: Bool

    /// 是否开启语言纠错。开了整行文本更通顺，但字符数可能和画面对不上，
    /// 会让按字符范围反查的热区更不准，所以默认关掉。
    public var usesLanguageCorrection: Bool

    /// 低于这个置信度的整行丢弃。
    ///
    /// 默认 0，也就是不过滤。Vision 的置信度和 PP-OCR 的 CTC 置信度不是一个量纲：
    /// 实测一行完全正确的中文只给 0.3，套 ``DetectionConfig/dropScore`` 的 0.5 会把
    /// 对的结果全删掉。要过滤的话请按 Vision 自己的分布另行调。
    public var minimumConfidence: Float

    public init(
        languages: [String] = ["zh-Hans", "en-US"],
        automaticallyDetectsLanguage: Bool = true,
        usesLanguageCorrection: Bool = false,
        minimumConfidence: Float = 0
    ) {
        self.languages = languages
        self.automaticallyDetectsLanguage = automaticallyDetectsLanguage
        self.usesLanguageCorrection = usesLanguageCorrection
        self.minimumConfidence = minimumConfidence
    }

    public func recognize(image: CGImage, padding: Int) async throws -> OCRResult {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0, height > 0 else { return .empty }
        guard Self.hasInk(image) else { return .empty }

        if ProcessInfo.processInfo.environment["PIXPIN_VISION_INPROCESS"] != "1",
           let result = try Self.recognizeInWorker(image: image, padding: padding, engine: self) {
            return result
        }

        return try recognizeSync(image: image, padding: padding)
    }

    /// 一次进程只 `perform` 一次。默认修订版会占住 Neural Engine，
    /// 同进程里再换修订版 2 也会抛 e5rt，所以这里不再做第二次尝试。
    private static func perform(image: CGImage, engine: VisionEngine) throws -> [VNRecognizedTextObservation] {
        try run(
            image: image,
            languages: engine.languages,
            automaticallyDetectsLanguage: engine.automaticallyDetectsLanguage,
            usesLanguageCorrection: engine.usesLanguageCorrection,
            revision: nil
        )
    }

    private static func run(
        image: CGImage,
        languages: [String],
        automaticallyDetectsLanguage: Bool,
        usesLanguageCorrection: Bool,
        revision: Int?
    ) throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = usesLanguageCorrection
        request.automaticallyDetectsLanguage = automaticallyDetectsLanguage
        request.recognitionLanguages = languages
        if let revision { request.revision = revision }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        return request.results ?? []
    }

    /// 子进程入口。`main` 在拉起 AppKit 之前调用。环境变量已经要求走进程内识别。
    public static func runWorker(imagePath: String, padding: Int) throws {
        let url = URL(fileURLWithPath: imagePath)
        guard let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let environment = ProcessInfo.processInfo.environment
        let languages = (environment["PIXPIN_VISION_LANGS"] ?? "zh-Hans,en-US")
            .split(separator: ",")
            .map(String.init)
            .filter { !$0.isEmpty }
        let engine = VisionEngine(
            languages: languages.isEmpty ? ["zh-Hans", "en-US"] : languages,
            automaticallyDetectsLanguage: environment["PIXPIN_VISION_AUTO"] != "0",
            usesLanguageCorrection: environment["PIXPIN_VISION_CORRECT"] == "1",
            minimumConfidence: Float(environment["PIXPIN_VISION_MIN"] ?? "") ?? 0
        )
        let result = try engine.recognizeSync(image: image, padding: padding)
        let encoded = try JSONEncoder().encode(result)
        encoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            fwrite(base, 1, raw.count, stdout)
        }
        fflush(stdout)
    }

    /// 当前进程里同步跑完。给子进程用，也给找不到可执行文件时兜底。
    func recognizeSync(image: CGImage, padding: Int) throws -> OCRResult {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0, height > 0, Self.hasInk(image) else { return .empty }
        let observations = try Self.perform(image: image, engine: self)
        guard !observations.isEmpty else { return .empty }
        return Self.assemble(observations: observations, padding: padding, width: width, height: height, minimumConfidence: minimumConfidence)
    }

    /// 拉起一个只跑一次识别的 `PixPin --vision-once`。找不到可执行文件时返回 nil，调用方改走进程内。
    private static func recognizeInWorker(image: CGImage, padding: Int, engine: VisionEngine) throws -> OCRResult? {
        guard let binary = workerBinary() else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pixpin-vision-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--vision-once", url.path, String(padding)]
        var environment = ProcessInfo.processInfo.environment
        environment["PIXPIN_VISION_INPROCESS"] = "1"
        environment["PIXPIN_VISION_LANGS"] = engine.languages.joined(separator: ",")
        environment["PIXPIN_VISION_AUTO"] = engine.automaticallyDetectsLanguage ? "1" : "0"
        environment["PIXPIN_VISION_CORRECT"] = engine.usesLanguageCorrection ? "1" : "0"
        environment["PIXPIN_VISION_MIN"] = String(engine.minimumConfidence)
        process.environment = environment
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        workerLock.lock()
        defer { workerLock.unlock() }
        try process.run()
        process.waitUntilExit()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            let message = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: message])
        }
        return try JSONDecoder().decode(OCRResult.self, from: output)
    }

    /// `swift test` 的宿主是工具链里的 `swiftpm-testing-helper`，往上翻找不到本仓库的
    /// `PixPin`。打包后的 `.app` 则就是 `Bundle.main` 自己。两条路都要认。
    private static func workerBinary() -> String? {
        let fileManager = FileManager.default
        func accept(_ path: String) -> String? {
            let url = URL(fileURLWithPath: path)
            guard url.lastPathComponent == "PixPin" else { return nil }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  fileManager.isExecutableFile(atPath: path) else { return nil }
            return path
        }

        if let executable = Bundle.main.executableURL?.path, let path = accept(executable) {
            return path
        }
        if let path = accept((CommandLine.arguments.first ?? "")) {
            return path
        }

        let relative = [
            ".build/debug/PixPin",
            ".build/release/PixPin",
            ".build/out/Products/Debug/PixPin",
            ".build/out/Products/Release/PixPin",
        ]
        var directories = [
            URL(fileURLWithPath: fileManager.currentDirectoryPath),
            URL(fileURLWithPath: #filePath).deletingLastPathComponent(),
        ]
        if let executable = Bundle.main.executableURL {
            directories.append(executable.deletingLastPathComponent())
        }
        if let argument = CommandLine.arguments.first {
            directories.append(URL(fileURLWithPath: argument).deletingLastPathComponent())
        }

        for start in directories {
            var directory = start
            for _ in 0..<8 {
                for suffix in relative {
                    if let path = accept(directory.appendingPathComponent(suffix).path) {
                        return path
                    }
                }
                directory.deleteLastPathComponent()
            }
        }
        return nil
    }

    private static func assemble(
        observations: [VNRecognizedTextObservation],
        padding: Int,
        width: CGFloat,
        height: CGFloat,
        minimumConfidence: Float
    ) -> OCRResult {
        let shift = -CGFloat(padding)
        var lines: [TextLine] = []
        for observation in observations {
            guard observation.confidence >= minimumConfidence else { continue }
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string
            guard !text.isEmpty else { continue }
            let lineQuad = quad(from: observation, width: width, height: height)
            let units = units(in: text)
            var chars: [CharBox] = []
            for unit in units {
                let box = (try? candidate.boundingBox(for: unit.range))
                    .map { quad(from: $0, width: width, height: height) }
                    ?? fallbackQuad(lineQuad, text: text, range: unit.range)
                chars.append(
                    CharBox(
                        text: String(text[unit.range]),
                        quad: box.translated(dx: shift, dy: shift),
                        confidence: candidate.confidence,
                        kind: unit.kind
                    )
                )
            }
            guard !chars.isEmpty else { continue }
            lines.append(
                TextLine(
                    chars: chars,
                    quad: lineQuad.translated(dx: shift, dy: shift),
                    text: text,
                    confidence: observation.confidence
                )
            )
        }
        guard !lines.isEmpty else { return .empty }
        return LayoutAnalyzer().layout(lines: lines)
    }

    /// 没有明暗变化就没有笔画。全透明、纯白、纯黑都走这里，免得空图去抢 Neural Engine。
    private static func hasInk(_ image: CGImage) -> Bool {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return true }

        var minValue = 255
        var maxValue = 0
        var opaque = 0
        for index in 0..<(width * height) {
            let offset = index * 4
            if bytes[offset + 3] < 16 { continue }
            opaque += 1
            let value = Int(bytes[offset])
            if value < minValue { minValue = value }
            if value > maxValue { maxValue = value }
            if opaque > 8, maxValue - minValue > 40 { return true }
        }
        return false
    }

    // MARK: - 私有

    private struct Unit {
        var range: Range<String.Index>
        var kind: CharKind
    }

    /// 和 ``CTCDecoder/aggregate(symbols:steps:)`` 同一套规则：
    /// 汉字逐字、连续拉丁字母或数字成词、标点独立、空格只分词。
    private static func units(in text: String) -> [Unit] {
        var units: [Unit] = []
        var wordStart: String.Index?

        func flush(_ end: String.Index) {
            if let start = wordStart {
                units.append(Unit(range: start..<end, kind: .word))
                wordStart = nil
            }
        }

        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            let scalar = text[index].unicodeScalars.first ?? " "

            if CharacterClass.isSpace(scalar) {
                flush(index)
            } else if CharacterClass.isWordPiece(scalar) {
                if wordStart == nil { wordStart = index }
            } else {
                flush(index)
                units.append(
                    Unit(range: index..<next, kind: CharacterClass.isIdeograph(scalar) ? .ideograph : .punctuation)
                )
            }
            index = next
        }
        flush(text.endIndex)

        return units.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// Vision 的归一化坐标（左下原点、0...1）→ 图像像素（左上原点、Y 向下）。
    private static func quad(from observation: VNRectangleObservation, width: CGFloat, height: CGFloat) -> Quad {
        func convert(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * width, y: (1 - point.y) * height)
        }
        // Vision 的 topLeft/topRight 已经是视觉意义上的上边两点，Y 翻转后标签不变。
        return Quad(
            topLeft: convert(observation.topLeft),
            topRight: convert(observation.topRight),
            bottomRight: convert(observation.bottomRight),
            bottomLeft: convert(observation.bottomLeft)
        )
    }

    /// `boundingBox(for:)` 抛错时的兜底：按字符数在行框里均匀切。
    private static func fallbackQuad(_ lineQuad: Quad, text: String, range: Range<String.Index>) -> Quad {
        let total = text.count
        guard total > 0 else { return lineQuad }
        let start = Double(text.distance(from: text.startIndex, to: range.lowerBound)) / Double(total)
        let end = Double(text.distance(from: text.startIndex, to: range.upperBound)) / Double(total)
        return Geometry2D.slice(lineQuad, from: start, to: end)
    }
}
