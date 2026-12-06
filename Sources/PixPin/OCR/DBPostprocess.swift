//
//  DBPostprocess.swift
//  PixPin
//
//  PP-OCRv4 det（DBNet）概率图 → 文本四点框。
//  流程与 PaddleOCR 的 DBPostProcess 对齐：
//    二值化 → 连通域 → 最小外接矩形 → 框内均分筛选 → Vatti 膨胀 → 再取外接矩形 → 映回原图尺寸
//

import CoreGraphics
import Foundation

/// 一个检测候选框。
struct DetectedBox: Sendable, Hashable {
    /// 已经映射回「检测输入原图」像素坐标的四点框，顺序为 左上→右上→右下→左下。
    var quad: Quad
    /// 概率图上框内的平均分，0...1。
    var score: Float
}

/// DBNet 概率图的后处理。
struct DBPostprocess: Sendable {

    /// 概率图二值化阈值，见 ``DetectionConfig/thresh``。
    var thresh: Float
    /// 框内均分下限，见 ``DetectionConfig/boxThresh``。
    var boxThresh: Float
    /// Vatti 膨胀比例，见 ``DetectionConfig/unclipRatio``。
    var unclipRatio: Float
    /// 最短边下限（概率图像素），见 ``DetectionConfig/minBoxSize``。
    var minBoxSize: Int
    /// 单图最多保留多少个候选框，和 PaddleOCR 一致。
    var maxCandidates: Int = 1000

    init(config: DetectionConfig) {
        self.thresh = config.thresh
        self.boxThresh = config.boxThresh
        self.unclipRatio = config.unclipRatio
        self.minBoxSize = config.minBoxSize
    }

    init(thresh: Float, boxThresh: Float, unclipRatio: Float, minBoxSize: Int) {
        self.thresh = thresh
        self.boxThresh = boxThresh
        self.unclipRatio = unclipRatio
        self.minBoxSize = minBoxSize
    }

    /// 从概率图里抠出文本框。
    ///
    /// - Parameters:
    ///   - probability: 行主序的概率图，长度必须是 `mapWidth * mapHeight`。
    ///   - mapWidth: 概率图宽（= 检测网络的输入宽）。
    ///   - mapHeight: 概率图高。
    ///   - targetSize: 映射回去的尺寸，也就是喂给检测器之前那张图的像素尺寸。
    /// - Returns: 按 `score` 不排序、保持连通域发现顺序的候选框。
    func boxes(
        from probability: [Float],
        mapWidth: Int,
        mapHeight: Int,
        targetSize: CGSize
    ) -> [DetectedBox] {
        guard mapWidth > 0, mapHeight > 0, probability.count >= mapWidth * mapHeight else { return [] }

        let components = connectedComponents(
            probability: probability,
            width: mapWidth,
            height: mapHeight
        )

        let scaleX = Double(targetSize.width) / Double(mapWidth)
        let scaleY = Double(targetSize.height) / Double(mapHeight)

        var result: [DetectedBox] = []
        result.reserveCapacity(components.count)

        for component in components {
            guard let (corners, minSide) = Geometry2D.minAreaRect(component) else { continue }
            guard minSide >= Double(minBoxSize) else { continue }

            let score = boxScore(probability: probability, width: mapWidth, height: mapHeight, polygon: corners)
            guard score >= boxThresh else { continue }

            guard let expanded = try? PolygonOffset.unclip(polygon: corners, unclipRatio: unclipRatio),
                  let (expandedCorners, expandedMinSide) = Geometry2D.minAreaRect(expanded),
                  // PaddleOCR 这里用 min_size + 2：膨胀之后还这么细，多半是噪点。
                  expandedMinSide >= Double(minBoxSize + 2),
                  var quad = Geometry2D.orderedQuad(from: expandedCorners)
            else { continue }

            quad = Quad(
                topLeft: CGPoint(x: quad.topLeft.x * scaleX, y: quad.topLeft.y * scaleY),
                topRight: CGPoint(x: quad.topRight.x * scaleX, y: quad.topRight.y * scaleY),
                bottomRight: CGPoint(x: quad.bottomRight.x * scaleX, y: quad.bottomRight.y * scaleY),
                bottomLeft: CGPoint(x: quad.bottomLeft.x * scaleX, y: quad.bottomLeft.y * scaleY)
            )
            result.append(DetectedBox(quad: Geometry2D.clamped(quad, to: targetSize), score: score))

            if result.count >= maxCandidates { break }
        }

        return result
    }

