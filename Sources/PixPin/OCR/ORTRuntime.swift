//
//  ORTRuntime.swift
//  PixPin
//
//  ONNX Runtime C API 的极薄 Swift 封装。只提供三件事：
//    1. 创建 env（进程内共享一个）
//    2. 懒加载 session（第一次真正用到模型时才打开文件）
//    3. 用 Float 数组 + shape 跑一次前向，拿回 (Float 数组, shape)
//
//  libonnxruntime.dylib 在**运行时 dlopen**，不参与链接，所以没下载 dylib 也能
//  `swift build`；真用的时候缺库会抛 ``ORTError/runtimeUnavailable(searched:)``。
//

import COnnxRuntime
import Darwin
import Foundation

// MARK: - 错误

public enum ORTError: Error, CustomStringConvertible, Sendable {
    /// 找不到或打不开 libonnxruntime.dylib。`searched` 是依次试过的路径。
    case runtimeUnavailable(searched: [String], underlying: String?)
    /// dylib 里没有 `OrtGetApiBase` 符号，多半不是 ONNX Runtime。
    case missingEntryPoint
    /// 运行时 dylib 太旧，不支持编译时头文件的 API 版本。
    case apiVersionUnsupported(headerVersion: UInt32, runtimeVersion: String)
    /// 模型文件不存在。
    case modelNotFound(path: String)
    /// ONNX Runtime 自己报的错。
    case ort(code: Int32, message: String)
    /// `data.count` 和 `shape` 的元素数对不上。
    case shapeMismatch(elementCount: Int, shape: [Int64])
    /// 输出不是 float32 张量（本封装只处理 float32）。
    case unsupportedOutputType(name: String, rawType: Int32)
    /// 请求的输入/输出名不在模型里。
    case unknownTensorName(String, available: [String])

    public var description: String {
        switch self {
        case .runtimeUnavailable(let searched, let underlying):
            // 第一行是给工具栏的短句；完整搜索路径留在后面，日志里看得到。
            var text = "找不到 libonnxruntime.dylib"
            text += "\n试过：\n  - " + searched.joined(separator: "\n  - ")
            if let underlying { text += "\ndlopen: \(underlying)" }
            text += "\n跑一下 Scripts/fetch_onnxruntime.sh，或设置 PIXPIN_ORT_DYLIB 环境变量。"
            return text
        case .missingEntryPoint:
            return "dylib 里没有 OrtGetApiBase 符号"
        case .apiVersionUnsupported(let headerVersion, let runtimeVersion):
            return "ONNX Runtime \(runtimeVersion) 不支持头文件的 API 版本 \(headerVersion)，请升级 dylib"
        case .modelNotFound(let path):
            return "模型文件不存在：\(path)"
        case .ort(let code, let message):
            return "ONNX Runtime 错误 \(code)：\(message)"
        case .shapeMismatch(let elementCount, let shape):
            return "数据长度 \(elementCount) 与 shape \(shape) 不匹配"
        case .unsupportedOutputType(let name, let rawType):
            return "输出 \(name) 的元素类型 \(rawType) 不是 float32"
        case .unknownTensorName(let name, let available):
            return "模型里没有名为 \(name) 的张量，可用：\(available.joined(separator: ", "))"
        }
    }
}

// MARK: - 张量

/// 一个 float32 张量：扁平数据 + 维度。
///
/// 数据按**行主序（NCHW）**排列，和 ONNX Runtime 的内存布局一致。
public struct ORTTensor: Sendable, Hashable {
    public var data: [Float]
    public var shape: [Int64]

    public init(data: [Float], shape: [Int64]) {
        self.data = data
        self.shape = shape
    }

    /// `shape` 各维度的乘积。
    public var elementCount: Int {
        shape.reduce(1) { $0 * Int($1) }
    }

    /// `data.count` 和 `shape` 是否自洽。
    public var isConsistent: Bool {
        elementCount == data.count
    }
}

// MARK: - dylib 加载

/// 负责 dlopen 并缓存 `OrtApi` 函数表。进程内只做一次。
public enum ORTRuntime {

