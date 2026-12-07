import CoreGraphics
import Foundation
import simd

/// Where the finishing layers act, drawn from each face's landmarks: a port of `region_masks`
/// in the PC version's `enhance.py`. Eight soft masks on a canvas 1/q of the frame:
///   0 under-eye crescents (dark circles)   4 the open eyes
///   1 nose-to-mouth folds                  5 cheek blush
///   2 lips                                 6 highlights (nose bridge, forehead, chin)
///   3 inside of the mouth (teeth)          7 shade (under the cheekbones, nose sides)
/// The masks move with the tracked landmarks and are blurred in proportion to the face.
enum RegionMasks {
    static let channels = 8
    typealias Point = SIMD2<Double>

    private static let eyeL = [35, 36, 33, 37, 39, 42, 40, 41]      // outer corner, lower lid ..., inner corner, upper lid ...
    private static let eyeR = [93, 91, 87, 90, 89, 95, 94, 96]
    private static let lidL = [35, 36, 33, 37, 39], lidR = [93, 91, 87, 90, 89]     // lower lids, outer -> inner
    private static let mouthOuter = [52, 64, 63, 71, 67, 68, 61, 58, 59, 53, 56, 55]
    private static let mouthInner = [65, 66, 62, 70, 69, 57, 60, 54]
    private static let noseTip = 86, alaL = 77, alaR = 83, cornerL = 52, cornerR = 61
    /// How soft each mask's edge is, in face units (1 = distance between the eyes).
    private static let softness: [Double] = [0.07, 0.06, 0.012, 0.01, 0.008, 0.10, 0.06, 0.08]

    struct Canvas {
        var width = 0
        var height = 0
        var planes: [[Float]] = []      // `channels` planes, 0...1
        /// The part that holds anything (x0, y0, x1, y1 on the canvas).
        var used: (Int, Int, Int, Int)?
        /// Distance between the eyes of the largest face, in frame pixels.
        var eyeDistance = 0.0
    }

    private struct Frame {
        var o: Point, u: Point, v: Point, d: Double
        func at(_ x: Double, _ y: Double) -> Point { o + d * (x * u + y * v) }
    }

    private static func frame(_ lm: [Point]) -> Frame {
        let l = eyeL.reduce(Point.zero) { $0 + lm[$1] } / Double(eyeL.count)
        let r = eyeR.reduce(Point.zero) { $0 + lm[$1] } / Double(eyeR.count)
        let d = simd_length(r - l) + 1e-6
        let u = (r - l) / d
        return Frame(o: (l + r) / 2, u: u, v: Point(-u.y, u.x), d: d)
    }

    private struct Slots: @unchecked Sendable {
        let all: UnsafeMutableBufferPointer<[Float]>
        init(_ all: UnsafeMutableBufferPointer<[Float]>) { self.all = all }
    }

