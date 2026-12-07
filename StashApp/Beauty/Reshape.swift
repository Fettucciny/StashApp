import Foundation
import simd

/// Landmark-driven face reshaping, a port of the PC version's `reshape.py` and of `warp` /
/// `local_limit_t` in `video_test.py`: each adjustment moves a group of the 106 landmarks, a ring
/// of fixed points around the face holds hair and background still, a Gaussian-weighted blend
/// turns that into a displacement for every position, and a limiter softens it wherever the
/// picture would be stretched or squeezed too much.
///
/// Landmark layout (InsightFace 2d106det): 0-32 jaw contour (0 = chin), 33-42 left eye,
/// 43-51 left brow, 52-71 mouth, 72-86 nose, 87-96 right eye, 97-105 right brow.
/// "Face units": origin between the eyes, 1 = distance between the eye centres, y towards the chin.
enum Reshape {
    typealias Point = SIMD2<Double>

    /// Slider values (0 = off, 1 = strong); the defaults are the user's picks on the PC.
    struct Settings {
        var slim = 0.75, vchin = 0.45, chin = 0.0, short = 0.0, eyes = 0.75, eyeDistance = 0.0
        var nose = 0.45, mouth = 0.0, forehead = 0.0
        var noseWing = 0.45, noseBridge = 0.3, noseRoot = 0.0, noseTip = 0.3, noseLength = 0.0

        func scaled(_ g: Double) -> Settings {
            Settings(slim: slim * g, vchin: vchin * g, chin: chin * g, short: short * g, eyes: eyes * g,
                     eyeDistance: eyeDistance * g, nose: nose * g, mouth: mouth * g, forehead: forehead * g,
                     noseWing: noseWing * g, noseBridge: noseBridge * g, noseRoot: noseRoot * g,
                     noseTip: noseTip * g, noseLength: noseLength * g)
        }
    }

    /// A face's own proportions (1.0 = the classic ideal).
    struct Ratios {
        var nose = 1.0, eyes = 1.0, face = 1.15, jaw = 0.64
    }

    /// How much of each slider this face gets (0 = the feature is already ideal).
    struct Adapt {
        var nose = 1.0, eyes = 1.0, slim = 1.0, vchin = 1.0
    }

    struct Axes {
        var o: Point, u: Point, v: Point, d: Double

        func toFace(_ p: Point) -> Point {
            let q = p - o
            return Point(simd_dot(q, u), simd_dot(q, v)) / d
        }

        func fromFace(_ p: Point) -> Point { o + (u * p.x + v * p.y) * d }
    }

    static let contour = 0..<33, eyeL = 33..<43, browL = 43..<52, mouth = 52..<72
    static let nose = 72..<87, eyeR = 87..<97, browR = 97..<106
    static let sigma = 0.32     // blend radius in face units
    static let still = 0.35     // weight of "stay where you are"

    static func axes(_ lm: [Point], _ kps: [Point]) -> Axes {
        let o = (kps[0] + kps[1]) / 2
        var u = kps[1] - kps[0]
        let d = simd_length(u)
        u /= max(d, 1e-6)
        var v = Point(-u.y, u.x)
        if simd_dot(lm[0] - o, v) < 0 { v = -v }
        return Axes(o: o, u: u, v: v, d: d)
    }

    static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    private static func clip(_ x: Double) -> Double { min(1, max(0, x)) }

    private static func span(_ values: [Double]) -> Double { (values.max() ?? 0) - (values.min() ?? 0) }

    static func proportions(_ lm: [Point], _ kps: [Point]) -> Ratios {
        let a = axes(lm, kps)
        let p = lm.map(a.toFace)
        let lx = eyeL.map { p[$0].x }, rx = eyeR.map { p[$0].x }
        let inner = max(1e-3, rx.min()! - lx.max()!)
        let noseRatio = abs(p[77].x - p[83].x) / inner
        let eyes = ((span(lx) + span(rx)) / 2) / max(1e-3, abs(p[1].x - p[17].x) / 5)
        let width = span(contour.map { p[$0].x })
        let brows = (Array(browL) + Array(browR)).map { p[$0].y }
        let length = max(1e-3, p[0].y - brows.reduce(0, +) / Double(brows.count))
        let jaw = abs(p[4].x - p[20].x) / max(1e-3, width)
        return Ratios(nose: noseRatio, eyes: eyes, face: width / length, jaw: jaw)
    }

