//
//  Geometry2D.swift
//  PixPin
//
//  DB 后处理和 CTC 字框都要用的小几何工具：凸包、最小面积外接矩形、
//  以及沿文本框上下边插值切出子四边形。
//

import CoreGraphics
import Foundation

enum Geometry2D {

    /// Andrew monotone chain 凸包，返回逆时针（在 Y 向下的屏幕坐标系里看是顺时针）顶点，首尾不重复。
    static func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 2 else { return points }
        let sorted = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }

        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
            Double(a.x - o.x) * Double(b.y - o.y) - Double(a.y - o.y) * Double(b.x - o.x)
        }

        var lower: [CGPoint] = []
        for point in sorted {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], point) <= 0 {
                lower.removeLast()
            }
            lower.append(point)
        }

        var upper: [CGPoint] = []
        for point in sorted.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], point) <= 0 {
                upper.removeLast()
            }
            upper.append(point)
        }

        lower.removeLast()
        upper.removeLast()
        let hull = lower + upper
        return hull.isEmpty ? points : hull
    }

    /// 旋转卡壳求最小面积外接矩形。
    ///
    /// - Returns: 四个顶点（沿矩形边顺序，起点不定）和最短边长；点数不足时返回 nil。
    static func minAreaRect(_ points: [CGPoint]) -> (corners: [CGPoint], minSide: Double)? {
        let hull = convexHull(points)
        guard hull.count >= 2 else { return nil }
        if hull.count == 2 {
            let corners = [hull[0], hull[1], hull[1], hull[0]]
            return (corners, 0)
        }

        var best: (corners: [CGPoint], area: Double, minSide: Double)?
        for index in hull.indices {
            let a = hull[index]
            let b = hull[(index + 1) % hull.count]
            let edge = CGPoint(x: b.x - a.x, y: b.y - a.y)
            let length = hypot(Double(edge.x), Double(edge.y))
            guard length > 1e-12 else { continue }
            let ux = Double(edge.x) / length
            let uy = Double(edge.y) / length
            // 法线方向（右手系旋转 90°）。
            let vx = -uy
            let vy = ux

            var minU = Double.greatestFiniteMagnitude
            var maxU = -Double.greatestFiniteMagnitude
            var minV = Double.greatestFiniteMagnitude
            var maxV = -Double.greatestFiniteMagnitude
            for point in hull {
                let pu = Double(point.x) * ux + Double(point.y) * uy
                let pv = Double(point.x) * vx + Double(point.y) * vy
                minU = min(minU, pu); maxU = max(maxU, pu)
                minV = min(minV, pv); maxV = max(maxV, pv)
            }

            let width = maxU - minU
            let height = maxV - minV
            let area = width * height
            if best == nil || area < best!.area {
                func point(_ u: Double, _ v: Double) -> CGPoint {
                    CGPoint(x: u * ux + v * vx, y: u * uy + v * vy)
                }
                let corners = [
                    point(minU, minV),
                    point(maxU, minV),
                    point(maxU, maxV),
                    point(minU, maxV)
                ]
                best = (corners, area, min(width, height))
            }
        }

        guard let best else { return nil }
        return (best.corners, best.minSide)
    }

    /// 把最小外接矩形的四个顶点按契约顺序重排成 左上→右上→右下→左下。
    ///
    /// 和 PaddleOCR `get_mini_boxes` 一致：先按 x 排序，左边两点里 y 小的是左上、
    /// y 大的是左下；右边两点同理。水平文本下这就是正确的阅读顺序。
    static func orderedQuad(from corners: [CGPoint]) -> Quad? {
        guard corners.count == 4 else { return nil }
        let sorted = corners.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        let (topLeft, bottomLeft) = sorted[0].y <= sorted[1].y
            ? (sorted[0], sorted[1])
            : (sorted[1], sorted[0])
        let (topRight, bottomRight) = sorted[2].y <= sorted[3].y
            ? (sorted[2], sorted[3])
            : (sorted[3], sorted[2])
        return Quad(topLeft: topLeft, topRight: topRight, bottomRight: bottomRight, bottomLeft: bottomLeft)
    }

    /// 沿文本框的上、下边按归一化横向区间 `[u0, u1]` 插值，切出一个子四边形。
    ///
    /// CTC 把时间步映射成裁剪图里的横向比例后，用这个函数把比例变回屏幕上的四点框。
    ///
    /// - Parameter flipped: 识别前裁剪图被 `cls` 旋转过 180°。此时时间轴是在倒置图上跑的，
    ///   要先把比例镜像回去（`u → 1 - u`），顶点标签也要转半圈，
    ///   使 `topLeft` 仍然是屏幕上阅读方向的左上角。
    static func slice(_ quad: Quad, from u0: Double, to u1: Double, flipped: Bool = false) -> Quad {
        let lower = min(u0, u1)
        let upper = max(u0, u1)

        func top(_ u: Double) -> CGPoint {
            CGPoint(
                x: quad.topLeft.x + (quad.topRight.x - quad.topLeft.x) * CGFloat(u),
                y: quad.topLeft.y + (quad.topRight.y - quad.topLeft.y) * CGFloat(u)
            )
        }
        func bottom(_ u: Double) -> CGPoint {
            CGPoint(
                x: quad.bottomLeft.x + (quad.bottomRight.x - quad.bottomLeft.x) * CGFloat(u),
                y: quad.bottomLeft.y + (quad.bottomRight.y - quad.bottomLeft.y) * CGFloat(u)
            )
        }

        if flipped {
            let s0 = 1 - upper
            let s1 = 1 - lower
            return Quad(
                topLeft: bottom(s1),
                topRight: bottom(s0),
                bottomRight: top(s0),
                bottomLeft: top(s1)
            )
        }
        return Quad(
            topLeft: top(lower),
            topRight: top(upper),
            bottomRight: bottom(upper),
            bottomLeft: bottom(lower)
        )
    }

    /// 把 `quad` 的顶点标签转半圈，用于 `cls` 判定整块文本倒置时把行框摆正。
    static func rotated180Labels(_ quad: Quad) -> Quad {
        Quad(
            topLeft: quad.bottomRight,
            topRight: quad.bottomLeft,
            bottomRight: quad.topLeft,
            bottomLeft: quad.topRight
        )
    }

    /// 每个顶点都夹到 `[0, size]` 里。检测框被 Vatti 膨胀后可能越出裁剪图。
    static func clamped(_ quad: Quad, to size: CGSize) -> Quad {
        func clamp(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: min(max(point.x, 0), size.width),
                y: min(max(point.y, 0), size.height)
            )
        }
        return Quad(
            topLeft: clamp(quad.topLeft),
            topRight: clamp(quad.topRight),
            bottomRight: clamp(quad.bottomRight),
            bottomLeft: clamp(quad.bottomLeft)
        )
    }
}
