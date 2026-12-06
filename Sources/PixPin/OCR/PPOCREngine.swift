//
//  PPOCREngine.swift
//  PixPin
//
//  PP-OCRv4（det + cls + rec）的 ``OCREngine`` 实现，默认引擎。
//
//  链路：检测 → DB 后处理 + Vatti 膨胀 → 透视裁正 → 方向矫正 → 小字放大 →
//        识别 → CTC 时间步反推单字 / 单词框 → 行与段落重组 → 减掉留白。
//

import CoreGraphics
import Foundation

/// PP-OCR 链路自己的错误。ONNX Runtime 的问题仍然以 ``ORTError`` 抛出。
public enum PPOCRError: Error, CustomStringConvertible, Sendable {
    /// 字典文件读不出来或者是空的。
    case dictionaryUnavailable(path: String)
    /// 传进来的 `CGImage` 取不到像素。
    case imageUnreadable
    /// 模型输出的维度不是预期的形状。
    case unexpectedOutputShape(stage: String, shape: [Int64])

    public var description: String {
        switch self {
        case .dictionaryUnavailable(let path):
            "字典文件不可用：\(path)"
        case .imageUnreadable:
            "无法从 CGImage 取出像素"
        case .unexpectedOutputShape(let stage, let shape):
            "\(stage) 输出形状异常：\(shape)"
        }
    }
}

/// PP-OCRv4 识别引擎。
///
/// 三个 session 都是懒加载的，构造本身只读字典、不碰模型文件，
/// 所以 App 启动时构造它不会有可感知的延迟。
public final class PPOCREngine: OCREngine, @unchecked Sendable {

    /// 不属于 ``DetectionConfig`` 的工程性上下限。
    ///
    /// 这些值不影响识别质量的调参方向，只是防止极端输入把推理拖垮，
    /// 所以没有塞进共享的 ``DetectionConfig``。
    public struct Limits: Sendable, Hashable {
        /// 识别输入的最大宽度（像素）。超长行会被压扁，但总比一张超宽图拖死推理好。
        public var maxRecognitionWidth: Int = 2048
        /// 识别输入的最小宽度（像素）。
        public var minRecognitionWidth: Int = 16
        /// 方向分类网络的输入宽度，PaddleOCR 的 `cls_image_shape` 是 [3, 48, 192]。
        public var classifierWidth: Int = 192
        /// 方向分类网络的输入高度。
        public var classifierHeight: Int = 48
        /// 识别网络的宽度要对齐到这个倍数——PP-OCRv4 rec 在宽度上下采样 8 倍，
        /// 对齐之后时间轴正好铺满裁剪宽度，不用补零，CTC → 横坐标的映射也就没有偏移。
        public var recognitionWidthAlignment: Int = 8

        public init() {}
    }

    // MARK: 归一化常量

    /// 检测网络的归一化参数。
    ///
    /// ⚠️ 计划的「检测」一节写的是 `(x/255 - 0.5) / 0.5`，但 PP-OCRv4 det 权重真正的
    /// 训练 / 推理配置（PaddleOCR `NormalizeImage` 的默认值）用的是 ImageNet 的均值方差。
    /// 实测换成 0.5/0.5 之后概率图会偏移，文本框的边界跟着变，自验样例里就多切出了
    /// 一个空格。这里按权重自己的配置走 ImageNet，是本实现对计划唯一的一处有意偏离。
    static let detectionMean = SIMD3<Float>(0.485, 0.456, 0.406)
    static let detectionStd = SIMD3<Float>(0.229, 0.224, 0.225)

    /// cls / rec 的归一化参数，`(x/255 - 0.5) / 0.5`，与计划一致。
    static let recognitionMean = SIMD3<Float>(0.5, 0.5, 0.5)
    static let recognitionStd = SIMD3<Float>(0.5, 0.5, 0.5)

    // MARK: 状态

