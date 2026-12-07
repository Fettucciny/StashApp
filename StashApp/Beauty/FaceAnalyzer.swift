import CoreML
import CoreVideo
import Foundation

/// What one analysis hands to the renderer. Masks are at 1/4 of the frame, four bytes a pixel:
/// 0 = smooth here (face skin without brows, eyes, lips, hair), 1 = smooth here (body skin),
/// 2 = skin of any kind (whiten here), 3 = features (brows, eyes, lips, hair).
struct BeautyResult {
    var width = 0
    var height = 0
    /// Empty when this analysis only followed the faces: the masks of the last full one stay.
    var masks: [UInt8] = []
    var faces = 0
    var rejected = 0
    var others = 0                     // faces left alone (not female, with "women only" on)
    var full = false                   // faces were searched for and their pixels labelled
    /// Where each pixel takes its colour from (reshape): offsets in picture widths / heights on
    /// a coarse grid, x and y in turn. Empty = no reshape.
    var field: [Float16] = []
    var fieldWidth = 0
    var fieldHeight = 0
    var reshaped = 0                   // faces being reshaped
    var landmarkMs = 0.0
    var genderMs = 0.0
    var fieldMs = 0.0
    /// The face skin's average colour (Cr, Cb centred on 0, as after whitening), nil until known.
    var chroma: SIMD2<Float>?
    var faceLuma: Float = 0.5          // the face skin's average brightness, 0...1
    /// The finishing layers' eight region masks as two four-channel pictures; empty = none.
    var regionA: [UInt8] = []
    var regionB: [UInt8] = []
    var regionWidth = 0
    var regionHeight = 0
    var regionRect: SIMD4<Float>?      // the part of the picture they touch, 0...1
    var eyeDistance: Float = 0         // of the largest face, in frame pixels
    var bodyMs = 0.0
    var regionMs = 0.0
    var faceHeight: Float = 0          // tallest face box in frame pixels, 0 without a face
    /// The part of the picture the masks touch (u0, v0, u1, v1 in 0...1); nil when they are empty.
    var region: SIMD4<Float>?
    var gamma: Float = 1               // luma gamma for whitening (1 = none)
    var skinLuma: Float = 0            // running median luma of the face skin (0-255), 0 unknown
    var detectMs = 0.0
    var parseMs = 0.0
    var totalMs = 0.0
    /// The frame this was worked out on: its time in the video, in seconds.
    var time = 0.0
}

/// The beauty filter's analysis, a port of `beauty.py` (`SCRFD`, `Landmark106`, `FaceParser`,
/// `Beauty.analyse` / `analyse_fast`), `clip_gender.py` and the bookkeeping in `live.py`: find
/// faces, place 106 landmarks on each, label their pixels, decide which are women's, keep running
/// masks, follow the faces between analyses and build the reshape field.
/// The models are Core ML conversions of the PC version's ONNX files (see `ModelStore`).
/// Two lanes: what moves with a face is worked out for every frame on `queue`; the slow steps
/// (finding faces, labelling pixels, women only, body skin) run beside it on `heavyQueue`.
final class FaceAnalyzer {
    static let shared = FaceAnalyzer()
    static let available = true

    let queue = DispatchQueue(label: "beauty.analysis", qos: .userInteractive)
    private let heavyQueue = DispatchQueue(label: "beauty.search", qos: .userInitiated)
    private(set) var loaded = false
    private(set) var provider = ""           // which engines the models run on, for the readout

    private var detector: MLModel?
    private var parser: MLModel?
    private var landmarker: MLModel?
    private var heavyLandmarker: MLModel?     // the slow lane's own copy: a model serves one thread at a time
    private var gender: MLModel?

    // running state (per video)
    private var skinEMA: [Float] = []
    private var featEMA: [Float] = []
    private var bodyEMA: [Float] = []
    private var chromaEMA: SIMD3<Float>?      // Cr, Cb, Y of the face skin
    private var emaSize = (0, 0)
    private var luma: Float?
    private var lastParse: CFAbsoluteTime = 0
    private var lastTime = 0.0                // the video time of the last frame followed
    private var previous: [Face] = []         // the faces being filtered, as of the last frame followed
    private var kept = BeautyResult()         // what the slow lane last found (masks aside)
    private var heavyBusy = false
    private var heavyProblem: String?
    private var generation = 0                // goes up with every new video: older answers are dropped
    private var nextFace = 0
    private var tracker = FaceTracker()
    private var genders: [GenderTrack] = []

