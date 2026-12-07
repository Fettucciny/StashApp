import Foundation
import simd

// The body mask and the finishing layers' region masks against the PC version's Python
// (beauty.body_mask on a made-up picture; enhance.region_masks on the public sample face).

struct MaskReference: Decodable {
    struct Region: Decodable {
        var shape: [Int]
        var roi: [Int]
    }
    struct Body: Decodable {
        var width: Int
        var height: Int
    }
    var region: Region
    var body: Body
}

func maskTests(folder: String, lm: [SIMD2<Double>], width: Int, height: Int, check: (Bool, String) -> Void) {
    let files = FileManager.default
    guard let header = files.contents(atPath: folder + "/masks_reference.json"),
          let ref = try? JSONDecoder().decode(MaskReference.self, from: header),
          let body = files.contents(atPath: folder + "/body_reference.bin"),
          let region = files.contents(atPath: folder + "/region_reference.bin") else {
        check(false, "the mask reference files are missing")
        return
    }

    print("== body mask")
    let w = ref.body.width, h = ref.body.height, n = w * h
    check(body.count == n * 7, "reference size")
    let bytes = [UInt8](body)
    let bgra = Array(bytes[0..<(n * 4)]), skin = Array(bytes[(n * 4)..<(n * 5)])
    let feats = Array(bytes[(n * 5)..<(n * 6)]), want = Array(bytes[(n * 6)..<(n * 7)])
    var started = Date()
    let got = BodyMask.make(bgra: bgra, width: w, height: h, faceSkin: skin, features: feats)
    let bodyMs = Date().timeIntervalSince(started) * 1000
    var total = 0.0, worst = 0.0, different = 0, sumGot = 0.0, sumWant = 0.0
    for i in 0..<n {
        let d = abs(Double(got[i]) - Double(want[i]) / 255)
        total += d
        worst = max(worst, d)
        if d > 0.1 { different += 1 }
        sumGot += Double(got[i])
        sumWant += Double(want[i]) / 255
    }
    check(total / Double(n) < 0.004 && different < n / 500,
          "body mask: mean difference \(total / Double(n)), largest \(worst), \(different) of \(n) pixels differ by over 0.1 (area \(sumGot) vs \(sumWant))")
    print("  \(w)x\(h) in \(String(format: "%.1f", bodyMs)) ms")

    print("== region masks")
    let count = ref.region.shape[0], rh = ref.region.shape[1], rw = ref.region.shape[2]
    let x0 = ref.region.roi[0] / 4, y0 = ref.region.roi[1] / 4
    let wanted = [UInt8](region)
    check(wanted.count == count * rh * rw, "reference size")
    started = Date()
    let canvas = RegionMasks.draw(faces: [(lm: lm, gain: 1)], width: width, height: height)
    let regionMs = Date().timeIntervalSince(started) * 1000
    guard let canvas else {
        check(false, "nothing drawn")
        return
    }
    let names = ["under-eye", "folds", "lips", "mouth", "eyes", "blush", "highlight", "shade"]
    for c in 0..<count {
        var diff = 0.0, a = 0.0, b = 0.0, peakA = 0.0, peakB = 0.0
        for y in 0..<rh {
            for x in 0..<rw {
                let mine = Double(canvas.planes[c][(y0 + y) * canvas.width + x0 + x])
                let theirs = Double(wanted[c * rh * rw + y * rw + x]) / 255
                diff += abs(mine - theirs)
                a += mine
                b += theirs
                peakA = max(peakA, mine)
                peakB = max(peakB, theirs)
            }
        }
        // the two drawing libraries round edges differently: areas within 12%, and the pixels
        // that differ add up to under a fifth of the mask
        check(abs(a - b) < 0.12 * b + 3 && diff < 0.2 * b + 6 && abs(peakA - peakB) < 0.12,
              "\(names[c]): area \(String(format: "%.1f", a)) vs \(String(format: "%.1f", b)), differing \(String(format: "%.1f", diff)), peak \(String(format: "%.2f", peakA)) vs \(String(format: "%.2f", peakB))")
    }
    // nothing outside the face's own rectangle
    var outside = 0.0
    for c in 0..<count {
        for y in 0..<canvas.height {
            for x in 0..<canvas.width where x < x0 - 2 || x >= x0 + rw + 2 || y < y0 - 2 || y >= y0 + rh + 2 {
                outside += Double(canvas.planes[c][y * canvas.width + x])
            }
        }
    }
    check(outside == 0, "nothing drawn away from the face (\(outside))")
    var right = SIMD2<Double>.zero, left = SIMD2<Double>.zero
    for i in 87..<97 { right += lm[i] }
    for i in 33..<43 { left += lm[i] }
    let eyes: Double = simd_length(right / 10 - left / 10)
    check(abs(canvas.eyeDistance - eyes) < eyes * 0.1, "eye distance \(canvas.eyeDistance) px (\(eyes))")
    print("  canvas \(canvas.width)x\(canvas.height) in \(String(format: "%.1f", regionMs)) ms")
}
