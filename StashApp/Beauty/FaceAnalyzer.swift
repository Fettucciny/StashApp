import CoreVideo
import Foundation
#if canImport(onnxruntime_objc)
import onnxruntime_objc
#endif

/// What one analysis hands to the renderer. Masks are at 1/4 of the frame, two bytes a pixel:
/// byte 0 = where to smooth (face skin without brows, eyes, lips, hair), byte 1 = where to whiten.
struct BeautyResult {
    var width = 0
    var height = 0
    var masks: [UInt8] = []
    var faces = 0
    var rejected = 0
    var faceHeight: Float = 0          // tallest face box in frame pixels, 0 without a face
    var gamma: Float = 1               // luma gamma for whitening (1 = none)
    var skinLuma: Float = 0            // running median luma of the face skin (0-255), 0 unknown
    var detectMs = 0.0
    var parseMs = 0.0
    var totalMs = 0.0
}

#if canImport(onnxruntime_objc)
/// Stage 1 of the beauty filter's analysis, a port of `beauty.py` (`SCRFD`, `FaceParser`,
/// `Beauty.analyse`) and the mask handling in `live.py`: find faces, label their pixels, keep
/// running masks. Landmarks, the body mask and the female-only check are later stages.
/// Everything here runs on `queue`.
final class FaceAnalyzer {
    static let shared = FaceAnalyzer()
    static let available = true

    let queue = DispatchQueue(label: "beauty.analysis", qos: .userInitiated)
    private(set) var loaded = false
    private(set) var provider = ""           // which engines the models run on, for the readout

    private var env: ORTEnv?
    private var detector: ORTSession?
    private var parser: ORTSession?
    private var detectorInput = "", parserInput = "", parserOutput = ""
    private var detectorOutputs: [String] = []

    // running state (per video)
    private var skinEMA: [Float] = []
    private var featEMA: [Float] = []
    private var emaSize = (0, 0)
    private var luma: Float?
    private var lastParse: CFAbsoluteTime = 0

    private static let q = 4                  // masks at 1/q of the frame
    private static let skinClasses: Set<Int> = [1, 10, 14]
    private static let featureClasses: Set<Int> = [2, 3, 4, 5, 6, 11, 12, 13, 17]

    /// Loads both models. Slow the first time (Core ML compiles them); call on `queue`.
    func load(detectorPath: String, parserPath: String) throws {
        guard !loaded else { return }
        let env = try ORTEnv(loggingLevel: ORTLoggingLevel.warning)
        var notes: [String] = []
        func session(_ path: String, name: String) throws -> ORTSession {
            let options = try ORTSessionOptions()
            try options.setGraphOptimizationLevel(.all)
            do {
                let coreML = ORTCoreMLExecutionProviderOptions()
                coreML.enableOnSubgraphs = true
                try options.appendCoreMLExecutionProvider(with: coreML)
                notes.append("\(name): Core ML")
            } catch {
                notes.append("\(name): CPU")
            }
            return try ORTSession(env: env, modelPath: path, sessionOptions: options)
        }
        let detector = try session(detectorPath, name: "detect")
        let parser = try session(parserPath, name: "parse")
        detectorInput = try detector.inputNames().first ?? "input.1"
        detectorOutputs = try detector.outputNames()
        parserInput = try parser.inputNames().first ?? "input"
        parserOutput = try parser.outputNames().first ?? "output"
        self.env = env
        self.detector = detector
        self.parser = parser
        provider = notes.joined(separator: ", ")
        loaded = true
    }

    /// A new video: forget the running masks and brightness.
    func reset() {
        skinEMA = []
        featEMA = []
        emaSize = (0, 0)
        luma = nil
        lastParse = 0
    }

    // MARK: One frame