    /// One face's female / male decision, smoothed over analyses.
    private struct GenderTrack {
        var box: CGRect
        var p: Float
        var female: Bool
        var samples = 1
        var skipped = 0
        var missed = 0
        var used = true
    }

    private static let q = 4                  // masks at 1/q of the frame
    private static let skinClasses: Set<Int> = [1, 10, 14]
    private static let featureClasses: Set<Int> = [2, 3, 4, 5, 6, 11, 12, 13, 17]

    /// Loads both compiled models. Slow the first time on a device (Core ML prepares them for
    /// its neural engine); call on `queue`.
    func load(detector detectorURL: URL, parser parserURL: URL, landmarks landmarksURL: URL, gender genderURL: URL) throws {
        guard !loaded else { return }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        detector = try MLModel(contentsOf: detectorURL, configuration: configuration)
        parser = try MLModel(contentsOf: parserURL, configuration: configuration)
        landmarker = try MLModel(contentsOf: landmarksURL, configuration: configuration)
        heavyLandmarker = try MLModel(contentsOf: landmarksURL, configuration: configuration)
        gender = try MLModel(contentsOf: genderURL, configuration: configuration)
        provider = "Core ML"
        loaded = true
    }

    /// Runs a model on one planar float picture (1 x 3 x side x side).
    private func run(_ model: MLModel, tensor: NSMutableData, side: Int) throws -> MLFeatureProvider {
        try withExtendedLifetime(tensor) {
            let plane = side * side
            let array = try MLMultiArray(
                dataPointer: tensor.mutableBytes, shape: [1, 3, NSNumber(value: side), NSNumber(value: side)],
                dataType: .float32,
                strides: [NSNumber(value: 3 * plane), NSNumber(value: plane), NSNumber(value: side), 1],
                deallocator: nil)
            let input = try MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: array)])
            return try model.prediction(from: input)
        }
    }

    /// A new video: forget the running masks and brightness. Call on `queue`.
    func reset() {
        generation += 1
        lastTime = 0
        previous = []
        kept = BeautyResult()
        tracker.reset()
        heavyQueue.async { [self] in
            skinEMA = []
            featEMA = []
            bodyEMA = []
            chromaEMA = nil
            emaSize = (0, 0)
            luma = nil
            lastParse = 0
            genders = []
        }
    }

    // MARK: One frame

    /// What the slow lane hands back: the faces it found and the masks made from them.
    private struct Found {
        var result: BeautyResult
        var faces: [Face]
    }

    /// The fast lane, for every frame it is given: places the landmarks again on the faces
    /// already known, follows them and builds what moves with a face (reshape field, layer
    /// masks). Whenever the slow lane is free it is given the same frame; `masksReady` is called
    /// on `queue` when it has finished one. `time` is the frame's time in the video.
    func analyse(_ buffer: CVPixelBuffer, time: Double, whiteAmount: Float, womenOnly: Bool,
                 reshape: Reshape.Settings?, masksReady: @escaping (BeautyResult) -> Void) throws -> BeautyResult {
        guard let landmarker, detector != nil, parser != nil else { return BeautyResult() }
        if let problem = heavyProblem {
            heavyProblem = nil
            throw StashAPI.Failure(message: problem)
        }
        let started = CFAbsoluteTimeGetCurrent()
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return BeautyResult() }
        let image = BGRAImage(data: base, width: CVPixelBufferGetWidth(buffer),
                              height: CVPixelBufferGetHeight(buffer), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        let q = FaceAnalyzer.q
        guard image.width / q > 8, image.height / q > 8 else { return BeautyResult() }

        if lastTime != 0, abs(time - lastTime) > 1 {
            // somewhere else in the video: the faces known are not these
            previous = []
            tracker.reset()
        }
        var dt = time - lastTime
        if !(dt > 0 && dt < 0.5) { dt = 1.0 / 30 }
        lastTime = time

        var result = kept
        result.time = time
        result.full = false
        result.masks = []
        result.detectMs = 0
        result.parseMs = 0
        result.genderMs = 0
        // the faces of the last frame, one frame on: new landmarks, and box and eye points
        // moved along with them
        for i in previous.indices {
            let old = previous[i]
            let lm = try landmarks(image, box: old.box, model: landmarker)
            var shift = Reshape.Point.zero
            if old.lm.count == lm.count {
                for n in lm.indices { shift += lm[n] - old.lm[n] }
                shift /= Double(max(1, lm.count))
            }
            previous[i].box = old.box.offsetBy(dx: shift.x, dy: shift.y)
            previous[i].kps = old.kps.map { $0 + shift }
            previous[i].lm = lm
            previous[i].ok = FaceAnalyzer.plausible(lm, box: previous[i].box, kps: previous[i].kps)
        }
        result.landmarkMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        follow(&result, image: image, dt: dt, reshape: reshape)

        if !heavyBusy {
            heavyBusy = true
            let snapshot = previous
            let generation = self.generation
            let frame = Unchecked(buffer)
            heavyQueue.async { [self] in
                var found: Found?
                var problem: String?
                do {
                    found = try search(frame.value, time: time, whiteAmount: whiteAmount, womenOnly: womenOnly)
                } catch {
                    problem = error.localizedDescription
                }
                queue.async { [self] in
                    heavyBusy = false
                    guard generation == self.generation else { return }
                    if let problem { heavyProblem = problem }
                    if let found {
                        merge(found, snapshot: snapshot)
                        masksReady(found.result)
                    }
                }
            }
        }
        result.totalMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        return result
    }

    /// The slow lane's faces replace the ones being followed. A face found where one was being
    /// followed (in the frame both lanes saw) carries on from where the fast lane has it now.
    private func merge(_ found: Found, snapshot: [Face]) {
        var taken = Set<Int>()
        var next: [Face] = []
        for var face in found.faces {
            var best = 0.3
            var at: Int?
            for (i, old) in snapshot.enumerated() where !taken.contains(i) {
                let inter = old.box.intersection(face.box)
                guard !inter.isNull else { continue }
                let shared = Double(inter.width * inter.height)
                let overlap = shared / (Double(old.box.width * old.box.height) + Double(face.box.width * face.box.height) - shared + 1e-6)
                if overlap > best {
                    best = overlap
                    at = i
                }
            }
            if let at, let now = previous.first(where: { $0.id == snapshot[at].id }), now.lm.count == 106 {
                taken.insert(at)
                let dx = now.box.midX - snapshot[at].box.midX, dy = now.box.midY - snapshot[at].box.midY
                let shift = Reshape.Point(Double(dx), Double(dy))
                face.box = face.box.offsetBy(dx: dx, dy: dy)
                face.kps = face.kps.map { $0 + shift }
                face.lm = now.lm
                face.ok = now.ok
                face.id = now.id
            } else {
                nextFace += 1
                face.id = nextFace
            }
            next.append(face)
        }
        previous = next
        kept = found.result
        kept.masks = []
    }

    /// The slow lane, on `heavyQueue`: faces are searched for and their pixels labelled, women's
    /// faces picked out, the body skin followed down from the face, and the soft masks made.
    private func search(_ buffer: CVPixelBuffer, time: Double, whiteAmount: Float, womenOnly: Bool) throws -> Found {
        guard let detector, let parser, let heavyLandmarker else { return Found(result: BeautyResult(), faces: []) }
        let started = CFAbsoluteTimeGetCurrent()
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return Found(result: BeautyResult(), faces: []) }
        let image = BGRAImage(data: base, width: CVPixelBufferGetWidth(buffer),
                              height: CVPixelBufferGetHeight(buffer), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        let q = FaceAnalyzer.q
        let wq = image.width / q, hq = image.height / q

        var result = BeautyResult()
        result.width = wq
        result.height = hq
        result.full = true
        result.time = time

        // faces: score >= 0.6 and at least 5% of the frame's height
        var found = try detect(image, model: detector).filter {
            $0.score >= 0.6 && $0.box.height >= 0.05 * CGFloat(image.height)
        }
        let detected = CFAbsoluteTimeGetCurrent()
        result.detectMs = (detected - started) * 1000
        for i in found.indices {
            found[i].lm = try landmarks(image, box: found[i].box, model: heavyLandmarker)
            found[i].ok = FaceAnalyzer.plausible(found[i].lm, box: found[i].box, kps: found[i].kps)
        }
        let marked = CFAbsoluteTimeGetCurrent()
        result.landmarkMs = (marked - detected) * 1000

        var skin = [UInt8](repeating: 0, count: wq * hq)
        var feat = [UInt8](repeating: 0, count: wq * hq)
        var filtered: [Face] = []
        var genderTime = 0.0
        var otherSkin = [UInt8](repeating: 0, count: wq * hq)       // of faces left alone
        var otherBoxes: [CGRect] = []
        for i in genders.indices { genders[i].used = false }
        for face in found {
            let (faceSkin, faceFeat, region) = try parse(image, box: face.box, model: parser, wq: wq, hq: hq)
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
            if womenOnly, let gender {
                let before = CFAbsoluteTimeGetCurrent()
                let female = try isFemale(image, box: face.box, model: gender)
                genderTime += CFAbsoluteTimeGetCurrent() - before
                if !female {
                    result.others += 1
                    otherBoxes.append(face.box)
                    for y in region.y0..<region.y1 {
                        for x in region.x0..<region.x1 where faceSkin[y * wq + x] != 0 { otherSkin[y * wq + x] = 1 }
                    }
                    continue
                }
            }
            filtered.append(face)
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
        for i in genders.indices { genders[i].missed = genders[i].used ? 0 : genders[i].missed + 1 }
        genders.removeAll { $0.missed > 15 }
        let parsed = CFAbsoluteTimeGetCurrent()
        result.genderMs = genderTime * 1000
        result.parseMs = (parsed - marked) * 1000 - result.genderMs

        // body skin: the face's own skin colour, followed from the face down the neck (1/4-size frame)
        let small = ImageOps.crop(image, rect: CGRect(x: 0, y: 0, width: wq * q, height: hq * q), outW: wq, outH: hq)
        var body = BodyMask.make(bgra: small, width: wq, height: hq, faceSkin: skin, features: feat)
        if !otherBoxes.isEmpty, body.contains(where: { $0 > 0 }) {
            // faces left alone share the skin tone: keep the body mask off them
            let tallest = Double(otherBoxes.map(\.height).max() ?? 0) / Double(q)
            let k = max(3, Int(tallest / 6)) | 1
            var cover = BodyMask.dilate(otherSkin, width: wq, height: hq, rows: BodyMask.square(k)).map(Float.init)
            for box in otherBoxes {
                let cx = Double(box.midX) / Double(q), cy = Double(box.midY) / Double(q)
                let rx = max(1, Double(box.width) / Double(q) * 0.65), ry = max(1, Double(box.height) / Double(q) * 0.7)
                let bx0 = max(0, Int(cx - rx)), bx1 = min(wq - 1, Int(cx + rx) + 1)
                let by0 = max(0, Int(cy - ry)), by1 = min(hq - 1, Int(cy + ry) + 1)
                guard bx1 >= bx0, by1 >= by0 else { continue }
                for y in by0...by1 {
                    for x in bx0...bx1 {
                        let ex = (Double(x) - cx) / rx, ey = (Double(y) - cy) / ry
                        if ex * ex + ey * ey <= 1 { cover[y * wq + x] = 1 }
                    }
                }
            }
            cover = BodyMask.gaussian(cover, width: wq, height: hq, sigma: Double(k) / 3)
            for i in 0..<(wq * hq) { body[i] *= 1 - min(1, max(0, cover[i] * 1.5)) }
        }
        let bodied = CFAbsoluteTimeGetCurrent()
        result.bodyMs = (bodied - parsed) * 1000

        // running masks (a parse keeps 0.55 of the face masks and 0.85 of the body mask, as in live.py)
        if emaSize != (wq, hq) {
            skinEMA = skin.map(Float.init)
            featEMA = feat.map(Float.init)
            bodyEMA = body
            emaSize = (wq, hq)
        } else {
            for i in 0..<(wq * hq) {
                skinEMA[i] = 0.55 * skinEMA[i] + 0.45 * Float(skin[i])
                featEMA[i] = 0.55 * featEMA[i] + 0.45 * Float(feat[i])
                bodyEMA[i] = 0.85 * bodyEMA[i] + 0.15 * body[i]
            }
        }

        // brightness of confident face skin, averaged over about 2 s
        if let now = skinLuma(image, wq: wq, hq: hq) {
            let dt = lastParse > 0 ? Float(parsed - lastParse) : 0
            let k = min(1, max(0.02, dt / 2))
            luma = luma.map { (1 - k) * $0 + k * now } ?? now
        }
        let previousParse = lastParse
        lastParse = parsed
        result.skinLuma = luma ?? 0
        result.gamma = FaceAnalyzer.whitePlan(luma, amount: whiteAmount)

        // soft masks, sized by the face (live.py: fsk, fm, wm), blurred here at 1/4 size
        let fsz = result.faceHeight > 0 ? result.faceHeight : Float(image.height) * 0.25
        let scale = Float(q)
        let fsk = ImageOps.blur(skinEMA, width: wq, height: hq, radius: fsz / 30 / scale)
        let ftb = ImageOps.blur(featEMA, width: wq, height: hq, radius: fsz / 50 / scale)
        let wm = ImageOps.blur(skinEMA, width: wq, height: hq, radius: fsz / 12 / scale)
        var masks = [UInt8](repeating: 0, count: wq * hq * 4)
        // the face skin's average colour, for the colour grade (about half a second's average)
        var sumCr: Float = 0, sumCb: Float = 0, sumY: Float = 0, sampled = 0
        var x0 = wq, y0 = hq, x1 = -1, y1 = -1
        for y in 0..<hq {
            for x in 0..<wq {
                let i = y * wq + x
                let smooth = UInt8(max(0, min(255, fsk[i] * (1 - ftb[i]) * 255 + 0.5)))
                let bodySmooth = UInt8(max(0, min(255, bodyEMA[i] * (1 - fsk[i]) * 255 + 0.5)))
                let white = UInt8(max(0, min(255, max(wm[i], bodyEMA[i]) * 255 + 0.5)))
                masks[4 * i] = smooth
                masks[4 * i + 1] = bodySmooth
                masks[4 * i + 2] = white
                masks[4 * i + 3] = UInt8(max(0, min(255, ftb[i] * 255 + 0.5)))
                if fsk[i] > 0.6 {
                    let b = Float(small[4 * i]) / 255, g = Float(small[4 * i + 1]) / 255, r = Float(small[4 * i + 2]) / 255
                    let luma = 0.299 * r + 0.587 * g + 0.114 * b
                    sumY += luma
                    sumCr += (r - luma) * 0.713
                    sumCb += (b - luma) * 0.564
                    sampled += 1
                }
                if smooth | bodySmooth | white != 0 {
                    x0 = min(x0, x); x1 = max(x1, x)
                    y0 = min(y0, y); y1 = max(y1, y)
                }
            }
        }
        result.masks = masks
        if x1 >= x0, y1 >= y0 {
            // one mask pixel of margin each way (the texture is read with interpolation)
            result.region = SIMD4(Float(max(0, x0 - 1)) / Float(wq), Float(max(0, y0 - 1)) / Float(hq),
                                  Float(min(wq, x1 + 2)) / Float(wq), Float(min(hq, y1 + 2)) / Float(hq))
        }
        if sampled > 25 {
            let now = SIMD3(sumCr, sumCb, sumY) / Float(sampled)
            let k = min(1, max(0.05, 2 * Float(parsed - previousParse)))
            chromaEMA = chromaEMA.map { previousParse > 0 ? (1 - k) * $0 + k * now : now } ?? now
        }
        if let c = chromaEMA {
            // the layers work on the whitened picture, where the colour has been scaled along with the brightness
            let y = max(c.z, 1e-4)
            let ratio = result.gamma < 0.999 ? min(1.6, max(1, pow(y, result.gamma) / y)) : 1
            result.chroma = SIMD2(c.x, c.y) * ratio
            result.faceLuma = c.z
        }
        result.totalMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        return Found(result: result, faces: filtered)
    }

    /// Follows the faces from the last analysis to this one and builds the reshape field.
    private func follow(_ result: inout BeautyResult, image: BGRAImage, dt: Double, reshape: Reshape.Settings?) {
        let seen = previous.map {
            FaceTracker.Seen(box: SIMD4(Double($0.box.minX), Double($0.box.minY), Double($0.box.maxX), Double($0.box.maxY)),
                             lm: $0.lm, kps: $0.kps, ok: $0.ok)
        }
        let tracked = tracker.update(seen, dt: dt)
        result.regionA = []
        result.regionB = []
        result.regionRect = nil
        result.field = []
        result.fieldWidth = 0
        result.fieldHeight = 0
        result.reshaped = 0
        // The layer masks and the reshape field both come from the landmarks and don't need each
        // other: they are made side by side.
        final class Work: @unchecked Sendable {
            var canvas: RegionMasks.Canvas?
            var field: Reshape.Field?
            var regionMs = 0.0
            var fieldMs = 0.0
        }
        let work = Work()
        let width = image.width, height = image.height
        let wanted = reshape != nil && tracked.contains(where: { $0.gain > 0.01 })
        // the grid: about 6 px at 1080p, coarser for a face that fills the picture (the field is smooth)
        let largest = previous.map { Double(max($0.box.width, $0.box.height)) }.max() ?? 0
        let step = max(4, height / 180, Int((largest * 1.6 / 96).rounded(.up)))
        DispatchQueue.concurrentPerform(iterations: 2) { part in
            let before = CFAbsoluteTimeGetCurrent()
            if part == 0 {
                work.canvas = RegionMasks.draw(faces: tracked.map { (lm: $0.lm, gain: $0.gain) }, steady: tracked.map(\.steady),
                                               width: width, height: height)
                work.regionMs = (CFAbsoluteTimeGetCurrent() - before) * 1000
            } else if wanted, let reshape {
                work.field = Reshape.field(width: width, height: height, step: step, faces: tracked, settings: reshape)
                work.fieldMs = (CFAbsoluteTimeGetCurrent() - before) * 1000
            }
        }
        result.regionMs = work.regionMs
        result.fieldMs = work.fieldMs
        if let canvas = work.canvas, let used = canvas.used {
            (result.regionA, result.regionB) = RegionMasks.packed(canvas)
            result.regionWidth = canvas.width
            result.regionHeight = canvas.height
            result.regionRect = SIMD4(Float(used.0) / Float(canvas.width), Float(used.1) / Float(canvas.height),
                                      Float(used.2) / Float(canvas.width), Float(used.3) / Float(canvas.height))
            result.eyeDistance = Float(canvas.eyeDistance)
        }
        guard let field = work.field else { return }
        guard field.used != nil else { return }
        var packed = [Float16](repeating: 0, count: field.width * field.height * 2)
        let sx = 1 / Float(image.width), sy = 1 / Float(image.height)
        for i in 0..<(field.width * field.height) {
            packed[2 * i] = Float16(field.dx[i] * sx)
            packed[2 * i + 1] = Float16(field.dy[i] * sy)
        }
        result.field = packed
        result.fieldWidth = field.width
        result.fieldHeight = field.height
        result.reshaped = field.stretch.count
    }

    // MARK: Landmarks (2d106det)

    /// 106 points on the face in `box`, in frame pixels.
    private func landmarks(_ image: BGRAImage, box: CGRect, model: MLModel) throws -> [Reshape.Point] {
        let side = Double(max(box.width, box.height)) * 1.5
        let rect = CGRect(x: Double(box.midX) - side / 2, y: Double(box.midY) - side / 2, width: side, height: side)
        let crop = ImageOps.crop(image, rect: rect, outW: 192, outH: 192)
        let outputs = try run(
            model, tensor: ImageOps.tensor(crop, width: 192, height: 192, gain: SIMD3(repeating: 1), offset: .zero),
            side: 192)
        guard let array = outputs.featureValue(for: "points")?.multiArrayValue else {
            throw StashAPI.Failure(message: "The landmark model gave no points.")
        }
        let values = MLShapedArray<Float>(converting: array).scalars
        guard values.count == 212 else {
            throw StashAPI.Failure(message: "The landmark model's output isn't the expected shape.")
        }
        let toFrame = side / 192
        return (0..<106).map { i in
            Reshape.Point(Double(rect.minX) + Double(values[2 * i] + 1) * 96 * toFrame,
                          Double(rect.minY) + Double(values[2 * i + 1] + 1) * 96 * toFrame)
        }
    }

    /// `check_landmarks`: the jaw contour spans the face and sits below the eyes, and most
    /// points are inside the box.
    private static func plausible(_ lm: [Reshape.Point], box: CGRect, kps: [Reshape.Point]) -> Bool {
        guard lm.count == 106, kps.count >= 2 else { return false }
        let w = Double(box.width), h = Double(box.height)
        let x0 = Double(box.minX) - 0.15 * w, x1 = Double(box.maxX) + 0.15 * w
        let y0 = Double(box.minY) - 0.15 * h, y1 = Double(box.maxY) + 0.15 * h
        let inside = lm.filter { $0.x > x0 && $0.x < x1 && $0.y > y0 && $0.y < y1 }.count
        let eyeY = (kps[0].y + kps[1].y) / 2
        let jawX = lm[0..<33].map(\.x), jawY = lm[0..<33].map(\.y).sorted()
        let across = (jawX.max()! - jawX.min()!) / max(1, w)
        return Double(inside) / 106 > 0.9 && across > 0.6 && jawY[16] > eyeY
    }

    // MARK: Women only (CLIP)

    /// `ClipGender` + `_is_female`: P(female) for the face, averaged per face over analyses, with
    /// two thresholds so the answer doesn't flip (off below 0.40, on above 0.70; a face seen for
    /// the first time counts as female above 0.65). A face that already has a few readings is
    /// looked at again only every fourth time.
    private func isFemale(_ image: BGRAImage, box: CGRect, model: MLModel) throws -> Bool {
        var at: Int?
        var best: CGFloat = 0
        for (i, track) in genders.enumerated() where !track.used {
            let inter = track.box.intersection(box)
            guard !inter.isNull else { continue }
            let a = inter.width * inter.height
            let o = a / (track.box.width * track.box.height + box.width * box.height - a + 1e-6)
            if o > best {
                best = o
                at = i
            }
        }
        if let i = at, best > 0.3 {
            if genders[i].samples >= 4, genders[i].skipped < 3 {
                genders[i].skipped += 1
            } else {
                let p = try femaleProbability(image, box: box, model: model)
                genders[i].p = 0.75 * genders[i].p + 0.25 * p
                genders[i].samples += 1
                genders[i].skipped = 0
            }
            genders[i].box = box
            genders[i].used = true
            if genders[i].female, genders[i].p < 0.40 {
                genders[i].female = false
            } else if !genders[i].female, genders[i].p > 0.70 {
                genders[i].female = true
            }
            return genders[i].female
        }
        let p = try femaleProbability(image, box: box, model: model)
        genders.append(GenderTrack(box: box, p: p, female: p > 0.65))
        return p > 0.65
    }

    private func femaleProbability(_ image: BGRAImage, box: CGRect, model: MLModel) throws -> Float {
        let side = Double(max(box.width, box.height)) * 1.5
        let rect = CGRect(x: Double(box.midX) - side / 2, y: Double(box.midY) - side / 2, width: side, height: side)
        let crop = ImageOps.crop(image, rect: rect, outW: 224, outH: 224)
        let mean = SIMD3<Float>(0.48145467, 0.4578275, 0.40821072), std = SIMD3<Float>(0.26862955, 0.2613026, 0.2757771)
        let outputs = try run(
            model, tensor: ImageOps.tensor(crop, width: 224, height: 224, gain: 1 / (255 * std), offset: -mean / std),
            side: 224)
        guard let array = outputs.featureValue(for: "female")?.multiArrayValue else {
            throw StashAPI.Failure(message: "The female/male model gave no answer.")
        }
        let logit = MLShapedArray<Float>(converting: array).scalars.first ?? 0
        return 1 / (1 + exp(-logit))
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
        var kps: [Reshape.Point] = []       // eyes (left, right in the picture), nose, mouth corners
        var lm: [Reshape.Point] = []
        var ok = false
        var id = 0                          // the same face keeps it from frame to frame
    }

    private func detect(_ image: BGRAImage, model: MLModel, threshold: Float = 0.5, nms: Float = 0.4) throws -> [Face] {
        let size = 640
        let scale = Double(size) / Double(max(image.width, image.height))
        // the frame scaled into the top left of a black 640 square
        let fit = CGRect(x: 0, y: 0, width: Double(size) / scale, height: Double(size) / scale)
        let canvas = ImageOps.crop(image, rect: fit, outW: size, outH: size)
        let gain = SIMD3<Float>(repeating: 1 / 128)
        let offset = SIMD3<Float>(repeating: -127.5 / 128)
        let outputs = try run(
            model, tensor: ImageOps.tensor(canvas, width: size, height: size, gain: gain, offset: offset), side: size)

        // per stride: scores (n), boxes (4n), five points (10n)
        func floats(_ name: String) -> [Float]? {
            guard let array = outputs.featureValue(for: name)?.multiArrayValue else { return nil }
            return MLShapedArray<Float>(converting: array).scalars
        }
        var faces: [Face] = []
        for stride in [8, 16, 32] {
            let grid = size / stride
            let n = grid * grid * 2
            guard let scores = floats("score_\(stride)"), let boxes = floats("bbox_\(stride)"),
                  let points = floats("kps_\(stride)"),
                  scores.count == n, boxes.count == n * 4, points.count == n * 10 else {
                throw StashAPI.Failure(message: "The face detector's output isn't the expected shape.")
            }
            for i in 0..<n where scores[i] >= threshold {
                let cell = i / 2
                let cx = Float(cell % grid * stride), cy = Float(cell / grid * stride)
                let s = Float(stride)
                let x1 = cx - boxes[i * 4] * s, y1 = cy - boxes[i * 4 + 1] * s
                let x2 = cx + boxes[i * 4 + 2] * s, y2 = cy + boxes[i * 4 + 3] * s
                faces.append(Face(
                    box: CGRect(x: Double(x1) / scale, y: Double(y1) / scale,
                                width: Double(x2 - x1) / scale, height: Double(y2 - y1) / scale),
                    score: scores[i],
                    kps: (0..<5).map { k in
                        Reshape.Point(Double(cx + points[i * 10 + 2 * k] * s) / scale,
                                      Double(cy + points[i * 10 + 2 * k + 1] * s) / scale)
                    }))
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
    private func parse(_ image: BGRAImage, box: CGRect, model: MLModel, wq: Int, hq: Int) throws -> ([UInt8], [UInt8], Region) {
        let q = Double(FaceAnalyzer.q)
        let side = Double(max(box.width, box.height)) * 1.7
        let cx = Double(box.midX), cy = Double(box.midY)
        let rect = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side)
        let crop = ImageOps.crop(image, rect: rect, outW: 512, outH: 512)
        let mean = SIMD3<Float>(0.485, 0.456, 0.406), std = SIMD3<Float>(0.229, 0.224, 0.225)
        let outputs = try run(
            model, tensor: ImageOps.tensor(crop, width: 512, height: 512, gain: 1 / (255 * std), offset: -mean / std),
            side: 512)
        var skin = [UInt8](repeating: 0, count: wq * hq), feat = [UInt8](repeating: 0, count: wq * hq)
        var region = Region()
        // the model ends in an arg max: one class number a pixel
        guard let array = outputs.featureValue(for: "classes")?.multiArrayValue else { return (skin, feat, region) }
        let label = MLShapedArray<Int32>(converting: array).scalars
        guard label.count == 512 * 512 else {
            throw StashAPI.Failure(message: "The face parser's output isn't the expected shape.")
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
                let l = Int(label[v * 512 + u]) & 255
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