    private final class Loader: @unchecked Sendable {
        static let shared = Loader()
        private let lock = NSLock()
        private var cached: Result<Resolved, ORTError>?

        struct Resolved {
            let api: UnsafePointer<OrtApi>
            let path: String
            let version: String
        }

        func resolve() -> Result<Resolved, ORTError> {
            lock.lock()
            defer { lock.unlock() }
            if let cached { return cached }
            let result = Self.doResolve()
            cached = result
            return result
        }

        private static func doResolve() -> Result<Resolved, ORTError> {
            let candidates = ORTRuntime.searchPaths
            var handle: UnsafeMutableRawPointer?
            var loadedPath = ""
            var lastError: String?

            var blockingError: String?
            for path in candidates {
                if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                    handle = h
                    loadedPath = path
                    break
                }
                let message = dlerror().map { String(cString: $0) }
                lastError = message
                // 后面的候选经常只是「文件不存在」。签名 / Team ID 这类才是真正挡住加载的原因。
                if let message, blockingError == nil, !ORTRuntime.isMissingFile(message) {
                    blockingError = message
                }
            }

            guard let handle else {
                return .failure(.runtimeUnavailable(
                    searched: candidates,
                    underlying: blockingError ?? lastError
                ))
            }

            guard let symbol = dlsym(handle, "OrtGetApiBase") else {
                return .failure(.missingEntryPoint)
            }
            typealias GetApiBase = @convention(c) () -> UnsafePointer<OrtApiBase>?
            let getApiBase = unsafeBitCast(symbol, to: GetApiBase.self)
            guard let base = getApiBase() else {
                return .failure(.missingEntryPoint)
            }

            let version = base.pointee.GetVersionString
                .flatMap { $0() }
                .map { String(cString: $0) } ?? "unknown"

            // 先按头文件版本要，拿不到就逐级降级——ORT 保证低版本 API 是前缀兼容的。
            let headerVersion = pixpin_ort_header_api_version()
            var api: UnsafePointer<OrtApi>?
            var requested = headerVersion
            while requested >= 1 {
                if let candidate = base.pointee.GetApi?(requested) {
                    api = candidate
                    break
                }
                requested -= 1
            }
            guard let api else {
                return .failure(.apiVersionUnsupported(headerVersion: headerVersion, runtimeVersion: version))
            }