    func analyse(_ buffer: CVPixelBuffer, whiteAmount: Float) throws -> BeautyResult {
        guard let detector, let parser else { return BeautyResult() }
        let started = CFAbsoluteTimeGetCurrent()
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return BeautyResult() }
        let image = BGRAImage(data: base, width: CVPixelBufferGetWidth(buffer),
                              height: CVPixelBufferGetHeight(buffer), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        let q = FaceAnalyzer.q
        let wq = image.width / q, hq = image.height / q
        guard wq > 8, hq > 8 else { return BeautyResult() }

        var result = BeautyResult()
        result.width = wq
        result.height = hq

        // faces: score >= 0.6 and at least 5% of the frame's height
        let found = try detect(image, session: detector).filter {
            $0.score >= 0.6 && $0.box.height >= 0.05 * CGFloat(image.height)
        }
        let detected = CFAbsoluteTimeGetCurrent()
        result.detectMs = (detected - started) * 1000

        var skin = [UInt8](repeating: 0, count: wq * hq)
        var feat = [UInt8](repeating: 0, count: wq * hq)
        for face in found {
            let (faceSkin, faceFeat, region) = try parse(image, box: face.box, session: parser, wq: wq, hq: hq)
            // a detection whose box holds under 15% skin is not a face (body parts do get detected)
            let bx0 = max(0, Int(face.box.minX) / q), by0 = max(0, Int(face.box.minY) / q)
            let bx1 = min(wq, Int(face.box.maxX) / q), by1 = min(hq, Int(face.box.maxY) / q)
            var inside = 0
            if bx1 > bx0, by1 > by0 {
                for y in by0..<by1 { for x in bx0..<bx1 where faceSkin[y * wq + x] != 0 { inside += 1 } }
            }
            let area = max(1.0, Double(face.box.width * face.box.height) / Double(q * q))
            if Double(inside) / area < 0.15 {
                result.rejected += 1
                continue
            }
            for y in region.y0..<region.y1 {
                for x in region.x0..<region.x1 {
                    let i = y * wq + x
                    if faceSkin[i] != 0 { skin[i] = 1 }
                    if faceFeat[i] != 0 { feat[i] = 1 }
                }
            }
            result.faces += 1
            result.faceHeight = max(result.faceHeight, Float(face.box.height))
        }
        let parsed = CFAbsoluteTimeGetCurrent()
        result.parseMs = (parsed - detected) * 1000

        // running masks (keep 0.55 a parse, as in live.py)
        if emaSize != (wq, hq) {
            skinEMA = skin.map(Float.init)
            featEMA = feat.map(Float.init)
            emaSize = (wq, hq)
        } else {
            for i in 0..<(wq * hq) {
                skinEMA[i] = 0.55 * skinEMA[i] + 0.45 * Float(skin[i])
                featEMA[i] = 0.55 * featEMA[i] + 0.45 * Float(feat[i])
            }
        }

        // brightness of confident face skin, averaged over about 2 s
        if let now = skinLuma(image, wq: wq, hq: hq) {
            let dt = lastParse > 0 ? Float(parsed - lastParse) : 0
            let k = min(1, max(0.02, dt / 2))
            luma = luma.map { (1 - k) * $0 + k * now } ?? now
        }
        lastParse = parsed
        result.skinLuma = luma ?? 0
        result.gamma = FaceAnalyzer.whitePlan(luma, amount: whiteAmount)

        // soft masks, sized by the face (live.py: fsk, fm, wm), blurred here at 1/4 size
        let fsz = result.faceHeight > 0 ? result.faceHeight : Float(image.height) * 0.25
        let scale = Float(q)
        let fsk = ImageOps.blur(skinEMA, width: wq, height: hq, radius: fsz / 30 / scale)
        let ftb = ImageOps.blur(featEMA, width: wq, height: hq, radius: fsz / 50 / scale)
        let wm = ImageOps.blur(skinEMA, width: wq, height: hq, radius: fsz / 12 / scale)
        var masks = [UInt8](repeating: 0, count: wq * hq * 2)
        for i in 0..<(wq * hq) {
            let smooth = fsk[i] * (1 - ftb[i])
            masks[2 * i] = UInt8(max(0, min(255, smooth * 255 + 0.5)))
            masks[2 * i + 1] = UInt8(max(0, min(255, wm[i] * 255 + 0.5)))
        }
        result.masks = masks
        result.totalMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        return result
    }

    /// `beauty.white_plan`: lift the face skin's median luma part of the way to 145, at most +30
    /// and +35% of where it is. Returns the luma gamma (1 = leave alone).
    static func whitePlan(_ current: Float?, amount: Float, target: Float = 145, maxLift: Float = 30) -> Float {
        guard let current, current > 5, current < target, amount > 0 else { return 1 }
        let new = current + min(amount * (target - current), maxLift, 0.35 * current)
        return log(new / 255) / log(current / 255)
    }

