import Accelerate
import CoreGraphics
import Foundation

/// A locked BGRA frame (a `CVPixelBuffer`'s memory while it is locked).
struct BGRAImage {
    let data: UnsafeMutableRawPointer
    let width: Int
    let height: Int
    let rowBytes: Int
}

enum ImageOps {
    /// Scales `rect` (in image pixels; may reach outside the image) to `outW × outH` BGRA bytes.
    /// What lies outside the image is black, like OpenCV's `warpAffine(borderValue=0)`.
    static func crop(_ image: BGRAImage, rect: CGRect, outW: Int, outH: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: outW * outH * 4)
        guard rect.width > 0, rect.height > 0 else { return out }
        let x0 = max(0, Int(rect.minX.rounded(.down))), y0 = max(0, Int(rect.minY.rounded(.down)))
        let x1 = min(image.width, Int(rect.maxX.rounded(.up))), y1 = min(image.height, Int(rect.maxY.rounded(.up)))
        guard x1 > x0, y1 > y0 else { return out }
        let sx = Double(outW) / Double(rect.width), sy = Double(outH) / Double(rect.height)
        let dx0 = max(0, Int(((Double(x0) - Double(rect.minX)) * sx).rounded()))
        let dx1 = min(outW, Int(((Double(x1) - Double(rect.minX)) * sx).rounded()))
        let dy0 = max(0, Int(((Double(y0) - Double(rect.minY)) * sy).rounded()))
        let dy1 = min(outH, Int(((Double(y1) - Double(rect.minY)) * sy).rounded()))
        guard dx1 > dx0, dy1 > dy0 else { return out }
        var source = vImage_Buffer(
            data: image.data + y0 * image.rowBytes + x0 * 4,
            height: vImagePixelCount(y1 - y0), width: vImagePixelCount(x1 - x0), rowBytes: image.rowBytes)
        out.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var target = vImage_Buffer(
                data: base + dy0 * outW * 4 + dx0 * 4,
                height: vImagePixelCount(dy1 - dy0), width: vImagePixelCount(dx1 - dx0), rowBytes: outW * 4)
            vImageScale_ARGB8888(&source, &target, nil, vImage_Flags(kvImageNoFlags))
        }
        return out
    }

    /// BGRA bytes → a planar RGB float tensor (1×3×h×w), each channel `value * gain + offset`.
    static func tensor(_ bgra: [UInt8], width: Int, height: Int,
                       gain: SIMD3<Float>, offset: SIMD3<Float>) -> NSMutableData {
        let count = width * height
        let data = NSMutableData(length: count * 3 * MemoryLayout<Float>.stride)!
        let out = data.mutableBytes.bindMemory(to: Float.self, capacity: count * 3)
        bgra.withUnsafeBufferPointer { px in
            for i in 0..<count {
                let p = i * 4
                out[i] = Float(px[p + 2]) * gain.x + offset.x                 // R
                out[count + i] = Float(px[p + 1]) * gain.y + offset.y         // G
                out[2 * count + i] = Float(px[p]) * gain.z + offset.z         // B
            }
        }
        return data
    }

    /// A box filter of radius `r` with the edges repeated (the Python `box`), in place.
    static func box(_ values: inout [Float], width: Int, height: Int, radius r: Int) {
        guard r >= 1, width > 0, height > 0 else { return }
        let k = Float(2 * r + 1)
        var line = [Float](repeating: 0, count: max(width, height))
        values.withUnsafeMutableBufferPointer { v in
            for y in 0..<height {                                   // along rows
                let row = y * width
                for x in 0..<width { line[x] = v[row + x] }
                var sum: Float = 0
                for i in -r...r { sum += line[min(max(i, 0), width - 1)] }
                for x in 0..<width {
                    v[row + x] = sum / k
                    sum += line[min(x + r + 1, width - 1)] - line[max(x - r, 0)]
                }
            }
            for x in 0..<width {                                    // along columns
                for y in 0..<height { line[y] = v[y * width + x] }
                var sum: Float = 0
                for i in -r...r { sum += line[min(max(i, 0), height - 1)] }
                for y in 0..<height {
                    v[y * width + x] = sum / k
                    sum += line[min(y + r + 1, height - 1)] - line[max(y - r, 0)]
                }
            }
        }
    }

    /// Two box passes, about a Gaussian (the Python `blur`).
    static func blur(_ values: [Float], width: Int, height: Int, radius: Float) -> [Float] {
        var out = values
        let r = max(1, Int(radius))
        box(&out, width: width, height: height, radius: r)
        box(&out, width: width, height: height, radius: r)
        return out
    }
}
