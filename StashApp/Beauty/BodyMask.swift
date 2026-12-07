import Foundation

/// Body skin, a port of `adaptive_skin` and `body_mask` in the PC version's `beauty.py`: a colour
/// model is taken from the face's own skin, pixels of that colour are collected, holes are
/// closed, small islands and anything not connected to a filtered face are dropped, and the
/// result is feathered. Works on a small copy of the frame (1/4 size).
enum BodyMask {
    /// `bgra`: the small frame, 4 bytes a pixel. `faceSkin`, `features`: 0 / non-zero a pixel.
    /// Returns 0...1 a pixel.
    static func make(bgra: [UInt8], width w: Int, height h: Int, faceSkin: [UInt8], features: [UInt8]) -> [Float] {
        let n = w * h
        let empty = [Float](repeating: 0, count: n)
        guard bgra.count >= n * 4, faceSkin.count == n, features.count == n, faceSkin.contains(where: { $0 != 0 }) else {
            return empty
        }
        // Y, Cr, Cb as OpenCV's 8-bit conversion gives them
        var luma = [Float](repeating: 0, count: n), cr = [Float](repeating: 0, count: n), cb = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let b = Float(bgra[4 * i]), g = Float(bgra[4 * i + 1]), r = Float(bgra[4 * i + 2])
            let y = (0.299 * r + 0.587 * g + 0.114 * b).rounded()
            luma[i] = min(255, max(0, y))
            cr[i] = min(255, max(0, ((r - y) * 0.713 + 128).rounded()))
            cb[i] = min(255, max(0, ((b - y) * 0.564 + 128).rounded()))
        }
        // the colour model: face skin, away from its edge
        let sample = erode(faceSkin.map { $0 != 0 ? 1 : 0 }, width: w, height: h, rows: square(5))
        var picked: [Int] = []
        for i in 0..<n where sample[i] != 0 { picked.append(i) }
        guard picked.count >= 200 else { return empty }
        let count = Double(picked.count)
        var meanR = 0.0, meanB = 0.0
        for i in picked {
            meanR += Double(cr[i])
            meanB += Double(cb[i])
        }
        meanR /= count
        meanB /= count
        var srr = 0.0, sbb = 0.0, srb = 0.0
        for i in picked {
            let dr = Double(cr[i]) - meanR, db = Double(cb[i]) - meanB
            srr += dr * dr
            sbb += db * db
            srb += dr * db
        }
        let c00 = srr / (count - 1) + 4, c11 = sbb / (count - 1) + 4, c01 = srb / (count - 1)
        let det = c00 * c11 - c01 * c01
        guard det > 1e-9 else { return empty }
        let i00 = Float(c11 / det), i11 = Float(c00 / det), i01 = Float(-c01 / det)
        // darker than about half the face's darkest skin isn't skin
        let lumas = picked.map { luma[$0] }.sorted()
        let position = 0.01 * Float(lumas.count - 1)
        let below = Int(position), above = min(lumas.count - 1, below + 1)
        let low = (lumas[below] + (lumas[above] - lumas[below]) * (position - Float(below))) * 0.55

        var m = [Float](repeating: 0, count: n)
        var firm = [UInt8](repeating: 0, count: n)
        let mr = Float(meanR), mb = Float(meanB)
        for i in 0..<n where luma[i] > low {
            let dr = cr[i] - mr, db = cb[i] - mb
            let distance = max(0, dr * (i00 * dr + i01 * db) + db * (i01 * dr + i11 * db)).squareRoot()
            m[i] = min(1, max(0, (3.2 - distance) / 1.2))
            if m[i] > 0.5 { firm[i] = 1 }
        }
        firm = open(firm, width: w, height: h, rows: square(7))
        for i in 0..<n where firm[i] == 0 || features[i] != 0 { m[i] = 0 }

        // a few solid regions instead of speckle
        let k = max(5, h / 45) | 1
        var solid = m.map { $0 > 0.4 ? UInt8(1) : 0 }
        let disc = ellipse(k)
        solid = erode(dilate(solid, width: w, height: h, rows: disc), width: w, height: h, rows: disc)       // close
        solid = open(solid, width: w, height: h, rows: disc)