    static func adapt(_ r: Ratios) -> Adapt {
        Adapt(nose: clip((r.nose - 1.0) / 0.3),
              eyes: r.eyes < 0.65 ? 0.5 : clip((1.05 - r.eyes) / 0.3),
              slim: clip((r.face - 0.92) / 0.23),
              vchin: clip((r.jaw - 0.52) / 0.12))
    }

    /// Everything needed to evaluate one face's displacement anywhere in the picture.
    struct FaceWarp {
        var axes: Axes
        var source: [Point] = []        // face units
        var target: [Point] = []
        var sigmas: [Double] = []
        var lens: [(centre: Point, radius: Double, strength: Double)] = []
        var cx = 0.0, cy = 0.0, ax = 1.0, ay = 1.0
        var yaw = 1.0
        /// False when nothing moves (all sliders at zero for this face).
        var moves = false

        // single-precision copies for the per-position loop
        private var tx: [Float] = [], ty: [Float] = [], vx: [Float] = [], vy: [Float] = [], inv: [Float] = []

        /// `reshape.targets`. `adapt` nil: work the factors out from these landmarks.
        init(lm: [Point], kps: [Point], settings: Settings, adapt: Adapt?) {
            let a = Reshape.axes(lm, kps)
            axes = a
            let p = lm.map(a.toFace)
            var t = p
            let ad = adapt ?? Reshape.adapt(Reshape.proportions(lm, kps))
            var s = settings
            s.eyes *= ad.eyes
            s.slim *= ad.slim
            s.vchin *= ad.vchin
            s.nose *= ad.nose
            s.noseWing *= ad.nose
            s.noseBridge *= ad.nose
            s.noseRoot *= ad.nose
            s.noseTip *= ad.nose

            let cxs = Reshape.contour.map { p[$0].x }
            let cmin = cxs.min()!, cmax = cxs.max()!
            cx = (cmax + cmin) / 2
            let chinY = p[0].y
            // a turned face has a short half: everything is scaled down for it
            let left = cx - cmin, right = cmax - cx
            yaw = Reshape.clip((min(left, right) / max(left, right, 1e-6) - 0.35) / 0.45)
            let k = s.scaled(yaw)

            for i in Reshape.contour {
                let c = p[i]
                // slim: the contour towards the centre line, mostly at cheeks and jaw
                let wy = smoothstep(0.2, 1.0, c.y) * (1 - 0.6 * smoothstep(1.5, 1.9, c.y))
                t[i].x -= 0.13 * k.slim * (c.x - cx) * wy
                // V chin: the lower jaw narrower still
                t[i].x -= 0.10 * k.vchin * (c.x - cx) * smoothstep(1.1, 1.7, c.y)
                // chin length
                if k.chin != 0, chinY > 1.3 { t[i].y += 0.12 * k.chin * smoothstep(1.3, chinY, c.y) }
            }
            if k.short != 0 {
                for group in [Reshape.contour, Reshape.mouth, Reshape.nose] {
                    for i in group { t[i].y -= 0.06 * k.short * max(0, p[i].y - 0.3) }
                }
            }
            for i in Reshape.eyeL { t[i].x -= 0.04 * k.eyeDistance }
            for i in Reshape.eyeR { t[i].x += 0.04 * k.eyeDistance }

            // nose: 72 root; 73, 74, 86 centre line; 75/81 bridge sides; 76, 77 / 82, 83 wings;
            // 78-80 / 84, 85 nostril base and tip underside
            let nc = (p[72].x + p[73].x + p[74].x + p[86].x) / 4
            for i in Reshape.nose { t[i].x -= 0.25 * k.nose * (p[i].x - nc) * smoothstep(0.3, 0.6, p[i].y) }
            for i in [76, 77, 78, 82, 83, 84] { t[i].x -= 0.35 * k.noseWing * (p[i].x - nc) }
            for i in [75, 81, 76, 82] {
                t[i].x -= 0.40 * k.noseBridge * (p[i].x - nc) * (1 - smoothstep(0.4, 0.7, p[i].y))
            }
            for i in [72, 75, 81] { t[i].x -= 0.60 * k.noseRoot * (p[i].x - nc) }
            let tip = [77, 78, 79, 80, 83, 84, 85, 86]
            let tc = tip.reduce(Point.zero) { $0 + p[$1] } / Double(tip.count)
            for i in tip { t[i] = tc + (t[i] - tc) * (1 - 0.25 * k.noseTip) }
            for i in Reshape.nose where p[i].y > 0.3 {
                t[i].y += 0.14 * k.noseLength * smoothstep(0.3, 0.8, p[i].y)
            }
            // mouth: smaller about its centre
            let mc = Reshape.mouth.reduce(Point.zero) { $0 + p[$1] } / Double(Reshape.mouth.count)
            for i in Reshape.mouth { t[i] = mc + (p[i] - mc) * (1 - 0.10 * k.mouth) }

            // forehead: made-up points above the brows
            let brows = (Array(Reshape.browL) + Array(Reshape.browR)).map { p[$0] }
            let above = brows.map { Point($0.x, $0.y - 0.55) }
            let aboveMoved = above.map { Point($0.x, $0.y - 0.10 * k.forehead) }
            // fixed points: an ellipse well outside the face
            let browTop = brows.map(\.y).min()!
            cy = (chinY + browTop) / 2
            ax = (cmax - cmin) * 1.05
            ay = (chinY - browTop) * 1.05
            let ring = (0..<28).map { n -> Point in
                let angle = 2 * Double.pi * Double(n) / 28
                return Point(cx + ax * cos(angle), cy + ay * sin(angle))
            }
            source = p + above + ring
            target = t + aboveMoved + ring
            // blend radius per point: tight on small features so opposite sides don't cancel
            sigmas = [Double](repeating: Reshape.sigma, count: source.count)
            for i in Reshape.nose { sigmas[i] = 0.14 }
            for i in Reshape.mouth { sigmas[i] = 0.16 }
            for i in Reshape.eyeL { sigmas[i] = 0.18 }
            for i in Reshape.eyeR { sigmas[i] = 0.18 }
            for i in Reshape.browL { sigmas[i] = 0.2 }
            for i in Reshape.browR { sigmas[i] = 0.2 }
            // eyes: a round lens each, sized by the eye's own width
            for group in [Reshape.eyeL, Reshape.eyeR] {
                let centre = group.reduce(Point.zero) { $0 + t[$1] } / Double(group.count)
                let half = max(0.08, Reshape.span(group.map { p[$0].x }) / 2)
                lens.append((centre, half * 1.9, 0.12 * k.eyes))
            }

            var largest = 0.0
            for i in source.indices { largest = max(largest, simd_reduce_max(simd_abs(target[i] - source[i]))) }
            moves = largest >= 1e-4 || lens.contains { $0.strength > 0 }
            tx = target.map { Float($0.x) }
            ty = target.map { Float($0.y) }
            vx = source.indices.map { Float(source[$0].x - target[$0].x) }
            vy = source.indices.map { Float(source[$0].y - target[$0].y) }
            inv = sigmas.map { Float(1 / (2 * $0 * $0)) }
        }