    /// `faces`: landmarks in frame pixels and each face's fade (0...1). Returns nil with nothing to draw.
    /// `steady` (one per face, 0...1) fades the small masks that would visibly trail behind a
    /// fast-moving face: under-eye, folds, lips, mouth and eyes. The broad soft ones stay.
    static func draw(faces: [(lm: [Point], gain: Double)], steady: [Double] = [], width: Int, height: Int, q: Int = 4) -> Canvas? {
        let wq = (width + q - 1) / q, hq = (height + q - 1) / q
        var canvas = Canvas(width: wq, height: hq,
                            planes: [[Float]](repeating: [Float](repeating: 0, count: wq * hq), count: channels))
        for (number, face) in faces.enumerated() where face.gain > 0.01 && face.lm.count == 106 {
            let full = frame(face.lm)
            guard full.d >= 24 else { continue }          // a tiny face: nothing useful to draw
            canvas.eyeDistance = max(canvas.eyeDistance, full.d)
            let lm = face.lm.map { $0 / Double(q) }
            let f = frame(lm)
            // the face's own rectangle on the canvas
            var lo = Point(.infinity, .infinity), hi = Point(-.infinity, -.infinity)
            for sx in [-1.6, 1.6] {
                for sy in [-1.2, 2.3] {
                    lo = simd_min(lo, f.at(sx, sy))
                    hi = simd_max(hi, f.at(sx, sy))
                }
            }
            let x0 = max(0, Int(lo.x.rounded(.down))), y0 = max(0, Int(lo.y.rounded(.down)))
            let x1 = min(wq, Int(hi.x.rounded(.up))), y1 = min(hq, Int(hi.y.rounded(.up)))
            let rw = x1 - x0, rh = y1 - y0
            guard rw >= 4, rh >= 4 else { continue }
            let off = Point(Double(x0), Double(y0))
            func local(_ p: Point) -> CGPoint {
                let r = p - off
                return CGPoint(x: r.x.rounded(), y: r.y.rounded())
            }
            func thick(_ x: Double) -> CGFloat { CGFloat(max(1, Int((x * f.d).rounded()))) }
            let angle = atan2(f.u.y, f.u.x)

            // the eight masks don't need each other: drawn and softened side by side
            var softs = [[Float]](repeating: [], count: channels)
            softs.withUnsafeMutableBufferPointer { slots in
              let slots = Slots(slots)
              DispatchQueue.concurrentPerform(iterations: channels) { channel in
                var pixels = [UInt8](repeating: 0, count: rw * rh)
                let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
                    guard let ctx = CGContext(data: raw.baseAddress, width: rw, height: rh, bitsPerComponent: 8, bytesPerRow: rw,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                    // rows from the top, like the frame; half a pixel so whole coordinates are pixel centres
                    ctx.translateBy(x: 0, y: CGFloat(rh))
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.translateBy(x: 0.5, y: 0.5)
                    ctx.setLineCap(.round)
                    ctx.setLineJoin(.round)
                    // OpenCV, which the PC version draws with, counts the pixels on a shape's edge as
                    // inside it and draws lines a little wider than asked: the same is done here, so
                    // the masks have the sizes the strengths were tuned for.
                    func fill(_ points: [CGPoint], _ value: CGFloat) {
                        guard points.count > 2 else { return }
                        ctx.setFillColor(gray: value, alpha: 1)
                        ctx.setStrokeColor(gray: value, alpha: 1)
                        ctx.setLineWidth(1)
                        ctx.beginPath()
                        ctx.addLines(between: points)
                        ctx.closePath()
                        ctx.drawPath(using: .fillStroke)
                    }
                    func stroke(_ points: [CGPoint], _ value: CGFloat, _ width: CGFloat) {
                        ctx.setStrokeColor(gray: value, alpha: 1)
                        ctx.setLineWidth(width + (width <= 2 ? 0.5 : 1.2))
                        ctx.beginPath()
                        ctx.addLines(between: points)
                        ctx.strokePath()
                    }
                    func oval(_ centre: Point, _ a: CGFloat, _ b: CGFloat, _ turn: Double, _ value: CGFloat) {
                        let c = local(centre)
                        ctx.saveGState()
                        ctx.translateBy(x: c.x, y: c.y)
                        ctx.rotate(by: CGFloat(turn))
                        ctx.setFillColor(gray: value, alpha: 1)
                        ctx.fillEllipse(in: CGRect(x: -a - 0.5, y: -b - 0.5, width: 2 * a + 1, height: 2 * b + 1))
                        ctx.restoreGState()
                    }
                    switch channel {
                    case 0:     // under-eye crescents: the lower lid, moved down 0.05 ... 0.30
                        for lid in [lidL, lidR] {
                            let top = lid.map { local(lm[$0] + f.d * 0.05 * f.v) }
                            let bottom = lid.reversed().map { i -> CGPoint in
                                let r = lm[i] - f.o
                                return local(f.at(simd_dot(r, f.u) / f.d * 0.97, simd_dot(r, f.v) / f.d + 0.30))
                            }
                            fill(top + bottom, 1)
                        }
                    case 1:     // folds: from beside the nostril to just outside the mouth corner, bowed outwards
                        for (ala, corner, sign) in [(alaL, cornerL, -1.0), (alaR, cornerR, 1.0)] {
                            let a = lm[ala] + f.d * (sign * 0.08 * f.u + 0.02 * f.v)
                            let c = lm[corner] + f.d * (sign * 0.10 * f.u + 0.06 * f.v)
                            let mid = (a + c) / 2 + f.d * sign * 0.07 * f.u
                            stroke([local(a), local(mid), local(c)], 1, thick(0.10))
                        }
                    case 2:
                        fill(mouthOuter.map { local(lm[$0]) }, 1)
                        fill(mouthInner.map { local(lm[$0]) }, 0)
                    case 3:
                        fill(mouthInner.map { local(lm[$0]) }, 1)
                    case 4:     // open eyes only
                        for eye in [eyeL, eyeR] {
                            let outline = hull(eye.map { lm[$0] })
                            let open = min(1, max(0, (area(outline) / (f.d * f.d) - 0.015) / 0.02))
                            if open > 0 { fill(outline.map(local), CGFloat(open)) }
                        }
                    case 5:     // blush on the cheek apples
                        for sign in [-1.0, 1.0] {
                            oval(f.at(sign * 0.62, 0.58), thick(0.20), thick(0.13), angle - sign * 12 * .pi / 180, 1)
                        }
                    case 6:
                        stroke([local(f.at(0, -0.02)), local(lm[noseTip] - f.d * 0.08 * f.v)], 1, thick(0.07))
                        oval(f.at(0, -0.62), thick(0.22), thick(0.12), angle, 0.8)
                        oval(f.at(0, 1.68), thick(0.11), thick(0.06), angle, 0.7)
                    default:    // cheekbone hollows and the sides of the nose
                        for sign in [-1.0, 1.0] {
                            stroke([local(f.at(sign * 0.98, 0.70)), local(f.at(sign * 0.62, 0.98))], 1, thick(0.12))
                            stroke([local(f.at(sign * 0.13, 0.12)), local(f.at(sign * 0.17, 0.50))], 0.6, thick(0.05))
                        }
                    }
                    return true
                }
                guard drawn else { return }
                slots.all[channel] = BodyMask.gaussian(pixels.map { Float($0) / 255 }, width: rw, height: rh,
                                                       sigma: max(0.6, softness[channel] * f.d))
              }
            }
            for channel in 0..<channels where softs[channel].count == rw * rh {
                let soft = softs[channel]
                let calm = number < steady.count ? min(1, max(0, steady[number])) : 1
                let gain = Float(face.gain * (channel <= 4 ? calm : 1))
                for y in 0..<rh {
                    for x in 0..<rw {
                        let i = (y0 + y) * wq + x0 + x
                        canvas.planes[channel][i] = max(canvas.planes[channel][i], soft[y * rw + x] * gain)
                    }
                }
            }
            if let u = canvas.used {
                canvas.used = (min(u.0, x0), min(u.1, y0), max(u.2, x1), max(u.3, y1))
            } else {
                canvas.used = (x0, y0, x1, y1)
            }
        }
        return canvas.used == nil ? nil : canvas
    }

