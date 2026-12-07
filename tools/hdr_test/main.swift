// A test of the frame converter on a Mac (CI): flat YCbCr frames of known value go through
// HDRConverter (plain colour conversion for ordinary video, tone mapping for HDR) and the result
// is read back.
// Usage: hdr_test <engine.metallib>
import CoreVideo
import Foundation
import Metal

var problems = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok   \(what)" : "  FAIL \(what)")
    if !ok { problems += 1 }
}

print("== frame converter (YCbCr -> RGB, HDR tone mapping)")
guard let device = MTLCreateSystemDefaultDevice() else {
    print("  no GPU on this machine: skipped")
    exit(0)
}
guard CommandLine.arguments.count > 1,
      let library = try? device.makeLibrary(URL: URL(fileURLWithPath: CommandLine.arguments[1])),
      let converter = HDRConverter(device: device, library: library),
      let queue = device.makeCommandQueue() else {
    print("  FAIL setup")
    exit(1)
}
var cacheOut: CVMetalTextureCache?
CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cacheOut)
guard let cache = cacheOut else { exit(1) }

enum Kind { case sdr, pq, hlg }

/// The PQ signal (0...1) for a brightness in nits.
func pq(_ nits: Double) -> Double {
    let m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
    let y = pow(nits / 10000, m1)
    return pow((c1 + c2 * y) / (1 + c3 * y), m2)
}

/// One flat frame: luma and chroma as codes of `bits` bits. Returns the converted centre pixel (B, G, R).
func run(bits: Int, luma: Int, cb: Int, cr: Int, kind: Kind) -> (Int, Int, Int)? {
    let width = 64, height = 64
    let attributes: [CFString: Any] = [
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    var made: CVPixelBuffer?
    CVPixelBufferCreate(
        kCFAllocatorDefault, width, height,
        bits > 8 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        attributes as CFDictionary, &made)
    guard let buffer = made else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    for plane in 0..<2 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
        let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
        let columns = CVPixelBufferGetWidthOfPlane(buffer, plane)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for y in 0..<rows {
            if bits > 8 {
                // the 10 bits sit at the top of each 16-bit sample
                let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<columns {
                    if plane == 0 {
                        row[x] = UInt16(luma << 6)
                    } else {
                        row[2 * x] = UInt16(cb << 6)
                        row[2 * x + 1] = UInt16(cr << 6)
                    }
                }
            } else {
                let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
                for x in 0..<columns {
                    if plane == 0 {
                        row[x] = UInt8(luma)
                    } else {
                        row[2 * x] = UInt8(cb)
                        row[2 * x + 1] = UInt8(cr)
                    }
                }
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    switch kind {
    case .pq:
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
    case .hlg:
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
    case .sdr:
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    guard HDRConverter.handles(buffer),
          let commands = queue.makeCommandBuffer(),
          let output = converter.convert(buffer, cache: cache, commands: commands) else { return nil }
    commands.commit()
    commands.waitUntilCompleted()
    CVPixelBufferLockBaseAddress(output.buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(output.buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(output.buffer) else { return nil }
    let pixel = (base + (height / 2) * CVPixelBufferGetBytesPerRow(output.buffer) + (width / 2) * 4)
        .assumingMemoryBound(to: UInt8.self)
    return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
}

func code(_ signal: Double) -> Int { Int((64 + 876 * signal).rounded()) }
func near(_ pixel: (Int, Int, Int)?, _ value: Int, _ tolerance: Int = 3) -> Bool {
    guard let p = pixel else { return false }
    return abs(p.0 - value) <= tolerance && abs(p.1 - value) <= tolerance && abs(p.2 - value) <= tolerance
}
func show(_ pixel: (Int, Int, Int)?) -> String { pixel.map { "\($0)" } ?? "nil" }

// ---- ordinary video: the signal comes through unchanged
for signal in [0.0, 0.25, 0.5, 0.75, 1.0] {
    let want = Int((255 * signal).rounded())
    let ten = run(bits: 10, luma: code(signal), cb: 512, cr: 512, kind: .sdr)
    check(near(ten, want, 2), "10-bit ordinary grey \(signal) -> \(show(ten)), expected \(want)")
    let eight = run(bits: 8, luma: Int((16 + 219 * signal).rounded()), cb: 128, cr: 128, kind: .sdr)
    check(near(eight, want, 2), "8-bit ordinary grey \(signal) -> \(show(eight)), expected \(want)")
}
// BT.709 pure red is Y 63, Cb 102, Cr 240 (8-bit) and four times that in 10-bit
if let red8 = run(bits: 8, luma: 63, cb: 102, cr: 240, kind: .sdr),
   let red10 = run(bits: 10, luma: 250, cb: 409, cr: 960, kind: .sdr) {
    check(red8.2 > 250 && red8.1 < 6 && red8.0 < 6, "8-bit BT.709 red -> B G R = \(red8)")
    check(red10.2 > 250 && red10.1 < 6 && red10.0 < 6, "10-bit BT.709 red -> B G R = \(red10)")
} else {
    check(false, "ordinary colour frames")
}

// ---- HDR: light relative to SDR white, through the shoulder above 0.6, then gamma 2.2
func expected(_ nits: Double) -> Int {
    var x = nits / 203
    let knee = 0.6, top = 1000.0 / 203
    if x > knee {
        let a = (1 - knee) / (top - 1)
        let t = min(1, (x - knee) / (top - knee))
        x = knee + (1 - knee) * t * (1 + a) / (t + a)
    }
    return Int((255 * pow(min(1, x), 1 / 2.2)).rounded())
}
for nits in [0.0, 5, 50, 100, 203, 400, 1000, 4000] {
    let got = run(bits: 10, luma: code(pq(nits)), cb: 512, cr: 512, kind: .pq)
    check(near(got, expected(nits)), "PQ grey at \(nits) nits -> \(show(got)), expected \(expected(nits))")
}
// HLG: 75% signal is the reference white (203 nits on a 1000-nit display)
let hlgWhite = run(bits: 10, luma: code(0.75), cb: 512, cr: 512, kind: .hlg)
check(near(hlgWhite, expected(203), 4), "HLG 75% grey -> \(show(hlgWhite)), expected about \(expected(203))")
// colour: more Cb is bluer, more Cr is redder
if let blue = run(bits: 10, luma: code(pq(60)), cb: 640, cr: 512, kind: .pq),
   let red = run(bits: 10, luma: code(pq(60)), cb: 512, cr: 640, kind: .pq) {
    check(blue.0 > blue.1 && blue.0 > blue.2, "HDR, Cb raised -> blue leads (B G R = \(blue))")
    check(red.2 > red.1 && red.2 > red.0, "HDR, Cr raised -> red leads (B G R = \(red))")
} else {
    check(false, "HDR colour frames")
}

print(problems == 0 ? "  PASSED" : "  \(problems) PROBLEM(S)")
exit(problems == 0 ? 0 : 1)