        /// The rectangle (in pixels) outside which this face moves nothing.
        func bounds(width: Int, height: Int) -> (x0: Int, y0: Int, x1: Int, y1: Int)? {
            var lo = Point(.infinity, .infinity), hi = Point(-.infinity, -.infinity)
            for sx in [-1.0, 1.0] {
                for sy in [-1.0, 1.0] {
                    let corner = axes.fromFace(Point(cx + sx * ax * 1.15, cy + sy * ay * 1.15))
                    lo = simd_min(lo, corner)
                    hi = simd_max(hi, corner)
                }
            }
            guard lo.x.isFinite, lo.y.isFinite, hi.x.isFinite, hi.y.isFinite else { return nil }
            let x0 = max(0, Int(lo.x.rounded(.down))), y0 = max(0, Int(lo.y.rounded(.down)))
            let x1 = min(width, Int(hi.x.rounded(.up))), y1 = min(height, Int(hi.y.rounded(.up)))
            guard x1 - x0 >= 8, y1 - y0 >= 8 else { return nil }
            return (x0, y0, x1, y1)
        }

        /// Where the output pixel at `pixel` takes its colour from, as an offset in pixels.
        func displacement(at pixel: SIMD2<Float>) -> SIMD2<Float> {
            let ox = pixel.x - Float(axes.o.x), oy = pixel.y - Float(axes.o.y)
            let d = Float(axes.d)
            let ux = Float(axes.u.x), uy = Float(axes.u.y), wx = Float(axes.v.x), wy = Float(axes.v.y)
            let fx = (ox * ux + oy * uy) / d, fy = (ox * wx + oy * wy) / d
            // nothing moves at or beyond the ring of fixed points
            let ex = (fx - Float(cx)) / Float(ax), ey = (fy - Float(cy)) / Float(ay)
            let e = (ex * ex + ey * ey).squareRoot()
            if e >= 1 { return .zero }
            var sum: Float = 0, dx: Float = 0, dy: Float = 0
            for i in 0..<tx.count {
                let px = fx - tx[i], py = fy - ty[i]
                let q = (px * px + py * py) * inv[i]
                if q > 16 { continue }          // weight under 1.2e-7: nothing next to `still`
                let w = exp(-q)
                sum += w
                dx += w * vx[i]
                dy += w * vy[i]
            }
            let norm = sum + Float(Reshape.still)
            dx /= norm
            dy /= norm
            for one in lens where one.strength > 0 {
                let lx = fx - Float(one.centre.x), ly = fy - Float(one.centre.y)
                let rr = (lx * lx + ly * ly).squareRoot() / Float(one.radius)
                if rr < 1 {
                    let m = 1 - rr * rr
                    let kk = Float(one.strength) * m * m
                    dx -= lx * kk
                    dy -= ly * kk
                }
            }
            let t = min(1, max(0, (e - 0.85) / 0.15))
            let fade = 1 - t * t * (3 - 2 * t)
            dx *= fade
            dy *= fade
            return SIMD2((dx * ux + dy * wx) * d, (dx * uy + dy * wy) * d)
        }
    }