    public let config: DetectionConfig
    public let limits: Limits
    public let bundle: ModelBundle

    private let detectionSession: LazyORTSession
    private let classificationSession: LazyORTSession?
    private let recognitionSession: LazyORTSession
    private let dictionary: [String]

    /// 识别是纯计算，中间没有 await；用一把锁把并发请求串起来，
    /// 同一个 `OrtSession` 就不会被两个任务同时 Run。
    private let lock = NSLock()
    private var decoder: CTCDecoder?

    /// - Parameters:
    ///   - bundle: 四个模型文件的路径。
    ///   - config: 检测 / 识别参数，默认用计划里的那套。
    ///   - limits: 工程性上下限，一般不用动。
    ///   - intraOpThreads: 每个 session 的算子内并行度。
    public init(
        bundle: ModelBundle,
        config: DetectionConfig = .default,
        limits: Limits = Limits(),
        intraOpThreads: Int = 2
    ) throws {
        guard let text = try? String(contentsOfFile: bundle.dictionary, encoding: .utf8) else {
            throw PPOCRError.dictionaryUnavailable(path: bundle.dictionary)
        }
        // 字典一行一个字符，末尾可能没有换行；空行是合法的（代表空格那一类），不要过滤。
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        guard lines.count > 1 else {
            throw PPOCRError.dictionaryUnavailable(path: bundle.dictionary)
        }

        self.bundle = bundle
        self.config = config
        self.limits = limits
        self.dictionary = lines
        self.detectionSession = LazyORTSession(modelPath: bundle.detection, intraOpThreads: intraOpThreads)
        self.classificationSession = bundle.classification.map {
            LazyORTSession(modelPath: $0, intraOpThreads: intraOpThreads)
        }
        self.recognitionSession = LazyORTSession(modelPath: bundle.recognition, intraOpThreads: intraOpThreads)
    }

    /// 自动在 ``ModelBundle/searchDirectories`` 里找模型；找不到返回 nil。
    public static func locating(
        config: DetectionConfig = .default,
        limits: Limits = Limits(),
        intraOpThreads: Int = 2
    ) throws -> PPOCREngine? {
        guard let bundle = ModelBundle.locate() else { return nil }
        return try PPOCREngine(bundle: bundle, config: config, limits: limits, intraOpThreads: intraOpThreads)
    }

    // MARK: - OCREngine

    public func recognize(image: CGImage, padding: Int) async throws -> OCRResult {
        // 整段都是同步计算，中间没有挂起点，所以持锁期间不会阻塞别的 await。
        try lock.withLock {
            try recognizeLocked(image: image, padding: padding)
        }
    }

    // MARK: - 主流程

    private func recognizeLocked(image: CGImage, padding: Int) throws -> OCRResult {
        let boxes = try detect(image: image)
        guard !boxes.isEmpty else { return .empty }

        var lines: [TextLine] = []
        lines.reserveCapacity(boxes.count)

        for box in boxes {
            if Task.isCancelled { return .empty }
            guard let line = try recognizeLine(image: image, quad: box.quad) else { continue }
            guard line.confidence >= config.dropScore, !line.text.isEmpty else { continue }
            lines.append(line)
        }
        guard !lines.isEmpty else { return .empty }

        // 契约要求：返回前把调用方加的留白减掉，坐标原点回到选区左上角。
        let shift = -CGFloat(padding)
        let shifted = lines.map { line in
            TextLine(
                chars: line.chars.map {
                    CharBox(
                        text: $0.text,
                        quad: $0.quad.translated(dx: shift, dy: shift),
                        confidence: $0.confidence,
                        kind: $0.kind
                    )
                },
                quad: line.quad.translated(dx: shift, dy: shift),
                text: line.text,
                confidence: line.confidence
            )
        }

        return LayoutAnalyzer().layout(lines: shifted)
    }

    // MARK: - 检测

