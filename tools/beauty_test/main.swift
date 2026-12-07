import Foundation
import simd

// Checks the app's reshape maths (StashApp/Beauty/Reshape.swift) against numbers from the PC
// version's Python (reshape.py), for the face in InsightFace's public sample photo.
// usage: beauty_test reshape_reference.json

var problems = 0
func check(_ ok: Bool, _ what: String) {
    if !ok { problems += 1 }
    print(ok ? "  ok   \(what)" : "  FAIL \(what)")
}

struct Case: Decodable {
    var name: String
    var settings: [String: Double]
    var full: Bool
    var yaw: Double
    var ellipse: [Double]
    var lens: [[Double]]
    var move: Double
    var box: [Int]
    var grid: [Int]
    var spacing: Int
    var dx: [Float]
    var dy: [Float]
}

struct Reference: Decodable {
    var image: [Int]
    var lm: [[Double]]
    var kps: [[Double]]
    var ratios: [String: Double]
    var adapt: [String: Double]
    var cases: [Case]
}

guard CommandLine.arguments.count > 1,
      let data = FileManager.default.contents(atPath: CommandLine.arguments[1] + "/reshape_reference.json"),
      let ref = try? JSONDecoder().decode(Reference.self, from: data) else {
    print("usage: beauty_test <folder with the reference files>")
    exit(2)
}
let lm = ref.lm.map { Reshape.Point($0[0], $0[1]) }
let kps = ref.kps.map { Reshape.Point($0[0], $0[1]) }
let width = ref.image[0], height = ref.image[1]

print("== proportions")
let ratios = Reshape.proportions(lm, kps)
check(abs(ratios.nose - ref.ratios["nose"]!) < 1e-6 && abs(ratios.eyes - ref.ratios["eyes"]!) < 1e-6
      && abs(ratios.face - ref.ratios["face"]!) < 1e-6 && abs(ratios.jaw - ref.ratios["jaw"]!) < 1e-6,
      "ratios nose \(ratios.nose) eyes \(ratios.eyes) face \(ratios.face) jaw \(ratios.jaw)")
let adapt = Reshape.adapt(ratios)
check(abs(adapt.nose - ref.adapt["nose"]!) < 1e-4 && abs(adapt.eyes - ref.adapt["eyes"]!) < 1e-4
      && abs(adapt.slim - ref.adapt["slim"]!) < 1e-4 && abs(adapt.vchin - ref.adapt["vchin"]!) < 1e-4,
      "factors nose \(adapt.nose) eyes \(adapt.eyes) slim \(adapt.slim) vchin \(adapt.vchin)")

func settings(_ d: [String: Double]) -> Reshape.Settings {
    Reshape.Settings(
        slim: d["slim"] ?? 0, vchin: d["vchin"] ?? 0, chin: d["chin"] ?? 0, short: d["short"] ?? 0,
        eyes: d["eyes"] ?? 0, eyeDistance: d["eye_dist"] ?? 0, nose: d["nose"] ?? 0, mouth: d["mouth"] ?? 0,
        forehead: d["forehead"] ?? 0, noseWing: d["nose_wing"] ?? 0, noseBridge: d["nose_bridge"] ?? 0,
        noseRoot: d["nose_root"] ?? 0, noseTip: d["nose_tip"] ?? 0, noseLength: d["nose_length"] ?? 0)
}