    /// One face as the tracker hands it over.
    struct Face {
        var lm: [Point]
        var kps: [Point]
        var gain: Double
        var adapt: Adapt?
        /// 1 while the face holds still, 0 while it moves faster than the analysis can follow
        var steady = 1.0
    }

    /// The displacement of the whole picture on a coarse grid: cell (i, j) holds the offset, in
    /// pixels, for the pixel at ((i + 0.5) * step, (j + 0.5) * step).
    struct Field {
        var width = 0
        var height = 0
        var step = 1
        var dx: [Float] = []
        var dy: [Float] = []
        /// The cells that hold anything (x0, y0, x1, y1), nil when every offset is zero.
        var used: (Int, Int, Int, Int)?
        /// Per face: the smallest and largest local stretch left after the limiter.
        var stretch: [(Float, Float)] = []
    }

    static func field(width: Int, height: Int, step: Int, faces: [Face], settings: Settings) -> Field {
        let gw = (width + step - 1) / step, gh = (height + step - 1) / step
        var out = Field(width: gw, height: gh, step: step,
                        dx: [Float](repeating: 0, count: gw * gh), dy: [Float](repeating: 0, count: gw * gh))
        for face in faces where face.gain > 0.01 {
            let warp = FaceWarp(lm: face.lm, kps: face.kps, settings: settings.scaled(face.gain), adapt: face.adapt)
            guard warp.moves, let box = warp.bounds(width: width, height: height) else { continue }
            let i0 = box.x0 / step, j0 = box.y0 / step
            let i1 = min(gw, (box.x1 + step - 1) / step), j1 = min(gh, (box.y1 + step - 1) / step)
            let w = i1 - i0, h = j1 - j0
            guard w >= 2, h >= 2 else { continue }
            var dx = [Float](repeating: 0, count: w * h), dy = [Float](repeating: 0, count: w * h)
            for j in 0..<h {
                let y = (Float(j0 + j) + 0.5) * Float(step)
                for i in 0..<w {
                    let d = warp.displacement(at: SIMD2((Float(i0 + i) + 0.5) * Float(step), y))
                    dx[j * w + i] = d.x
                    dy[j * w + i] = d.y
                }
            }
            out.stretch.append(limit(&dx, &dy, width: w, height: h, spacing: Float(step)))
            for j in 0..<h {
                for i in 0..<w {
                    out.dx[(j0 + j) * gw + i0 + i] += dx[j * w + i]
                    out.dy[(j0 + j) * gw + i0 + i] += dy[j * w + i]
                }
            }
            if let u = out.used {
                out.used = (min(u.0, i0), min(u.1, j0), max(u.2, i1), max(u.3, j1))
            } else {
                out.used = (i0, j0, i1, j1)
            }
        }
        return out
    }