        // only regions of a fair size that touch a filtered face (neck -> body)
        var top = h, bottom = -1
        for y in 0..<h {
            if faceSkin[(y * w)..<((y + 1) * w)].contains(where: { $0 != 0 }) {
                top = min(top, y)
                bottom = max(bottom, y)
            }
        }
        let faceHeight = max(8, bottom - top)
        let seed = dilate(faceSkin.map { $0 != 0 ? 1 : 0 }, width: w, height: h, rows: ellipse(max(3, Int(Double(faceHeight) * 0.25)) | 1))
        let (labels, areas) = components(solid, width: w, height: h)
        var keep = [Bool](repeating: false, count: areas.count)
        for i in 0..<n where labels[i] > 0 && seed[i] != 0 { keep[Int(labels[i])] = true }
        for l in 1..<max(1, areas.count) where Double(areas[l]) <= 0.003 * Double(n) { keep[l] = false }
        var out = empty
        for i in 0..<n where labels[i] > 0 && keep[Int(labels[i])] && features[i] == 0 { out[i] = 1 }
        return gaussian(out, width: w, height: h, size: max(3, h / 40) | 1)
    }

    // MARK: Shapes (half-widths of each row of a structuring element)

    static func square(_ size: Int) -> [Int] { [Int](repeating: size / 2, count: size) }

    /// OpenCV's `getStructuringElement(MORPH_ELLIPSE, (size, size))`.
    static func ellipse(_ size: Int) -> [Int] {
        let r = size / 2
        guard r > 0 else { return [0] }
        return (0..<size).map { i in
            let dy = Double(i - r)
            return Int((Double(r) * (max(0, 1 - dy * dy / Double(r * r))).squareRoot()).rounded())
        }
    }

    // MARK: Morphology (cells outside the picture don't count)

    static func dilate(_ a: [UInt8], width w: Int, height h: Int, rows: [Int]) -> [UInt8] {
        morph(a, width: w, height: h, rows: rows, grow: true)
    }

    static func erode(_ a: [UInt8], width w: Int, height h: Int, rows: [Int]) -> [UInt8] {
        morph(a, width: w, height: h, rows: rows, grow: false)
    }

    static func open(_ a: [UInt8], width w: Int, height h: Int, rows: [Int]) -> [UInt8] {
        dilate(erode(a, width: w, height: h, rows: rows), width: w, height: h, rows: rows)
    }

    private static func morph(_ a: [UInt8], width w: Int, height h: Int, rows: [Int], grow: Bool) -> [UInt8] {
        let r = rows.count / 2
        // per distinct half-width: is there a set (grow) / an unset (shrink) cell within it, along the row
        var along: [Int: [UInt8]] = [:]
        for half in Set(rows) {
            var hit = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h {
                let row = y * w
                var running = 0
                // count of "interesting" cells in the window [x - half, x + half]
                for x in 0...min(half, w - 1) where (a[row + x] != 0) == grow { running += 1 }
                for x in 0..<w {
                    if running > 0 { hit[row + x] = 1 }
                    let leaving = x - half, entering = x + half + 1
                    if leaving >= 0, (a[row + leaving] != 0) == grow { running -= 1 }
                    if entering < w, (a[row + entering] != 0) == grow { running += 1 }
                }
            }
            along[half] = hit
        }
        var out = [UInt8](repeating: grow ? 0 : 1, count: w * h)
        for y in 0..<h {
            for (k, half) in rows.enumerated() {
                let yy = y + k - r
                guard yy >= 0, yy < h, let hit = along[half] else { continue }
                let from = yy * w, to = y * w
                for x in 0..<w where hit[from + x] != 0 { out[to + x] = grow ? 1 : 0 }
            }
        }
        return out
    }

    // MARK: Connected regions (touching sideways, up-down or diagonally)

    /// Labels from 1; `areas[label]` is the region's size.
    static func components(_ a: [UInt8], width w: Int, height h: Int) -> ([Int32], [Int]) {
        var labels = [Int32](repeating: 0, count: w * h)
        var areas = [0]
        var stack: [Int] = []
        for start in 0..<(w * h) where a[start] != 0 && labels[start] == 0 {
            let label = Int32(areas.count)
            var area = 0
            labels[start] = label
            stack.append(start)
            while let at = stack.popLast() {
                area += 1
                let x = at % w, y = at / w
                for yy in max(0, y - 1)...min(h - 1, y + 1) {
                    for xx in max(0, x - 1)...min(w - 1, x + 1) {
                        let next = yy * w + xx
                        if a[next] != 0, labels[next] == 0 {
                            labels[next] = label
                            stack.append(next)
                        }
                    }
                }
            }
            areas.append(area)
        }
        return (labels, areas)
    }

    // MARK: Gaussian blur (edges mirrored, as OpenCV does)

    /// `cv2.GaussianBlur(a, (size, size), 0)`.
    static func gaussian(_ a: [Float], width w: Int, height h: Int, size: Int) -> [Float] {
        let fixed: [Int: [Float]] = [
            1: [1], 3: [0.25, 0.5, 0.25], 5: [0.0625, 0.25, 0.375, 0.25, 0.0625],
            7: [0.03125, 0.109375, 0.21875, 0.28125, 0.21875, 0.109375, 0.03125],
        ]
        if let kernel = fixed[size] { return convolve(a, width: w, height: h, kernel: kernel) }
        return gaussian(a, width: w, height: h, sigma: 0.3 * (Double(size - 1) * 0.5 - 1) + 0.8, size: size)
    }

    /// `cv2.GaussianBlur(a, (0, 0), sigma)` for float pictures.
    static func gaussian(_ a: [Float], width w: Int, height h: Int, sigma: Double, size: Int? = nil) -> [Float] {
        let n = size ?? (Int((sigma * 8 + 1).rounded()) | 1)
        let r = n / 2
        var kernel = (0..<n).map { i -> Float in
            let x = Double(i - r)
            return Float(exp(-x * x / (2 * sigma * sigma)))
        }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        return convolve(a, width: w, height: h, kernel: kernel)
    }

    private static func mirror(_ i: Int, _ n: Int) -> Int {
        guard n > 1 else { return 0 }
        var i = i
        while i < 0 || i >= n {
            if i < 0 { i = -i }
            if i >= n { i = 2 * (n - 1) - i }
        }
        return i
    }

    static func convolve(_ a: [Float], width w: Int, height h: Int, kernel: [Float]) -> [Float] {
        let r = kernel.count / 2
        guard r > 0, w > 0, h > 0 else { return a }
        var rows = [Float](repeating: 0, count: w * h)
        var line = [Float](repeating: 0, count: max(w, h) + 2 * r)
        for y in 0..<h {
            for x in -r..<(w + r) { line[x + r] = a[y * w + mirror(x, w)] }
            for x in 0..<w {
                var sum: Float = 0
                for k in 0..<kernel.count { sum += kernel[k] * line[x + k] }
                rows[y * w + x] = sum
            }
        }
        var out = rows
        for x in 0..<w {
            for y in -r..<(h + r) { line[y + r] = rows[mirror(y, h) * w + x] }
            for y in 0..<h {
                var sum: Float = 0
                for k in 0..<kernel.count { sum += kernel[k] * line[y + k] }
                out[y * w + x] = sum
            }
        }
        return out
    }
}