for one in ref.cases {
    print("== \(one.name)")
    let set = settings(one.settings)
    let warp = Reshape.FaceWarp(lm: lm, kps: kps, settings: set, adapt: one.full ? Reshape.Adapt() : nil)
    check(abs(warp.yaw - one.yaw) < 1e-6, "yaw factor \(warp.yaw)")
    check(abs(warp.cx - one.ellipse[0]) < 1e-6 && abs(warp.cy - one.ellipse[1]) < 1e-6
          && abs(warp.ax - one.ellipse[2]) < 1e-6 && abs(warp.ay - one.ellipse[3]) < 1e-6, "ring of fixed points")
    var lensOK = warp.lens.count == one.lens.count
    for (a, b) in zip(warp.lens, one.lens) {
        lensOK = lensOK && abs(a.centre.x - b[0]) < 1e-6 && abs(a.centre.y - b[1]) < 1e-6
            && abs(a.radius - b[2]) < 1e-6 && abs(a.strength - b[3]) < 1e-6
    }
    check(lensOK, "eye lenses")
    var largest = 0.0
    for i in warp.source.indices { largest = max(largest, simd_reduce_max(simd_abs(warp.target[i] - warp.source[i]))) }
    check(abs(largest - one.move) < 1e-6, "largest landmark move \(largest) face units")
    let box = warp.bounds(width: width, height: height)
    check(box.map { [$0.x0, $0.y0, $0.x1, $0.y1] } == one.box, "box \(String(describing: box))")

    var worst: Float = 0, biggest: Float = 0
    let rows = one.grid[0], columns = one.grid[1]
    for j in 0..<rows {
        for i in 0..<columns {
            let at = SIMD2<Float>(Float(one.box[0] + i * one.spacing), Float(one.box[1] + j * one.spacing))
            let d = warp.displacement(at: at)
            let rx = one.dx[j * columns + i], ry = one.dy[j * columns + i]
            worst = max(worst, abs(d.x - rx), abs(d.y - ry))
            biggest = max(biggest, (rx * rx + ry * ry).squareRoot())
        }
    }
    check(worst < 0.02, "displacement at \(rows * columns) positions: largest difference \(worst) px (largest move \(biggest) px)")

    // the whole field as the app builds it, with the limiter
    let face = Reshape.Face(lm: lm, kps: kps, gain: 1, adapt: one.full ? Reshape.Adapt() : nil)
    let started = Date()
    let field = Reshape.field(width: width, height: height, step: 6, faces: [face], settings: set)
    let took = Date().timeIntervalSince(started) * 1000
    var moved: Float = 0
    for i in field.dx.indices { moved = max(moved, (field.dx[i] * field.dx[i] + field.dy[i] * field.dy[i]).squareRoot()) }
    let s = field.stretch.first ?? (0, 0)
    check(s.0 >= 0.78 && s.1 <= 1.28, "stretch after the limiter \(s.0) ... \(s.1) (allowed 0.8 ... 1.25)")
    check(moved > biggest * 0.4 && moved <= biggest * 1.05, "largest move in the field \(moved) px")
    print("  field \(field.width)x\(field.height), built in \(String(format: "%.1f", took)) ms")
}

print("== tracker")
var tracker = FaceTracker()
let xs = lm.map(\.x), ys = lm.map(\.y)
let faceBox = SIMD4<Double>(xs.min()!, ys.min()!, xs.max()!, ys.max()!)
var gains: [Double] = []
var last: [Reshape.Face] = []
for n in 0..<12 {
    // the face drifts 2 px a step and its landmarks jitter by half a pixel
    let shift = Reshape.Point(Double(n) * 2, 0)
    let noisy = lm.enumerated().map { $1 + shift + Reshape.Point(($0 + n) % 2 == 0 ? 0.5 : -0.5, 0) }
    last = tracker.update([FaceTracker.Seen(box: faceBox + SIMD4(shift.x, 0, shift.x, 0), lm: noisy,
                                            kps: kps.map { $0 + shift }, ok: true)], dt: 1.0 / 30)
    gains.append(last.first?.gain ?? -1)
}
check(last.count == 1, "one face followed")
check(abs(gains[0] - 0.2) < 1e-9 && abs(gains[4] - 1) < 1e-9 && gains[11] == 1, "reshape fades in over 5 analyses: \(gains.prefix(6))")
let jitter = abs((last[0].lm[10].x - last[0].lm[11].x) - (lm[10].x - lm[11].x))
check(jitter < 0.5, "landmark jitter of 1 px smoothed to \(jitter)")
for _ in 0..<3 { last = tracker.update([], dt: 1.0 / 30) }
check(last.first.map { abs($0.gain - 0.4) < 1e-9 } ?? false, "fades out when the face is gone: \(last.first?.gain ?? -1)")
for _ in 0..<5 { last = tracker.update([], dt: 1.0 / 30) }
check(last.isEmpty, "forgotten after 0.2 s without the face")

maskTests(folder: CommandLine.arguments[1], lm: lm, width: width, height: height, check: check)

print(problems == 0 ? "PASSED" : "\(problems) PROBLEM(S)")
exit(problems == 0 ? 0 : 1)