    /// How much the picture is stretched (> 1) or squeezed (< 1) at each cell: the determinant of
    /// the map's derivative.
    static func stretch(_ dx: [Float], _ dy: [Float], width w: Int, height h: Int, spacing: Float) -> [Float] {
        var det = [Float](repeating: 1, count: w * h)
        func along(_ a: [Float], _ i: Int, _ j: Int, _ horizontal: Bool) -> Float {
            if horizontal {
                if i == 0 { return (a[j * w + 1] - a[j * w]) / spacing }
                if i == w - 1 { return (a[j * w + i] - a[j * w + i - 1]) / spacing }
                return (a[j * w + i + 1] - a[j * w + i - 1]) / (2 * spacing)
            }
            if j == 0 { return (a[w + i] - a[i]) / spacing }
            if j == h - 1 { return (a[j * w + i] - a[(j - 1) * w + i]) / spacing }
            return (a[(j + 1) * w + i] - a[(j - 1) * w + i]) / (2 * spacing)
        }
        for j in 0..<h {
            for i in 0..<w {
                let xx = along(dx, i, j, true), xy = along(dx, i, j, false)
                let yx = along(dy, i, j, true), yy = along(dy, i, j, false)
                det[j * w + i] = (1 + xx) * (1 + yy) - xy * yx
            }
        }
        return det
    }

    /// `local_limit_t`: softens the field only where the local stretch leaves [lo, hi], with a
    /// smooth falloff. Returns the smallest and largest stretch that is left.
    @discardableResult
    static func limit(_ dx: inout [Float], _ dy: inout [Float], width w: Int, height h: Int, spacing: Float,
                      lo: Float = 0.8, hi: Float = 1.25, rounds: Int = 12) -> (Float, Float) {
        guard w >= 2, h >= 2 else { return (1, 1) }
        var factor = [Float](repeating: 1, count: w * h)
        let k = max(3, (min(w, h) / 25) | 1)
        var ax = dx, ay = dy
        var smallest: Float = 1, largest: Float = 1
        for round in 0...rounds {
            for i in 0..<(w * h) {
                ax[i] = dx[i] * factor[i]
                ay[i] = dy[i] * factor[i]
            }
            let det = stretch(ax, ay, width: w, height: h, spacing: spacing)
            smallest = det.min() ?? 1
            largest = det.max() ?? 1
            if (smallest >= lo && largest <= hi) || round == rounds { break }
            var cut = [Float](repeating: 1, count: w * h)
            for i in 0..<(w * h) {
                let over = max((lo - det[i]) / (1 - lo), (det[i] - hi) / (hi - 1))
                if over > 0 { cut[i] = 1 / (1 + over) }
            }
            cut = erode(cut, width: w, height: h, size: k)
            box(&cut, width: w, height: h, radius: k)
            box(&cut, width: w, height: h, radius: k)
            for i in 0..<(w * h) { factor[i] *= cut[i] }
        }
        dx = ax
        dy = ay
        return (smallest, largest)
    }