    // MARK: - 私有

    /// 八连通的连通域标记，返回每个连通域的全部前景像素坐标（像素中心）。
    ///
    /// PaddleOCR 走 `cv2.findContours` 拿轮廓再求 minAreaRect；最小外接矩形只取决于凸包，
    /// 所以直接把整个连通域喂给凸包，结果等价，还省了一套轮廓追踪。
    private func connectedComponents(
        probability: [Float],
        width: Int,
        height: Int
    ) -> [[CGPoint]] {
        var visited = [Bool](repeating: false, count: width * height)
        var components: [[CGPoint]] = []
        var stack: [Int] = []

        for start in 0..<(width * height) {
            if visited[start] || probability[start] <= thresh { continue }

            visited[start] = true
            stack.removeAll(keepingCapacity: true)
            stack.append(start)
            var pixels: [CGPoint] = []

            while let index = stack.popLast() {
                let x = index % width
                let y = index / width
                pixels.append(CGPoint(x: Double(x), y: Double(y)))

                let xLower = max(0, x - 1)
                let xUpper = min(width - 1, x + 1)
                let yLower = max(0, y - 1)
                let yUpper = min(height - 1, y + 1)
                for ny in yLower...yUpper {
                    let row = ny * width
                    for nx in xLower...xUpper {
                        let neighbour = row + nx
                        if visited[neighbour] || probability[neighbour] <= thresh { continue }
                        visited[neighbour] = true
                        stack.append(neighbour)
                    }
                }
            }

            // 少于 4 个像素的连通域连矩形都凑不出来，直接丢。
            if pixels.count >= 4 {
                components.append(pixels)
            }
        }

        return components
    }

    /// PaddleOCR `box_score_fast`：多边形内概率的平均值。
    ///
    /// 在多边形的整数包围盒里逐行扫描填充，统计落在多边形内的像素概率均值。
    func boxScore(probability: [Float], width: Int, height: Int, polygon: [CGPoint]) -> Float {
        guard polygon.count >= 3 else { return 0 }
        let xs = polygon.map { Double($0.x) }
        let ys = polygon.map { Double($0.y) }
        let minX = max(0, Int(xs.min()!.rounded(.down)))
        let maxX = min(width - 1, Int(xs.max()!.rounded(.up)))
        let minY = max(0, Int(ys.min()!.rounded(.down)))
        let maxY = min(height - 1, Int(ys.max()!.rounded(.up)))
        guard minX <= maxX, minY <= maxY else { return 0 }

        var total: Double = 0
        var count = 0
        for y in minY...maxY {
            let centerY = Double(y) + 0.5
            // 奇偶规则求扫描线与多边形的交点。
            var crossings: [Double] = []
            for index in polygon.indices {
                let a = polygon[index]
                let b = polygon[(index + 1) % polygon.count]
                let ay = Double(a.y)
                let by = Double(b.y)
                guard (ay > centerY) != (by > centerY) else { continue }
                let t = (centerY - ay) / (by - ay)
                crossings.append(Double(a.x) + t * Double(b.x - a.x))
            }
            guard crossings.count >= 2 else { continue }
            crossings.sort()

            var pair = 0
            while pair + 1 < crossings.count {
                let left = max(Double(minX), crossings[pair])
                let right = min(Double(maxX) + 1, crossings[pair + 1])
                pair += 2
                guard right > left else { continue }
                let firstPixel = max(minX, Int((left - 0.5).rounded(.up)))
                let lastPixel = min(maxX, Int((right - 0.5).rounded(.down)))
                guard firstPixel <= lastPixel else { continue }
                let row = y * width
                for x in firstPixel...lastPixel {
                    total += Double(probability[row + x])
                    count += 1
                }
            }
        }

        guard count > 0 else { return 0 }
        return Float(total / Double(count))
    }
}