    /// 跑 det 并做 DB 后处理，返回裁剪图像素坐标下的四点框。
    func detect(image: CGImage) throws -> [DetectedBox] {
        let originalSize = CGSize(width: image.width, height: image.height)
        let (inputWidth, inputHeight) = Self.detectionInputSize(
            for: originalSize,
            limitSideLen: config.limitSideLen
        )
        guard let resized = ImageOps.resize(image, width: inputWidth, height: inputHeight),
              let buffer = PixelBuffer(image: resized)
        else { throw PPOCRError.imageUnreadable }

        let tensor = buffer.nchw(mean: Self.detectionMean, std: Self.detectionStd)
        let (data, shape) = try detectionSession.run(
            input: tensor,
            shape: [1, 3, Int64(inputHeight), Int64(inputWidth)]
        )
        guard shape.count == 4, shape[1] == 1 else {
            throw PPOCRError.unexpectedOutputShape(stage: "det", shape: shape)
        }

        return DBPostprocess(config: config).boxes(
            from: data,
            mapWidth: Int(shape[3]),
            mapHeight: Int(shape[2]),
            targetSize: originalSize
        )
    }

    /// PaddleOCR `DetResizeForTest`（limit_type = max）：长边压到 `limitSideLen`，
    /// 两边再各自补到 32 的倍数。
    static func detectionInputSize(for size: CGSize, limitSideLen: Int) -> (width: Int, height: Int) {
        let width = max(1.0, Double(size.width))
        let height = max(1.0, Double(size.height))
        let longest = max(width, height)
        let ratio = longest > Double(limitSideLen) ? Double(limitSideLen) / longest : 1.0

        func align(_ value: Double) -> Int {
            max(32, Int((value * ratio / 32).rounded()) * 32)
        }
        return (align(width), align(height))
    }

    // MARK: - 单行识别