    /// The smallest value in a `size` × `size` window (cells outside the picture don't count).
    static func erode(_ values: [Float], width w: Int, height h: Int, size: Int) -> [Float] {
        let r = size / 2
        var rows = values
        for j in 0..<h {
            for i in 0..<w {
                var m = Float.infinity
                for x in max(0, i - r)...min(w - 1, i + r) { m = min(m, values[j * w + x]) }
                rows[j * w + i] = m
            }
        }
        var out = rows
        for j in 0..<h {
            for i in 0..<w {
                var m = Float.infinity
                for y in max(0, j - r)...min(h - 1, j + r) { m = min(m, rows[y * w + i]) }
                out[j * w + i] = m
            }
        }
        return out
    }

    /// A box filter of radius `r` with the edges repeated, in place.
    static func box(_ values: inout [Float], width: Int, height: Int, radius r: Int) {
        guard r >= 1, width > 0, height > 0 else { return }
        let k = Float(2 * r + 1)
        var line = [Float](repeating: 0, count: max(width, height))
        for y in 0..<height {
            let row = y * width
            for x in 0..<width { line[x] = values[row + x] }
            var sum: Float = 0
            for i in -r...r { sum += line[min(max(i, 0), width - 1)] }
            for x in 0..<width {
                values[row + x] = sum / k
                sum += line[min(x + r + 1, width - 1)] - line[max(x - r, 0)]
            }
        }
        for x in 0..<width {
            for y in 0..<height { line[y] = values[y * width + x] }
            var sum: Float = 0
            for i in -r...r { sum += line[min(max(i, 0), height - 1)] }
            for y in 0..<height {
                values[y * width + x] = sum / k
                sum += line[min(y + r + 1, height - 1)] - line[max(y - r, 0)]
            }
        }
    }
}

// MARK: Following faces over time

/// One-Euro filter (Casiez et al. 2012) on a set of points: steady when still, quick when moving.
struct OneEuro {
    var minCutoff = 1.2, beta = 0.015, derivativeCutoff = 1.0
    private var value: [Reshape.Point]?
    private var slope: [Reshape.Point] = []

    private func alpha(_ cutoff: Double, _ dt: Double) -> Double {
        let tau = 1 / (2 * Double.pi * cutoff)
        return 1 / (1 + tau / dt)
    }

    mutating func callAsFunction(_ x: [Reshape.Point], dt: Double) -> [Reshape.Point] {
        guard var last = value, last.count == x.count, dt > 0 else {
            value = x
            slope = [Reshape.Point](repeating: .zero, count: x.count)
            return x
        }
        let ad = alpha(derivativeCutoff, dt)
        for i in x.indices {
            slope[i] = ad * ((x[i] - last[i]) / dt) + (1 - ad) * slope[i]
            let a = alpha(minCutoff + beta * simd_length(slope[i]), dt)
            last[i] = a * x[i] + (1 - a) * last[i]
        }
        value = last
        return last
    }
}

/// `Tracker` in `video_test.py`: matches faces from one analysis to the next, smooths their
/// landmarks, fades the reshape in and out, and keeps a slow average of each face's proportions.
/// The PC counts in video frames; here analyses come at their own pace, so it counts in seconds
/// (taking the PC's 30 frames a second: fade over 5 frames, kept for 6 frames without the face).
struct FaceTracker {
    struct Seen {
        var box: SIMD4<Double>          // x0, y0, x1, y1
        var lm: [Reshape.Point]
        var kps: [Reshape.Point]
        var ok: Bool                    // the landmarks look like a face
    }

