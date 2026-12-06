//
//  ModelBundle.swift
//  PixPin
//
//  PP-OCRv4 四个文件（det / cls / rec / 字典）的定位。
//  权重不进 git，用 Scripts/download_models.sh 拉到仓库根的 Models/。
//

import Foundation

/// 一套 PP-OCRv4 权重的路径。
public struct ModelBundle: Sendable, Hashable {

    /// 检测模型 `ch_PP-OCRv4_det_infer.onnx`。
    public var detection: String
    /// 方向分类模型 `ch_ppocr_mobile_v2.0_cls_infer.onnx`。传 nil 表示不做方向矫正。
    public var classification: String?
    /// 识别模型 `ch_PP-OCRv4_rec_infer.onnx`。
    public var recognition: String
    /// 字典 `ppocr_keys_v1.txt`，一行一个字符。
    public var dictionary: String

    public init(detection: String, classification: String?, recognition: String, dictionary: String) {
        self.detection = detection
        self.classification = classification
        self.recognition = recognition
        self.dictionary = dictionary
    }

    /// 官方文件名。``locate(in:)`` 先按这些名字找，找不到再按关键字模糊匹配。
    public enum FileName {
        public static let detection = "ch_PP-OCRv4_det_infer.onnx"
        public static let classification = "ch_ppocr_mobile_v2.0_cls_infer.onnx"
        public static let recognition = "ch_PP-OCRv4_rec_infer.onnx"
        public static let dictionary = "ppocr_keys_v1.txt"
    }

    /// 依次搜索的目录：`PIXPIN_MODELS_DIR` → .app 的 Resources/Models → 可执行文件上溯 6 层的
    /// Models/ → 当前工作目录的 Models/。
    public static var searchDirectories: [String] {
        var directories: [String] = []

        if let override = ProcessInfo.processInfo.environment["PIXPIN_MODELS_DIR"], !override.isEmpty {
            directories.append(override)
        }
        if let resources = Bundle.main.resourceURL {
            directories.append(resources.appendingPathComponent("Models").path)
        }

        var ancestor = URL(fileURLWithPath: CommandLine.arguments.first ?? "")
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
        for _ in 0..<6 {
            directories.append(ancestor.appendingPathComponent("Models").path)
            ancestor.deleteLastPathComponent()
        }
        directories.append(FileManager.default.currentDirectoryPath + "/Models")

        var seen = Set<String>()
        return directories.filter { seen.insert($0).inserted }
    }

    /// 在候选目录里找齐 det / rec / 字典（cls 可缺）。全都找不到时返回 nil。
    ///
    /// - Parameter directory: 指定目录；传 nil 就按 ``searchDirectories`` 依次找。
    public static func locate(in directory: String? = nil) -> ModelBundle? {
        let candidates = directory.map { [$0] } ?? searchDirectories
        for candidate in candidates {
            guard let bundle = resolve(directory: candidate) else { continue }
            return bundle
        }
        return nil
    }

    private static func resolve(directory: String) -> ModelBundle? {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        guard let entries = try? manager.contentsOfDirectory(atPath: directory) else { return nil }

        func find(exact: String, keywords: [String], suffix: String) -> String? {
            if entries.contains(exact) { return directory + "/" + exact }
            let match = entries.first { name in
                name.hasSuffix(suffix) && keywords.allSatisfy { name.lowercased().contains($0) }
            }
            return match.map { directory + "/" + $0 }
        }

        guard
            let detection = find(exact: FileName.detection, keywords: ["det"], suffix: ".onnx"),
            let recognition = find(exact: FileName.recognition, keywords: ["rec"], suffix: ".onnx"),
            let dictionary = find(exact: FileName.dictionary, keywords: ["keys"], suffix: ".txt")
        else { return nil }

        let classification = find(exact: FileName.classification, keywords: ["cls"], suffix: ".onnx")
        return ModelBundle(
            detection: detection,
            classification: classification,
            recognition: recognition,
            dictionary: dictionary
        )
    }
}
