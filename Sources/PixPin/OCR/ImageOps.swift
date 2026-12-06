//
//  ImageOps.swift
//  PixPin
//
//  OCR 前处理的像素操作：取 RGBA8、按四点透视裁正、Lanczos 放大、缩放到网络输入尺寸、
//  以及转成 NCHW float32。全部走 CoreGraphics / CoreImage，不引入 OpenCV。
//

import CoreGraphics
import CoreImage
import Foundation

/// 8 位 RGBA 像素块，左上原点、Y 轴向下，与 `CGImage` 的像素顺序一致。
///
/// alpha 通道被忽略（`noneSkipLast`），所以不用处理预乘；画之前先铺白，
/// 这样透视裁剪越界的边角是白底而不是黑底，不会被识别网络当成笔画。
struct PixelBuffer {
    let width: Int
    let height: Int
    /// `width * height * 4` 字节，每像素 R,G,B,X。
    let bytes: [UInt8]

    init?(image: CGImage) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            let full = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(full)
            context.interpolationQuality = .high
            context.draw(image, in: full)
            return true
        }
        guard drawn else { return nil }

        self.width = width
        self.height = height
        self.bytes = bytes
    }

    /// 转成 NCHW 的 float32：每通道做 `(x / 255 - mean) / std`。
    func nchw(mean: SIMD3<Float>, std: SIMD3<Float>) -> [Float] {
        let plane = width * height
        var output = [Float](repeating: 0, count: 3 * plane)
        bytes.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                for channel in 0..<3 {
                    let scale = 1 / (std[channel] * 255)
                    let bias = -mean[channel] / std[channel]
                    let base = channel * plane
                    for index in 0..<plane {
                        destination[base + index] = Float(source[index * 4 + channel]) * scale + bias
                    }
                }
            }
        }
        return output
    }
}

/// 识别链路里用到的图像变换。
enum ImageOps {

    /// Lanczos 缩放要用的 CIContext。创建代价不小，进程内复用一个。
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// 按四点把文本块裁正成 `width × height` 的正置图。
    ///
    /// 检测框来自 minAreaRect，是旋转矩形而不是一般四边形，所以一个仿射变换就足够精确；
    /// 比 `CIPerspectiveCorrection` 好的地方是输出尺寸完全可控、不会被 extent 带偏。
    ///
    /// `quad` 的顶点顺序必须是契约规定的 左上→右上→右下→左下（左上原点、Y 向下）。
    static func rectify(_ image: CGImage, quad: Quad, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }

        // 以 topLeft 为原点，e1 指向右、e2 指向下；输出 (x, y) 对应源图 TL + (x/w)·e1 + (y/h)·e2。
        let e1 = CGPoint(x: quad.topRight.x - quad.topLeft.x, y: quad.topRight.y - quad.topLeft.y)
        let e2 = CGPoint(x: quad.bottomLeft.x - quad.topLeft.x, y: quad.bottomLeft.y - quad.topLeft.y)
        let determinant = Double(e1.x * e2.y - e2.x * e1.y)
        guard abs(determinant) > 1e-9 else { return nil }

        let w = Double(width)
        let h = Double(height)
        // M = diag(w, h) · [e1 e2]⁻¹，把源图（Y 向下）映到输出（Y 向下）。
        let a = w * Double(e2.y) / determinant
        let c = -w * Double(e2.x) / determinant
        let b = -h * Double(e1.y) / determinant
        let d = h * Double(e1.x) / determinant
        let tx = -(a * Double(quad.topLeft.x) + c * Double(quad.topLeft.y))
        let ty = -(b * Double(quad.topLeft.x) + d * Double(quad.topLeft.y))
        let mapping = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        context.interpolationQuality = .high

        // CTM 由内向外叠：输出 Y 向上 → 输出 Y 向下 → 源图 Y 向下 → 源图 Y 向上。
        context.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(height)))
        context.concatenate(mapping)
        context.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(image.height)))
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))

        return context.makeImage()
    }

    /// 双线性/高质量重采样到指定尺寸。缩小走这条路。
    static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        return context.makeImage()
    }

    /// Lanczos 等比放大。小字送识别前用它，比双线性保边。失败时回退到 ``resize(_:width:height:)``。
    static func lanczosScale(_ image: CGImage, factor: Double) -> CGImage? {
        guard factor > 1.0001 else { return image }
        let targetWidth = max(1, Int((Double(image.width) * factor).rounded()))
        let targetHeight = max(1, Int((Double(image.height) * factor).rounded()))

        let input = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CILanczosScaleTransform") else {
            return resize(image, width: targetWidth, height: targetHeight)
        }
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(factor, forKey: kCIInputScaleKey)
        filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
        guard let output = filter.outputImage else {
            return resize(image, width: targetWidth, height: targetHeight)
        }
        let rect = CGRect(x: 0, y: 0, width: CGFloat(targetWidth), height: CGFloat(targetHeight))
        guard let scaled = ciContext.createCGImage(output, from: rect) else {
            return resize(image, width: targetWidth, height: targetHeight)
        }
        return scaled
    }

    /// 原地旋转 180°。`cls` 判为倒置时用。
    static func rotate180(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.translateBy(x: CGFloat(width), y: CGFloat(height))
        context.rotate(by: .pi)
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        return context.makeImage()
    }
}