            return .success(Resolved(api: api, path: loadedPath, version: version))
        }
    }

    /// dlopen 依次尝试的路径。
    ///
    /// 顺序：`PIXPIN_ORT_DYLIB` → `.app` 的 Frameworks → 仓库 `Vendor/onnxruntime`
    /// （含 `#filePath` 回仓库根；DerivedData 裸进程上溯可执行文件到不了仓库）
    /// → 可执行文件旁边 → `@rpath` / dyld 默认搜索。
    ///
    /// 每个目录都会先试 `libonnxruntime.dylib`，再试 `libonnxruntime.*.dylib`。
    public static var searchPaths: [String] {
        var paths: [String] = []

        if let override = ProcessInfo.processInfo.environment["PIXPIN_ORT_DYLIB"], !override.isEmpty {
            paths.append(override)
        }

        // 打包后的 .app：Contents/MacOS/PixPin 旁边的 Contents/Frameworks/。
        if let frameworks = Bundle.main.privateFrameworksPath {
            appendLibraries(in: frameworks, to: &paths)
        }
        let executableDir = URL(fileURLWithPath: CommandLine.arguments.first ?? "")
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
        appendLibraries(
            in: executableDir.deletingLastPathComponent().appendingPathComponent("Frameworks").path,
            to: &paths
        )

        // `#filePath` 编进二进制，Xcode DerivedData 里也能回到仓库。
        if let sourceTree = sourceTreeVendorDirectory {
            appendLibraries(in: sourceTree, to: &paths)
        }
        var ancestor = executableDir
        for _ in 0..<6 {
            appendLibraries(in: ancestor.appendingPathComponent("Vendor/onnxruntime/lib").path, to: &paths)
            ancestor.deleteLastPathComponent()
        }
        appendLibraries(
            in: FileManager.default.currentDirectoryPath + "/Vendor/onnxruntime/lib",
            to: &paths
        )

        appendLibraries(in: executableDir.path, to: &paths)

        // 交给 dyld 按 @rpath / DYLD_LIBRARY_PATH / 系统目录找。
        paths.append("@rpath/libonnxruntime.dylib")
        paths.append("libonnxruntime.dylib")
        appendLibraries(in: "/opt/homebrew/lib", to: &paths)
        appendLibraries(in: "/usr/local/lib", to: &paths)

        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    /// 一个目录里要尝试的库文件名。目录不存在时仍返回无版本号的名字，方便报错列出搜过的位置。
    static func libraryFileNames(in directory: String) -> [String] {
        let canonical = "libonnxruntime.dylib"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return [canonical]
        }
        let versioned = entries.filter { name in
            name.hasPrefix("libonnxruntime.") && name.hasSuffix(".dylib")
        }.sorted()
        return [canonical] + versioned
    }

    /// 本文件的编译期路径向上找到含 `Package.swift` 的目录，再取 `Vendor/onnxruntime/lib`。
    private static var sourceTreeVendorDirectory: String? {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let manager = FileManager.default
        for _ in 0..<8 {
            if manager.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                return directory.appendingPathComponent("Vendor/onnxruntime/lib").standardizedFileURL.path
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { return nil }
            directory = parent
        }
        return nil
    }

    private static func appendLibraries(in directory: String, to paths: inout [String]) {
        let dir = URL(fileURLWithPath: directory).standardizedFileURL.path
        for name in libraryFileNames(in: dir) {
            paths.append(dir + "/" + name)
        }
    }

    /// dyld 在文件根本不存在时的报错。其它失败（签名、Team ID）要单独留下来。
    private static func isMissingFile(_ message: String) -> Bool {
        message.contains("no such file") || message.contains("image not found")
    }

    /// 拿到 `OrtApi` 函数表。第一次调用会 dlopen，之后走缓存（含失败缓存）。
    public static func api() throws -> UnsafePointer<OrtApi> {
        try Loader.shared.resolve().get().api
    }

    /// 已加载 dylib 的绝对路径；还没加载成功时为 nil。
    public static var loadedPath: String? {
        try? Loader.shared.resolve().get().path
    }

    /// 运行时 ONNX Runtime 的版本串，例如 `"1.32.0"`；还没加载成功时为 nil。
    public static var runtimeVersion: String? {
        try? Loader.shared.resolve().get().version
    }

    /// 编译时头文件的 `ORT_API_VERSION`。
    public static var headerAPIVersion: UInt32 { pixpin_ort_header_api_version() }

    /// 自检：能加载就返回一行人类可读的描述，不能加载就抛出带搜索路径的错误。
    ///
    /// 这是「smoke 路径」的入口——不需要任何模型文件就能跑。
    @discardableResult
    public static func preflight() throws -> String {
        let resolved = try Loader.shared.resolve().get()
        return "ONNX Runtime \(resolved.version)（头文件 API v\(headerAPIVersion)）@ \(resolved.path)"
    }

    /// 把 `OrtStatus*` 转成 Swift Error。`nil` 表示成功。
    static func check(_ status: OpaquePointer?, _ api: UnsafePointer<OrtApi>) throws {
        guard let status else { return }
        defer { api.pointee.ReleaseStatus(status) }
        let code = api.pointee.GetErrorCode(status)
        let message = api.pointee.GetErrorMessage(status).map { String(cString: $0) } ?? "<no message>"
        throw ORTError.ort(code: Int32(code.rawValue), message: message)
    }
}

// MARK: - Env

/// `OrtEnv` 的持有者。ONNX Runtime 建议一个进程只建一个。
public final class ORTEnv: @unchecked Sendable {
    let api: UnsafePointer<OrtApi>
    let handle: OpaquePointer

