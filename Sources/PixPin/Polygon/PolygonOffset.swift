//
//  PolygonOffset.swift
//  PixPin
//
//  Clipper2 C 接口的 Swift 外壳。DB 后处理的 unclip 步骤用它。
//

import CClipper2
import CoreGraphics
import Foundation

/// 多边形偏移失败的原因。
public enum PolygonOffsetError: Error, CustomStringConvertible, Sendable {
    /// 顶点数少于 3，或输入含 NaN / 无穷大。
    case invalidPolygon
    /// 膨胀后没有留下任何有效轮廓。
    case emptyResult
    /// Clipper2 内部抛异常（通常是坐标溢出）。
    case internalFailure

    public var description: String {
        switch self {
        case .invalidPolygon: "多边形至少需要 3 个有限坐标的顶点"
        case .emptyResult: "偏移结果为空"
        case .internalFailure: "Clipper2 内部错误"
        }
    }
}

/// Vatti 多边形偏移。
public enum PolygonOffset {

    /// 拐角样式，透传给 Clipper2。
    public enum JoinType: Sendable {
        case square, bevel, round, miter

        fileprivate var raw: PixPinJoinType {
            switch self {
            case .square: PixPinJoinTypeSquare
            case .bevel: PixPinJoinTypeBevel
            case .round: PixPinJoinTypeRound
            case .miter: PixPinJoinTypeMiter
            }
        }
    }

    /// vendored Clipper2 的版本号，例如 `"2.0.1"`。
    public static var clipperVersion: String {
        String(cString: pixpin_clipper_version())
    }

    /// 把一个闭合多边形向外（`delta > 0`）或向内（`delta < 0`）偏移。
    ///
    /// - Parameters:
    ///   - polygon: 顶点序列，不需要首尾重复。至少 3 个点。
    ///   - delta: 偏移距离，单位与输入坐标一致。
    ///   - joinType: 拐角样式，DB 后处理用 `.round`。
    ///   - arcTolerance: 圆角离散误差；0 表示用 Clipper2 默认值。
    ///   - miterLimit: 仅 `.miter` 生效；0 表示默认 2.0。
    /// - Returns: 偏移后的若干个多边形。通常只有一个，但凹多边形内缩时可能裂成多个。
    public static func offset(
        polygon: [CGPoint],
        delta: Double,
        joinType: JoinType = .round,
        arcTolerance: Double = 0,
        miterLimit: Double = 0
    ) throws -> [[CGPoint]] {
        guard polygon.count >= 3,
              polygon.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
        else { throw PolygonOffsetError.invalidPolygon }

        let input = polygon.map { PixPinPoint2D(x: Double($0.x), y: Double($0.y)) }
        var list = PixPinPolygonList()
        let status = input.withUnsafeBufferPointer { buffer in
            pixpin_offset_polygon(
                buffer.baseAddress,
                buffer.count,
                delta,
                joinType.raw,
                arcTolerance,
                miterLimit,
                &list
            )
        }
        defer { pixpin_polygon_list_free(&list) }

        switch status {
        case PixPinClipperStatusOK: break
        case PixPinClipperStatusInvalidArgument: throw PolygonOffsetError.invalidPolygon
        case PixPinClipperStatusEmptyResult: throw PolygonOffsetError.emptyResult
        default: throw PolygonOffsetError.internalFailure
        }

        guard let points = list.points, let counts = list.counts else {
            throw PolygonOffsetError.emptyResult
        }

        var result: [[CGPoint]] = []
        result.reserveCapacity(list.polygon_count)
        var offset = 0
        for i in 0..<list.polygon_count {
            let count = counts[i]
            var polygon: [CGPoint] = []
            polygon.reserveCapacity(count)
            for j in 0..<count {
                let p = points[offset + j]
                polygon.append(CGPoint(x: p.x, y: p.y))
            }
            offset += count
            result.append(polygon)
        }
        return result
    }

    /// DB 后处理的 unclip：按 `area * unclipRatio / perimeter` 向外膨胀。
    ///
    /// 这是计划里规定的膨胀距离公式，和 PaddleOCR 的 `pyclipper` 实现一致。
    ///
    /// - Parameters:
    ///   - polygon: 检测得到的收缩轮廓。
    ///   - unclipRatio: 见 ``DetectionConfig/unclipRatio``，默认 1.5。
    /// - Returns: 膨胀后顶点最多的那个轮廓。
    public static func unclip(polygon: [CGPoint], unclipRatio: Float) throws -> [CGPoint] {
        let area = abs(signedArea(polygon))
        let perimeter = self.perimeter(polygon)
        guard area > 0, perimeter > 0 else { throw PolygonOffsetError.invalidPolygon }

        let delta = area * Double(unclipRatio) / perimeter
        let expanded = try offset(polygon: polygon, delta: delta, joinType: .round)
        guard let best = expanded.max(by: { abs(signedArea($0)) < abs(signedArea($1)) }) else {
            throw PolygonOffsetError.emptyResult
        }
        return best
    }

    /// 鞋带公式算有符号面积。顺时针为负、逆时针为正（左上原点坐标系下相反）。
    public static func signedArea(_ polygon: [CGPoint]) -> Double {
        guard polygon.count >= 3 else { return 0 }
        var sum = 0.0
        for i in polygon.indices {
            let a = polygon[i]
            let b = polygon[(i + 1) % polygon.count]
            sum += Double(a.x) * Double(b.y) - Double(b.x) * Double(a.y)
        }
        return sum / 2
    }

    /// 闭合多边形的周长。
    public static func perimeter(_ polygon: [CGPoint]) -> Double {
        guard polygon.count >= 2 else { return 0 }
        var sum = 0.0
        for i in polygon.indices {
            let a = polygon[i]
            let b = polygon[(i + 1) % polygon.count]
            sum += Double(hypot(b.x - a.x, b.y - a.y))
        }
        return sum
    }
}