    /// 裁正 + 方向矫正 + 小字放大 + 识别 + CTC 反推字框。
    func recognizeLine(image: CGImage, quad: Quad) throws -> TextLine? {
        let topWidth = hypot(quad.topRight.x - quad.topLeft.x, quad.topRight.y - quad.topLeft.y)
        let bottomWidth = hypot(quad.bottomRight.x - quad.bottomLeft.x, quad.bottomRight.y - quad.bottomLeft.y)
        let leftHeight = hypot(quad.bottomLeft.x - quad.topLeft.x, quad.bottomLeft.y - quad.topLeft.y)
        let rightHeight = hypot(quad.bottomRight.x - quad.topRight.x, quad.bottomRight.y - quad.topRight.y)

        let cropWidth = Int(max(topWidth, bottomWidth).rounded())
        let cropHeight = Int(max(leftHeight, rightHeight).rounded())
        guard cropWidth >= 2, cropHeight >= 2 else { return nil }

        guard var crop = ImageOps.rectify(image, quad: quad, width: cropWidth, height: cropHeight) else {
            return nil
        }

        // 方向矫正：只有判为 180° 且置信度够高时才真的翻，模型拿不准就保持原样。
        // cls 是可选环节——它加载失败不该让整次识别失败，顶多是倒置的文本读不出来。
        // `LazyORTSession` 会缓存失败，所以这里的 try? 不会每行都去重试一遍。
        var flipped = false
        if let classificationSession,
           (try? isUpsideDown(crop, session: classificationSession)) == true {
            crop = ImageOps.rotate180(crop) ?? crop
            flipped = true
        }

        // 小字放大：先用 Lanczos 顶到 upscaleMinHeight（最多 upscaleMaxFactor 倍），
        // 再统一缩放到 recHeight。两步分开是为了让放大那一步走 Lanczos 而不是双线性。
        if crop.height < config.upscaleMinHeight {
            let wanted = Double(config.upscaleMinHeight) / Double(crop.height)
            let factor = min(Double(config.upscaleMaxFactor), wanted)
            crop = ImageOps.lanczosScale(crop, factor: factor) ?? crop
        }

        let targetHeight = config.recHeight
        let alignment = max(1, limits.recognitionWidthAlignment)
        let natural = Double(targetHeight) * Double(crop.width) / Double(crop.height)
        var targetWidth = Int((natural / Double(alignment)).rounded()) * alignment
        targetWidth = min(max(targetWidth, limits.minRecognitionWidth), limits.maxRecognitionWidth)
        targetWidth = max(alignment, (targetWidth / alignment) * alignment)

        guard let input = ImageOps.resize(crop, width: targetWidth, height: targetHeight),
              let buffer = PixelBuffer(image: input)
        else { return nil }

        let tensor = buffer.nchw(mean: Self.recognitionMean, std: Self.recognitionStd)
        let (data, shape) = try recognitionSession.run(
            input: tensor,
            shape: [1, 3, Int64(targetHeight), Int64(targetWidth)]
        )
        guard shape.count == 3, shape[0] == 1 else {
            throw PPOCRError.unexpectedOutputShape(stage: "rec", shape: shape)
        }
        let steps = Int(shape[1])
        let classes = Int(shape[2])
        let decoder = makeDecoder(classCount: classes)
        let symbols = decoder.decode(probabilities: data, steps: steps, classes: classes)
        guard !symbols.isEmpty else { return nil }

        let (units, rawText) = CTCDecoder.aggregate(symbols: symbols, steps: steps)
        let text = rawText.trimmingCharacters(in: .whitespaces)
        guard !units.isEmpty, !text.isEmpty else { return nil }

        // 整块倒置过的话，行框的顶点标签也要转半圈，topLeft 才仍然是阅读方向的左上角。
        let lineQuad = flipped ? Geometry2D.rotated180Labels(quad) : quad
        let chars = units.map { unit in
            CharBox(
                text: unit.text,
                quad: Geometry2D.slice(
                    quad,
                    from: unit.startFraction,
                    to: unit.endFraction,
                    flipped: flipped
                ),
                confidence: unit.confidence,
                kind: unit.kind
            )
        }
        let confidence = units.map(\.confidence).reduce(0, +) / Float(units.count)

        return TextLine(chars: chars, quad: lineQuad, text: text, confidence: confidence)
    }

    /// 方向分类：返回 true 表示这块文本是倒着的，应该转 180°。
    private func isUpsideDown(_ crop: CGImage, session: LazyORTSession) throws -> Bool {
        let height = limits.classifierHeight
        let width = limits.classifierWidth
        let scaled = min(width, max(1, Int((Double(height) * Double(crop.width) / Double(crop.height)).rounded())))
        guard let resized = ImageOps.resize(crop, width: scaled, height: height),
              let buffer = PixelBuffer(image: resized)
        else { return false }

        // PaddleOCR 把等比缩放后的图左对齐贴进 [3, 48, 192]，右边补 0。
        let plane = width * height
        var tensor = [Float](repeating: 0, count: 3 * plane)
        let source = buffer.nchw(mean: Self.recognitionMean, std: Self.recognitionStd)
        for channel in 0..<3 {
            for row in 0..<height {
                let sourceBase = channel * scaled * height + row * scaled
                let destinationBase = channel * plane + row * width
                for column in 0..<scaled {
                    tensor[destinationBase + column] = source[sourceBase + column]
                }
            }
        }

        let (data, shape) = try session.run(
            input: tensor,
            shape: [1, 3, Int64(height), Int64(width)]
        )
        guard shape.count == 2, shape[1] >= 2, data.count >= 2 else { return false }
        // 两个类别依次是 0° 和 180°。
        return data[1] > data[0] && data[1] >= config.clsThresh
    }

    private func makeDecoder(classCount: Int) -> CTCDecoder {
        if let decoder, decoder.charset.count == classCount { return decoder }
        let created = CTCDecoder(dictionary: dictionary, classCount: classCount)
        decoder = created
        return created
    }
}