    /// - Parameters:
    ///   - logName: 日志标识，出现在 ORT 自己打的日志里。
    ///   - logLevel: 默认只打警告及以上，避免刷屏。
    public init(
        logName: String = "PixPin",
        logLevel: OrtLoggingLevel = ORT_LOGGING_LEVEL_WARNING
    ) throws {
        let api = try ORTRuntime.api()
        self.api = api
        var handle: OpaquePointer?
        try ORTRuntime.check(api.pointee.CreateEnv(logLevel, logName, &handle), api)
        guard let handle else { throw ORTError.ort(code: -1, message: "CreateEnv 返回了空指针") }
        self.handle = handle
    }

    deinit {
        api.pointee.ReleaseEnv(handle)
    }

    /// 进程内共享的 env。第一次访问时创建；创建失败的话每次访问都会重新尝试。
    public static func shared() throws -> ORTEnv {
        try SharedBox.instance.get()
    }

    private final class SharedBox: @unchecked Sendable {
        static let instance = SharedBox()
        private let lock = NSLock()
        private var env: ORTEnv?

        func get() throws -> ORTEnv {
            lock.lock()
            defer { lock.unlock() }
            if let env { return env }
            let created = try ORTEnv()
            env = created
            return created
        }
    }
}

// MARK: - Session

/// 一个已打开的 ONNX 模型。
///
/// `ORTSession` **不是线程安全的**：ONNX Runtime 允许并发 Run，但本封装的
/// 输入输出缓冲区复用不保证。调用方（``OCRScheduler``）本来就串行执行。
public final class ORTSession {
    private let api: UnsafePointer<OrtApi>
    private let env: ORTEnv
    private let handle: OpaquePointer
    private let options: OpaquePointer
    private let memoryInfo: OpaquePointer

    /// 模型声明的输入名，顺序与模型一致。
    public let inputNames: [String]
    /// 模型声明的输出名，顺序与模型一致。
    public let outputNames: [String]

    /// - Parameters:
    ///   - env: 共享的 ``ORTEnv``。
    ///   - modelPath: .onnx 文件的绝对路径。
    ///   - intraOpThreads: 单算子内部并行度。PP-OCRv4 mobile 在 M 系列上 1~2 就够，
    ///     开太多反而和主线程抢核。
    public init(env: ORTEnv, modelPath: String, intraOpThreads: Int = 1) throws {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw ORTError.modelNotFound(path: modelPath)
        }
        let api = env.api
        self.api = api
        self.env = env

