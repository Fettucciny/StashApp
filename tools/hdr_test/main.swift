// A test of the HDR tone mapper on a Mac (CI): flat 10-bit YCbCr frames of known brightness go
// through HDRConverter and the result is read back.
// Usage: hdr_test <engine.metallib>
import CoreVideo
import Foundation
import Metal

var problems = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok   \(what)" : "  FAIL \(what)")
    if !ok { problems += 1 }
}

print("== HDR tone mapping")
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

/// The PQ signal (0...1) for a brightness in nits.
func pq(_ nits: Double) -> Double {
    let m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
    let y = pow(nits / 10000, m1)
    return pow((c1 + c2 * y) / (1 + c3 * y), m2)
}

/// One flat frame: luma and chroma as 10-bit codes. Returns the converted centre pixel (B, G, R).
func run(luma: Int, cb: Int, cr: Int, hlg: Bool) -> (Int, Int, Int)? {
    let width = 64, height = 64
    let attributes: [CFString: Any] = [
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    var made: CVPixelBuffer?
    CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                        attributes as CFDictionary, &made)
    guard let buffer = made else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    for plane in 0..<2 {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
        let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
        let columns = CVPixelBufferGetWidthOfPlane(buffer, plane)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for y in 0..<rows {
            let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<columns {
                // the 10 bits sit at the top of each 16-bit sample
                if plane == 0 {
                    row[x] = UInt16(luma << 6)
                } else {
                    row[2 * x] = UInt16(cb << 6)
                    row[2 * x + 1] = UInt16(cr << 6)
                }
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                          hlg ? kCVImageBufferTransferFunction_ITU_R_2100_HLG : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                          .shouldPropagate)

    guard let commands = queue.makeCommandBuffer(),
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
func grey(_ nits: Double) -> (Int, Int, Int)? { run(luma: code(pq(nits)), cb: 512, cr: 512, hlg: false) }
func near(_ pixel: (Int, Int, Int)?, _ value: Int, _ tolerance: Int = 5) -> Bool {
    guard let p = pixel else { return false }
    return abs(p.0 - value) <= tolerance && abs(p.1 - value) <= tolerance && abs(p.2 - value) <= tolerance
}

// expected: light relative to SDR white, through the shoulder above 0.6, then gamma 2.2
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
    let got = grey(nits)
    check(near(got, expected(nits)), "PQ grey at \(nits) nits -> \(got.map { "\($0)" } ?? "nil"), expected \(expected(nits))")
}
// HLG: 75% signal is the reference white (203 nits on a 1000-nit display)
let hlgWhite = run(luma: code(0.75), cb: 512, cr: 512, hlg: true)
check(near(hlgWhite, expected(203), 6), "HLG 75% grey -> \(hlgWhite.map { "\($0)" } ?? "nil"), expected about \(expected(203))")
// colour: more Cb is bluer, more Cr is redder
if let blue = run(luma: code(pq(60)), cb: 640, cr: 512, hlg: false),
   let red = run(luma: code(pq(60)), cb: 512, cr: 640, hlg: false) {
    check(blue.0 > blue.1 && blue.0 > blue.2, "Cb raised -> blue leads (B G R = \(blue))")
    check(red.2 > red.1 && red.2 > red.0, "Cr raised -> red leads (B G R = \(red))")
} else {
    check(false, "colour frames")
}

print(problems == 0 ? "  PASSED" : "  \(problems) PROBLEM(S)")
exit(problems == 0 ? 0 : 1)