    // MARK: Detection (SCRFD-10G)

    private struct Face {
        var box: CGRect
        var score: Float
    }

    private func detect(_ image: BGRAImage, session: ORTSession, threshold: Float = 0.5, nms: Float = 0.4) throws -> [Face] {
        let size = 640
        let scale = Double(size) / Double(max(image.width, image.height))
        // the frame scaled into the top left of a black 640 square
        let fit = CGRect(x: 0, y: 0, width: Double(size) / scale, height: Double(size) / scale)
        let canvas = ImageOps.crop(image, rect: fit, outW: size, outH: size)
        let gain = SIMD3<Float>(repeating: 1 / 128)
        let offset = SIMD3<Float>(repeating: -127.5 / 128)
        let input = try ORTValue(
            tensorData: ImageOps.tensor(canvas, width: size, height: size, gain: gain, offset: offset),
            elementType: ORTTensorElementDataType.float, shape: [1, 3, NSNumber(value: size), NSNumber(value: size)])
        let outputs = try session.run(withInputs: [detectorInput: input], outputNames: Set(detectorOutputs), runOptions: nil)

        // tell the nine outputs apart by their size: per stride, scores (n), boxes (4n), keypoints (10n)
        var arrays: [[Float]] = []
        for name in detectorOutputs {
            guard let value = outputs[name] else { continue }
            let data = try value.tensorData() as Data
            arrays.append(data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) })
        }
        var faces: [Face] = []
        for stride in [8, 16, 32] {
            let grid = size / stride
            let n = grid * grid * 2
            guard let scores = arrays.first(where: { $0.count == n }),
                  let boxes = arrays.first(where: { $0.count == n * 4 }) else { continue }
            for i in 0..<n where scores[i] >= threshold {
                let cell = i / 2
                let cx = Float(cell % grid * stride), cy = Float(cell / grid * stride)
                let s = Float(stride)
                let x1 = cx - boxes[i * 4] * s, y1 = cy - boxes[i * 4 + 1] * s
                let x2 = cx + boxes[i * 4 + 2] * s, y2 = cy + boxes[i * 4 + 3] * s
                faces.append(Face(
                    box: CGRect(x: Double(x1) / scale, y: Double(y1) / scale,
                                width: Double(x2 - x1) / scale, height: Double(y2 - y1) / scale),
                    score: scores[i]))
            }
        }
        // greedy non-maximum suppression
        faces.sort { $0.score > $1.score }
        var kept: [Face] = []
        for face in faces {
            let overlaps = kept.contains { other in
                let inter = face.box.intersection(other.box)
                guard !inter.isNull else { return false }
                let a = inter.width * inter.height
                let union = face.box.width * face.box.height + other.box.width * other.box.height - a
                return union > 0 && Float(a / union) > nms
            }
            if !overlaps { kept.append(face) }
        }
        return kept
    }

    // MARK: Face parsing (BiSeNet, CelebAMask-HQ classes)

    private struct Region { var x0 = 0, y0 = 0, x1 = 0, y1 = 0 }

    /// Labels a 512 crop around the face and returns its skin and feature pixels on the 1/q canvas.
    private func parse(_ image: BGRAImage, box: CGRect, session: ORTSession, wq: Int, hq: Int) throws -> ([UInt8], [UInt8], Region) {
        let q = Double(FaceAnalyzer.q)
        let side = Double(max(box.width, box.height)) * 1.7
        let cx = Double(box.midX), cy = Double(box.midY)
        let rect = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side)
        let crop = ImageOps.crop(image, rect: rect, outW: 512, outH: 512)
        let mean = SIMD3<Float>(0.485, 0.456, 0.406), std = SIMD3<Float>(0.229, 0.224, 0.225)
        let input = try ORTValue(
            tensorData: ImageOps.tensor(crop, width: 512, height: 512, gain: 1 / (255 * std), offset: -mean / std),
            elementType: ORTTensorElementDataType.float, shape: [1, 3, 512, 512])
        let outputs = try session.run(withInputs: [parserInput: input], outputNames: [parserOutput], runOptions: nil)
        var skin = [UInt8](repeating: 0, count: wq * hq), feat = [UInt8](repeating: 0, count: wq * hq)
        var region = Region()
        guard let value = outputs[parserOutput] else { return (skin, feat, region) }
        let data = try value.tensorData() as Data
        let plane = 512 * 512
        let classes = data.count / MemoryLayout<Float>.stride / plane
        guard classes >= 18 else { return (skin, feat, region) }

        // arg max over the classes, then two lookups: is it skin, is it a feature
        var label = [UInt8](repeating: 0, count: plane)
        data.withUnsafeBytes { raw in
            let v = raw.bindMemory(to: Float.self)
            var best = [Float](repeating: 0, count: plane)
            for i in 0..<plane { best[i] = v[i] }
            for c in 1..<classes {
                let at = c * plane
                for i in 0..<plane where v[at + i] > best[i] {
                    best[i] = v[at + i]
                    label[i] = UInt8(c)
                }
            }
        }
        var isSkin = [Bool](repeating: false, count: 256), isFeat = [Bool](repeating: false, count: 256)
        for c in FaceAnalyzer.skinClasses { isSkin[c] = true }
        for c in FaceAnalyzer.featureClasses { isFeat[c] = true }

        region.x0 = max(0, Int((cx - side / 2) / q))
        region.y0 = max(0, Int((cy - side / 2) / q))
        region.x1 = min(wq, Int((cx + side / 2) / q + 1))
        region.y1 = min(hq, Int((cy + side / 2) / q + 1))
        guard region.x1 > region.x0, region.y1 > region.y0 else { return (skin, feat, region) }
        let toCrop = 512 / side
        for y in region.y0..<region.y1 {
            let v = Int(((Double(y) + 0.5) * q - rect.minY) * toCrop)
            guard v >= 0, v < 512 else { continue }
            for x in region.x0..<region.x1 {
                let u = Int(((Double(x) + 0.5) * q - rect.minX) * toCrop)
                guard u >= 0, u < 512 else { continue }
                let l = Int(label[v * 512 + u])
                if isSkin[l] { skin[y * wq + x] = 1 }
                if isFeat[l] { feat[y * wq + x] = 1 }
            }
        }
        return (skin, feat, region)
    }

    // MARK: Brightness

    /// Median luma (0-255) of pixels well inside the running face-skin mask, or nil with too few.
    private func skinLuma(_ image: BGRAImage, wq: Int, hq: Int) -> Float? {
        let q = FaceAnalyzer.q
        var histogram = [Int](repeating: 0, count: 256)
        var count = 0
        let pixels = image.data.assumingMemoryBound(to: UInt8.self)
        for y in 1..<(hq - 1) {
            for x in 1..<(wq - 1) {
                let i = y * wq + x
                // confident, and so are its neighbours (the 7 px erosion of the full-size mask)
                guard skinEMA[i] > 0.9, skinEMA[i - 1] > 0.9, skinEMA[i + 1] > 0.9,
                      skinEMA[i - wq] > 0.9, skinEMA[i + wq] > 0.9 else { continue }
                let p = (y * q + q / 2) * image.rowBytes + (x * q + q / 2) * 4
                let luma = 0.114 * Float(pixels[p]) + 0.587 * Float(pixels[p + 1]) + 0.299 * Float(pixels[p + 2])
                histogram[min(255, Int(luma))] += 1
                count += 1
            }
        }
        guard count >= 32 else { return nil }      // 500 full-size pixels
        var seen = 0
        for (value, n) in histogram.enumerated() {
            seen += n
            if seen * 2 >= count { return Float(value) }
        }
        return nil
    }
}
#else
/// Built without ONNX Runtime: the app has nothing to run the face models with, so the beauty
/// filter's controls stay hidden. (The Metal passes and the rest of the pipeline are in place.)
final class FaceAnalyzer {
    static let shared = FaceAnalyzer()
    static let available = false

    let queue = DispatchQueue(label: "beauty.analysis", qos: .userInitiated)
    let provider = ""

    func load(detectorPath: String, parserPath: String) throws {
        throw StashAPI.Failure(message: "This build has no model runtime.")
    }

    func reset() {}

    func analyse(_ buffer: CVPixelBuffer, whiteAmount: Float) throws -> BeautyResult { BeautyResult() }
}
#endif