        var options: OpaquePointer?
        try ORTRuntime.check(api.pointee.CreateSessionOptions(&options), api)
        guard let options else { throw ORTError.ort(code: -1, message: "CreateSessionOptions 返回了空指针") }
        self.options = options
        try ORTRuntime.check(api.pointee.SetIntraOpNumThreads(options, Int32(max(1, intraOpThreads))), api)
        try ORTRuntime.check(api.pointee.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL), api)

        var handle: OpaquePointer?
        try ORTRuntime.check(api.pointee.CreateSession(env.handle, modelPath, options, &handle), api)
        guard let handle else { throw ORTError.ort(code: -1, message: "CreateSession 返回了空指针") }
        self.handle = handle

        var memoryInfo: OpaquePointer?
        try ORTRuntime.check(api.pointee.CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memoryInfo), api)
        guard let memoryInfo else { throw ORTError.ort(code: -1, message: "CreateCpuMemoryInfo 返回了空指针") }
        self.memoryInfo = memoryInfo

        self.inputNames = try Self.names(api: api, session: handle, isInput: true)
        self.outputNames = try Self.names(api: api, session: handle, isInput: false)
    }

    deinit {
        api.pointee.ReleaseMemoryInfo(memoryInfo)
        api.pointee.ReleaseSession(handle)
        api.pointee.ReleaseSessionOptions(options)
    }

    /// 跑一次前向。
    ///
    /// - Parameters:
    ///   - inputs: 输入名 → 张量。名字必须是 ``inputNames`` 里的。
    ///   - outputs: 想要的输出名；传 nil 表示全要。
    /// - Returns: 输出名 → 张量。
    public func run(inputs: [String: ORTTensor], outputs: [String]? = nil) throws -> [String: ORTTensor] {
        for (name, tensor) in inputs {
            guard inputNames.contains(name) else {
                throw ORTError.unknownTensorName(name, available: inputNames)
            }
            guard tensor.isConsistent else {
                throw ORTError.shapeMismatch(elementCount: tensor.data.count, shape: tensor.shape)
            }
        }
        let wanted = outputs ?? outputNames
        for name in wanted where !outputNames.contains(name) {
            throw ORTError.unknownTensorName(name, available: outputNames)
        }

        let orderedInputs = inputs.map { ($0.key, $0.value) }

        // 输入张量直接借用 Swift 数组的内存，Run 期间不会被释放。
        var values: [OpaquePointer?] = []
        defer { for v in values { if let v { api.pointee.ReleaseValue(v) } } }

        var buffers: [UnsafeMutableBufferPointer<Float>] = []
        defer { for b in buffers { b.deallocate() } }

        for (_, tensor) in orderedInputs {
            let buffer = UnsafeMutableBufferPointer<Float>.allocate(capacity: max(1, tensor.data.count))
            _ = buffer.initialize(from: tensor.data)
            buffers.append(buffer)

            var value: OpaquePointer?
            try tensor.shape.withUnsafeBufferPointer { shapePtr in
                try ORTRuntime.check(
                    api.pointee.CreateTensorWithDataAsOrtValue(
                        memoryInfo,
                        UnsafeMutableRawPointer(buffer.baseAddress!),
                        tensor.data.count * MemoryLayout<Float>.size,
                        shapePtr.baseAddress,
                        shapePtr.count,
                        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
                        &value
                    ),
                    api
                )
            }
            values.append(value)
        }

        let inputCStrings = orderedInputs.map { strdup($0.0) }
        let outputCStrings = wanted.map { strdup($0) }
        defer {
            inputCStrings.forEach { free($0) }
            outputCStrings.forEach { free($0) }
        }

        var outputValues = [OpaquePointer?](repeating: nil, count: wanted.count)
        defer { for v in outputValues { if let v { api.pointee.ReleaseValue(v) } } }

        try inputCStrings.withUnsafeBufferPointer { inNames in
            try values.withUnsafeBufferPointer { inValues in
                try outputCStrings.withUnsafeBufferPointer { outNames in
                    try outputValues.withUnsafeMutableBufferPointer { outValues in
                        try ORTRuntime.check(
                            api.pointee.Run(
                                handle,
                                nil,
                                inNames.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: UnsafePointer<CChar>?.self) },
                                inValues.baseAddress,
                                inValues.count,
                                outNames.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: UnsafePointer<CChar>?.self) },
                                outNames.count,
                                outValues.baseAddress
                            ),
                            api
                        )
                    }
                }
            }
        }

        var result: [String: ORTTensor] = [:]
        for (index, name) in wanted.enumerated() {
            guard let value = outputValues[index] else { continue }
            result[name] = try readFloatTensor(value, name: name)
        }
        return result
    }

    /// 单输入单输出模型的便捷写法：喂一个 Float 数组 + shape，拿回 (Float 数组, shape)。
    ///
    /// PP-OCRv4 的 det / cls / rec 三个模型都是单入单出，日常用这个就够。
    public func run(input data: [Float], shape: [Int64]) throws -> (data: [Float], shape: [Int64]) {
        guard let inputName = inputNames.first else {
            throw ORTError.ort(code: -1, message: "模型没有输入")
        }
        guard let outputName = outputNames.first else {
            throw ORTError.ort(code: -1, message: "模型没有输出")
        }
        let outputs = try run(
            inputs: [inputName: ORTTensor(data: data, shape: shape)],
            outputs: [outputName]
        )
        guard let tensor = outputs[outputName] else {
            throw ORTError.unknownTensorName(outputName, available: Array(outputs.keys))
        }
        return (tensor.data, tensor.shape)
    }

    // MARK: 私有

    private func readFloatTensor(_ value: OpaquePointer, name: String) throws -> ORTTensor {
        var info: OpaquePointer?
        try ORTRuntime.check(api.pointee.GetTensorTypeAndShape(value, &info), api)
        guard let info else { throw ORTError.ort(code: -1, message: "GetTensorTypeAndShape 返回了空指针") }
        defer { api.pointee.ReleaseTensorTypeAndShapeInfo(info) }

        var elementType = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED
        try ORTRuntime.check(api.pointee.GetTensorElementType(info, &elementType), api)
        guard elementType == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT else {
            throw ORTError.unsupportedOutputType(name: name, rawType: Int32(elementType.rawValue))
        }

        var rank = 0
        try ORTRuntime.check(api.pointee.GetDimensionsCount(info, &rank), api)
        var shape = [Int64](repeating: 0, count: rank)
        if rank > 0 {
            try shape.withUnsafeMutableBufferPointer { buffer in
                try ORTRuntime.check(api.pointee.GetDimensions(info, buffer.baseAddress, rank), api)
            }
        }

        let count = shape.reduce(1) { $0 * Int($1) }
        var raw: UnsafeMutableRawPointer?
        try ORTRuntime.check(api.pointee.GetTensorMutableData(value, &raw), api)
        guard let raw, count > 0 else { return ORTTensor(data: [], shape: shape) }

        let typed = raw.assumingMemoryBound(to: Float.self)
        return ORTTensor(data: Array(UnsafeBufferPointer(start: typed, count: count)), shape: shape)
    }

    private static func names(
        api: UnsafePointer<OrtApi>,
        session: OpaquePointer,
        isInput: Bool
    ) throws -> [String] {
        var allocator: UnsafeMutablePointer<OrtAllocator>?
        try ORTRuntime.check(api.pointee.GetAllocatorWithDefaultOptions(&allocator), api)
        guard let allocator else { return [] }

        var count = 0
        try ORTRuntime.check(
            isInput
                ? api.pointee.SessionGetInputCount(session, &count)
                : api.pointee.SessionGetOutputCount(session, &count),
            api
        )

        var result: [String] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            var cString: UnsafeMutablePointer<CChar>?
            try ORTRuntime.check(
                isInput
                    ? api.pointee.SessionGetInputName(session, index, allocator, &cString)
                    : api.pointee.SessionGetOutputName(session, index, allocator, &cString),
                api
            )
            guard let cString else { continue }
            result.append(String(cString: cString))
            _ = api.pointee.AllocatorFree(allocator, cString)
        }
        return result
    }
}