    private struct Track {
        var box: SIMD4<Double>
        var lmFilter = OneEuro()
        var kpFilter = OneEuro()
        var lm: [Reshape.Point] = []
        var kps: [Reshape.Point] = []
        var ratios: Reshape.Ratios?
        var gain = 0.0
        var bad = 0
        var missing = 0.0
        var seen = false
        var raw: [Reshape.Point] = []
        var steady = 1.0
    }

    private var tracks: [Track] = []

    static func overlap(_ a: SIMD4<Double>, _ b: SIMD4<Double>) -> Double {
        let w = max(0, min(a.z, b.z) - max(a.x, b.x)), h = max(0, min(a.w, b.w) - max(a.y, b.y))
        let inter = w * h
        return inter / ((a.z - a.x) * (a.w - a.y) + (b.z - b.x) * (b.w - b.y) - inter + 1e-6)
    }

    mutating func reset() { tracks = [] }

    mutating func update(_ faces: [Seen], dt: Double) -> [Reshape.Face] {
        let dt = min(0.5, max(1.0 / 120, dt))
        for i in tracks.indices { tracks[i].seen = false }
        for face in faces {
            var at: Int?
            var best = 0.0
            for (i, track) in tracks.enumerated() {
                let o = FaceTracker.overlap(track.box, face.box)
                if o > best {
                    best = o
                    at = i
                }
            }
            var index: Int
            if let found = at, best > 0.3, !tracks[found].seen {
                index = found
            } else {
                tracks.append(Track(box: face.box))
                index = tracks.count - 1
            }
            tracks[index].box = face.box
            tracks[index].seen = true
            tracks[index].missing = 0
            // How far the face and its mouth moved since the last analysis, against the face's
            // size. The picture on screen is always a little ahead of the analysis, so on a
            // fast-moving face the small masks (lips, teeth, eyes) would trail behind it.
            var moved = 0.0
            let old = tracks[index].raw
            if old.count == face.lm.count, face.lm.count == 106 {
                var all = Reshape.Point(0, 0), mouth = Reshape.Point(0, 0)
                for i in 0..<106 {
                    let shift = face.lm[i] - old[i]
                    all += shift
                    if i >= 52 && i <= 71 { mouth += shift }
                }
                moved = max(simd_length(all) / 106, simd_length(mouth) / 20) / max(1, face.box.z - face.box.x)
            }
            tracks[index].raw = face.lm
            let calm = 1 - Reshape.smoothstep(0.02, 0.06, moved)
            tracks[index].steady = min(calm, tracks[index].steady + dt * 4)
            tracks[index].lm = tracks[index].lmFilter(face.lm, dt: dt)
            tracks[index].kps = tracks[index].kpFilter(face.kps, dt: dt)
            tracks[index].bad = face.ok ? 0 : tracks[index].bad + 1
            let now = Reshape.proportions(tracks[index].lm, tracks[index].kps)
            if let old = tracks[index].ratios {
                let k = min(1, dt / 2)                  // about a 2 s average
                tracks[index].ratios = Reshape.Ratios(
                    nose: (1 - k) * old.nose + k * now.nose, eyes: (1 - k) * old.eyes + k * now.eyes,
                    face: (1 - k) * old.face + k * now.face, jaw: (1 - k) * old.jaw + k * now.jaw)
            } else {
                tracks[index].ratios = now
            }
        }
        let ramp = dt * 6                               // 1/5 a frame at 30 frames a second
        for i in tracks.indices {
            if !tracks[i].seen { tracks[i].missing += dt }
            let goal = tracks[i].seen && tracks[i].bad < 3 ? 1.0 : 0.0
            tracks[i].gain = min(1, max(0, tracks[i].gain + min(ramp, max(-ramp, goal - tracks[i].gain))))
        }
        tracks.removeAll { $0.missing > 0.2 }
        return tracks.filter { !$0.lm.isEmpty }.map {
            Reshape.Face(lm: $0.lm, kps: $0.kps, gain: $0.gain, adapt: $0.ratios.map(Reshape.adapt), steady: $0.steady)
        }
    }
}
