//
//  OCRScheduler.swift
//  PixPin
//
//  ⚠️ 共享类型契约。``AppDelegate`` 消费 deliveries()，``PPOCREngine`` 提供 ``OCREngine``。
//

import CoreGraphics
import Foundation

/// 包一层 `CGImage`，让它能跨 actor 边界传递。
///
/// `CGImage` 创建后不可变，并发读是安全的，只是 CoreGraphics 没给它加 `Sendable` 标注。
public struct SendableImage: @unchecked Sendable {
    public let cgImage: CGImage
    public init(_ cgImage: CGImage) { self.cgImage = cgImage }
}

/// 识别失败的描述。`any Error` 不是 `Sendable`，所以跨边界时降级成字符串。
public struct OCRFailure: Error, Sendable, Hashable {
    public let message: String
    public init(message: String) { self.message = message }
    public init(_ error: any Error) { self.message = String(describing: error) }
}

/// 一次识别的结果或失败。
public enum OCROutcome: Sendable {
    case success(OCRResult)
    case failure(OCRFailure)
}

/// 串行执行 OCR、并丢弃过期结果的调度器。
///
/// 使用方式：
/// ```swift
/// let scheduler = OCRScheduler(engine: StubOCREngine())
/// Task {
///     for await delivery in await scheduler.deliveries() {
///         guard case .success(let result) = delivery.outcome else { continue }
///         await MainActor.run { overlay.apply(result) }
///     }
/// }
/// let generation = await scheduler.submit(image: cropped, padding: 16)
/// ```
///
/// 每次 ``submit(image:padding:)`` 把 ``currentGeneration`` 加一并取消上一个任务；
/// 回调抵达时 generation 不等于当前值就直接丢弃，保证用户快速连选时不会收到旧结果。
public actor OCRScheduler {

    /// 投递给订阅方的一条结果。
    public struct Delivery: Sendable {
        /// 产生它的那次 ``OCRScheduler/submit(image:padding:)`` 返回的序号。
        public let generation: UInt64
        public let outcome: OCROutcome

        public init(generation: UInt64, outcome: OCROutcome) {
            self.generation = generation
            self.outcome = outcome
        }
    }

    private var engine: any OCREngine
    private var currentGeneration: UInt64 = 0
    private var runningTask: Task<Void, Never>?
    private var continuations: [UUID: AsyncStream<Delivery>.Continuation] = [:]
    private var callback: (@Sendable (Delivery) -> Void)?

    public init(engine: any OCREngine = StubOCREngine()) {
        self.engine = engine
    }

    /// 当前 generation。提交过 n 次就是 n，没提交过是 0。
    public var generation: UInt64 { currentGeneration }

    /// 替换识别引擎。模型下载完成后从 ``StubOCREngine`` 换成真引擎时用。
    public func setEngine(_ engine: any OCREngine) {
        self.engine = engine
    }

    /// 设置一个直接回调。和 ``deliveries()`` 可以共存，两边都会收到。
    public func setCallback(_ callback: (@Sendable (Delivery) -> Void)?) {
        self.callback = callback
    }

    /// 订阅结果流。可以多次调用，每个调用方拿到独立的流；
    /// 流被取消或释放时自动注销。
    public func deliveries() -> AsyncStream<Delivery> {
        let (stream, continuation) = AsyncStream<Delivery>.makeStream()
        let id = UUID()
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        return stream
    }

    /// 提交一张裁剪好的图去识别，返回这次请求的 generation。
    ///
    /// - Parameters:
    ///   - image: 已按 `padding` 加好留白的选区裁剪图（物理像素）。
    ///   - padding: 实际加到的留白像素数，会原样转交给 ``OCREngine/recognize(image:padding:)``。
    @discardableResult
    public func submit(image: CGImage, padding: Int) -> UInt64 {
        currentGeneration &+= 1
        let generation = currentGeneration
        let engine = self.engine
        let wrapped = SendableImage(image)

        runningTask?.cancel()
        runningTask = Task { [weak self] in
            let outcome = await Self.run(engine: engine, image: wrapped, padding: padding)
            if Task.isCancelled { return }
            await self?.finish(generation: generation, outcome: outcome)
        }
        return generation
    }

    /// 丢弃所有在途结果。用户按 Esc 退出定格时调用。
    public func cancelAll() {
        runningTask?.cancel()
        runningTask = nil
        currentGeneration &+= 1
    }

    /// 结束结果流。App 退出时调用。
    public func finish() {
        runningTask?.cancel()
        runningTask = nil
        for continuation in continuations.values { continuation.finish() }
        continuations.removeAll()
        callback = nil
    }

    // MARK: - 私有

    /// 故意写成 `nonisolated static`：引擎调用在全局执行器上跑，
    /// 非 Sendable 的 `CGImage` 就不需要穿越 actor 边界。
    private nonisolated static func run(
        engine: any OCREngine,
        image: SendableImage,
        padding: Int
    ) async -> OCROutcome {
        do {
            return .success(try await engine.recognize(image: image.cgImage, padding: padding))
        } catch {
            return .failure(OCRFailure(error))
        }
    }

    private func finish(generation: UInt64, outcome: OCROutcome) {
        // 过期结果直接丢弃：用户已经重新选区了。
        guard generation == currentGeneration else { return }
        runningTask = nil
        let delivery = Delivery(generation: generation, outcome: outcome)
        for continuation in continuations.values { continuation.yield(delivery) }
        callback?(delivery)
    }

    private func removeContinuation(_ id: UUID) {
        continuations[id] = nil
    }
}