// MARK: - 懒加载 Session

/// 按需打开的 ``ORTSession``。
///
/// 模型加载有几十到几百毫秒的代价，而用户可能一次也不触发识别，
/// 所以构造这个对象是零成本的，第一次 ``session()`` 才真的打开文件。
/// 加载失败会被缓存，避免每次截图都去重试一个不存在的路径。
public final class LazyORTSession: @unchecked Sendable {
    public let modelPath: String
    public let intraOpThreads: Int

    private let lock = NSLock()
    private var cached: Result<ORTSession, ORTError>?

    public init(modelPath: String, intraOpThreads: Int = 1) {
        self.modelPath = modelPath
        self.intraOpThreads = intraOpThreads
    }

    /// 是否已经成功加载过。
    public var isLoaded: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .success = cached { return true }
        return false
    }

    /// 拿到 session，必要时先加载。
    public func session() throws -> ORTSession {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return try cached.get() }
        do {
            let created = try ORTSession(
                env: ORTEnv.shared(),
                modelPath: modelPath,
                intraOpThreads: intraOpThreads
            )
            cached = .success(created)
            return created
        } catch let error as ORTError {
            cached = .failure(error)
            throw error
        }
    }

    /// 丢弃已加载的 session（以及失败缓存），下次 ``session()`` 重新加载。
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        cached = nil
    }

    /// 便捷前向：懒加载 + 单入单出。
    public func run(input data: [Float], shape: [Int64]) throws -> (data: [Float], shape: [Int64]) {
        try session().run(input: data, shape: shape)
    }
}