    /// The canvas as two four-channel pictures (masks 0-3 and 4-7), a byte each.
    static func packed(_ canvas: Canvas) -> ([UInt8], [UInt8]) {
        let n = canvas.width * canvas.height
        var a = [UInt8](repeating: 0, count: n * 4), b = [UInt8](repeating: 0, count: n * 4)
        guard let used = canvas.used else { return (a, b) }
        for y in used.1..<used.3 {
            for x in used.0..<used.2 {
                let i = y * canvas.width + x
                for c in 0..<4 {
                    a[4 * i + c] = UInt8(min(255, max(0, canvas.planes[c][i] * 255 + 0.5)))
                    b[4 * i + c] = UInt8(min(255, max(0, canvas.planes[c + 4][i] * 255 + 0.5)))
                }
            }
        }
        return (a, b)
    }

    /// The convex outline of a few points (their order can cross itself).
    static func hull(_ points: [Point]) -> [Point] {
        let sorted = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        guard sorted.count > 2 else { return sorted }
        func cross(_ o: Point, _ a: Point, _ b: Point) -> Double { (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x) }
        var lower: [Point] = [], upper: [Point] = []
        for p in sorted {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        for p in sorted.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    static func area(_ polygon: [Point]) -> Double {
        var sum = 0.0
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            sum += a.x * b.y - b.x * a.y
        }
        return abs(sum) / 2
    }
}
