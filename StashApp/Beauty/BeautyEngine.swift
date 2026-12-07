import CoreVideo
import Foundation
import Metal
import Observation

/// Connects the player to the beauty filter. The renderer hands over frames a little before
/// they are due (`lookahead`), each with its time in the video; the analysis runs in the
/// background and its answers are kept by that time. When a frame is drawn, `select` puts up the
/// answer worked out on that very frame (or the nearest one there is), so the masks and the
/// reshape sit on the face wherever it has moved to.
@MainActor
@Observable
final class BeautyEngine {
    /// The approved settings from the PC version (`live.py`).
    static let smooth: Float = 0.55
    static let keepDetail: Float = 0.35
    static let whiteAmount: Float = 0.5
    static let rosy: Float = 0.15
    static let keepBodyDetail: Float = 0.3
    // the finishing layers (`enhance.py`, the user's picks)
    static let grade: Float = 0.5, sharpen: Float = 0.75, darkCircles: Float = 0.9, smileLines: Float = 0.75
    static let lips: Float = 0.35, blush: Float = 0.3, contour: Float = 0.3, eyeBright: Float = 0.6, teeth: Float = 0.75

    /// Settings → Beauty filter. Both default to on.
    static let womenOnlyKey = "beauty.womenOnly"
    static let reshapeKey = "beauty.reshape"
    static let layersKey = "beauty.layers"
    static func setting(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    private(set) var enabled = false
    /// Numbers only: what the analysis found and how long it took.
    private(set) var status = ""
    /// What the viewer needs to be told (models missing, loading, a failure); "" when all is well.
    private(set) var notice = ""

    @ObservationIgnored private(set) var maskTexture: MTLTexture?
    /// Where each pixel takes its colour from (reshape), as offsets in texture coordinates; nil = no reshape.
    @ObservationIgnored private(set) var fieldTexture: MTLTexture?
    /// The finishing layers: on or off, their region masks, where those are, and what they need to know about the face.
    @ObservationIgnored private(set) var layersOn = true
    @ObservationIgnored private(set) var regionA: MTLTexture?
    @ObservationIgnored private(set) var regionB: MTLTexture?
    @ObservationIgnored private(set) var regionRect: SIMD4<Float>?
    @ObservationIgnored private(set) var faceChroma: SIMD2<Float>?
    @ObservationIgnored private(set) var faceLuma: Float = 0.5
    @ObservationIgnored private(set) var eyeDistance: Float = 0
    @ObservationIgnored private(set) var gamma: Float = 1
    @ObservationIgnored private(set) var faceHeight: Float = 0
    /// The part of the picture the masks touch; nil = nothing to filter in this frame.
    @ObservationIgnored private(set) var region: SIMD4<Float>?
    /// Goes up whenever what the renderer draws with has changed (so it knows to draw again).
    @ObservationIgnored private(set) var version = 0
    /// How long before its turn the renderer should hand a frame over: a little more than the
    /// analysis has been taking.
    @ObservationIgnored private(set) var lookahead = 0.12

    /// Textures are written while the GPU may still be drawing the frame before with the last
    /// one: each kind takes turns over three.
    private struct Ring {
        var textures: [MTLTexture?] = [nil, nil, nil]
        var at = 0

        mutating func write(_ bytes: UnsafeRawBufferPointer, width: Int, height: Int, format: MTLPixelFormat,
                            rowBytes: Int, device: MTLDevice) -> MTLTexture? {
            at = (at + 1) % textures.count
            if textures[at]?.width != width || textures[at]?.height != height {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: format, width: width, height: height, mipmapped: false)
                descriptor.usage = [.shaderRead]
                textures[at] = device.makeTexture(descriptor: descriptor)
            }
            guard let texture = textures[at], let base = bytes.baseAddress else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: rowBytes)
            return texture
        }
    }

    @ObservationIgnored private var maskRing = Ring()
    @ObservationIgnored private var fieldRing = Ring()
    @ObservationIgnored private var regionARing = Ring()
    @ObservationIgnored private var regionBRing = Ring()
    /// The answers waiting for their frames, by time: what follows the faces, and the skin masks.
    @ObservationIgnored private var follows: [BeautyResult] = []
    @ObservationIgnored private var maskSets: [BeautyResult] = []
    @ObservationIgnored private var shownFollow: Double?
    @ObservationIgnored private var shownMasks: Double?
    @ObservationIgnored private var epoch = 0             // goes up with every new video

    @ObservationIgnored private var busy = false
    @ObservationIgnored private var waiting: (buffer: CVPixelBuffer, time: Double, handed: CFAbsoluteTime)?
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var modelsLoaded = false
    @ObservationIgnored private var lastResult: CFAbsoluteTime = 0
    @ObservationIgnored private var rate = 0.0
    @ObservationIgnored private var searchRate = 0.0
    @ObservationIgnored private var lastSearch: CFAbsoluteTime = 0
    @ObservationIgnored private var latency = 0.0
    @ObservationIgnored private var exact = 0.0           // share of frames drawn with their own answer
    @ObservationIgnored private var provider = ""
    @ObservationIgnored private var fullLine = ""
    @ObservationIgnored private var followLine = ""
    @ObservationIgnored private var followMs = 0.0
    @ObservationIgnored private var lastStatus: CFAbsoluteTime = 0

    func setEnabled(_ on: Bool) {
        enabled = on
        version += 1
        notice = ""
        if !on {
            status = ""
        } else if !ModelStore.shared.ready {
            status = "Download the face models in Settings first."
            notice = status
        } else {
            status = "Starting…"
        }
    }

    /// A new video: start the masks and the brightness average again.
    func reset() {
        epoch += 1
        waiting = nil
        follows = []
        maskSets = []
        shownFollow = nil
        shownMasks = nil
        maskTexture = nil
        fieldTexture = nil
        regionRect = nil
        faceChroma = nil
        gamma = 1
        faceHeight = 0
        region = nil
        version += 1
        let analyzer = FaceAnalyzer.shared
        analyzer.queue.async { analyzer.reset() }
    }

    /// Called by the renderer for every video frame, as early as it has it. `time` is the
    /// frame's time in the video. A frame that arrives while another is being looked at waits
    /// (only the newest one does), so the analysis is never idle while there are frames.
    func submit(_ buffer: CVPixelBuffer, time: Double, device: MTLDevice) {
        guard enabled, !loading, ModelStore.shared.ready else { return }
        if busy {
            waiting = (buffer, time, CFAbsoluteTimeGetCurrent())
            return
        }
        let analyzer = FaceAnalyzer.shared
        if !modelsLoaded {
            loading = true
            status = "Loading the face models (slow the first time)…"
            notice = status
            let detector = ModelStore.compiled(ModelStore.models[0])
            let parser = ModelStore.compiled(ModelStore.models[1])
            let landmarks = ModelStore.compiled(ModelStore.models[2])
            let gender = ModelStore.compiled(ModelStore.models[3])
            analyzer.queue.async {
                var problem: String?
                var provider = ""
                let started = CFAbsoluteTimeGetCurrent()
                do {
                    try analyzer.load(detector: detector, parser: parser, landmarks: landmarks, gender: gender)
                    provider = analyzer.provider
                } catch {
                    problem = error.localizedDescription
                }
                let seconds = CFAbsoluteTimeGetCurrent() - started
                Task { @MainActor in
                    self.loading = false
                    if let problem {
                        self.status = "The models couldn't be loaded: \(problem)"
                        self.notice = self.status
                        self.enabled = false
                    } else {
                        self.modelsLoaded = true
                        self.provider = provider
                        self.status = String(format: "Models loaded in %.1f s (%@)", seconds, provider)
                        self.notice = ""
                    }
                }
            }
            return
        }
        start(buffer, time: time, handed: CFAbsoluteTimeGetCurrent(), device: device)
    }

    private func start(_ buffer: CVPixelBuffer, time: Double, handed: CFAbsoluteTime, device: MTLDevice) {
        let analyzer = FaceAnalyzer.shared
        busy = true
        let womenOnly = BeautyEngine.setting(BeautyEngine.womenOnlyKey)
        layersOn = BeautyEngine.setting(BeautyEngine.layersKey)
        let reshape: Reshape.Settings? = BeautyEngine.setting(BeautyEngine.reshapeKey) ? Reshape.Settings() : nil
        let epoch = self.epoch
        let frame = Unchecked(buffer)
        analyzer.queue.async {
            var result: BeautyResult?
            var problem: String?
            do {
                result = try analyzer.analyse(
                    frame.value, time: time, whiteAmount: BeautyEngine.whiteAmount, womenOnly: womenOnly, reshape: reshape
                ) { masks in
                    Task { @MainActor in
                        guard self.enabled, epoch == self.epoch else { return }
                        self.keepMasks(masks)
                    }
                }
            } catch {
                problem = error.localizedDescription
            }
            Task { @MainActor in
                self.busy = false
                if let next = self.waiting {
                    self.waiting = nil
                    if self.enabled { self.start(next.buffer, time: next.time, handed: next.handed, device: device) }
                }
                guard epoch == self.epoch else { return }
                if let result {
                    self.keepFollow(result, took: CFAbsoluteTimeGetCurrent() - handed)
                } else if let problem {
                    self.status = "Analysis failed: \(problem)"
                    self.notice = self.status
                }
            }
        }
    }

    private static func insert(_ result: BeautyResult, into list: inout [BeautyResult]) {
        var at = list.count
        while at > 0, list[at - 1].time > result.time { at -= 1 }
        list.insert(result, at: at)
        if list.count > 48 { list.removeFirst(list.count - 48) }
    }

    private func keepFollow(_ result: BeautyResult, took: Double) {
        guard enabled else { return }
        if !notice.isEmpty { notice = "" }
        BeautyEngine.insert(result, into: &follows)
        noteRate(took: took, result: result)
    }

    private func noteRate(took: Double, result: BeautyResult) {
        let now = CFAbsoluteTimeGetCurrent()
        if lastResult > 0 {
            let instant = 1 / max(0.001, now - lastResult)
            rate = rate == 0 ? instant : 0.9 * rate + 0.1 * instant
        }
        lastResult = now
        latency = latency == 0 ? took : 0.9 * latency + 0.1 * took
        // a frame should be handed over early enough that its answer is there when it is drawn
        lookahead = min(0.3, max(0.06, latency * 1.6 + 0.03))
        followMs = followMs == 0 ? result.totalMs : 0.9 * followMs + 0.1 * result.totalMs
        followLine = String(
            format: "follow: reshaping %d · landmarks %.0f · field %.0f · layer masks %.0f · total %.0f ms · %.0f frames/s · answer after %.0f ms · handed over %.0f ms early · own answer on %.0f%% of frames",
            result.reshaped, result.landmarkMs, result.fieldMs, result.regionMs, followMs, rate, latency * 1000,
            lookahead * 1000, exact * 100)
        showStatus()
    }

    private func keepMasks(_ result: BeautyResult) {
        guard result.width > 0, result.masks.count == result.width * result.height * 4 else { return }
        BeautyEngine.insert(result, into: &maskSets)
        let now = CFAbsoluteTimeGetCurrent()
        if lastSearch > 0 {
            let instant = 1 / max(0.001, now - lastSearch)
            searchRate = searchRate == 0 ? instant : 0.8 * searchRate + 0.2 * instant
        }
        lastSearch = now
        fullLine = String(
            format: "search: faces %d (+%d not faces, %d left alone) · detect %.0f · landmarks %.0f · parse %.0f · women-only %.0f · body %.0f · total %.0f ms · %.1f/s · skin luma %.0f · gamma %.2f · %@",
            result.faces, result.rejected, result.others, result.detectMs, result.landmarkMs, result.parseMs,
            result.genderMs, result.bodyMs, result.totalMs, searchRate, result.skinLuma, result.gamma, provider)
        showStatus()
    }

    /// The readout is for people: a few times a second is plenty.
    private func showStatus() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastStatus > 0.25 else { return }
        lastStatus = now
        status = fullLine.isEmpty ? followLine : fullLine + "\n" + followLine
    }

    /// Called by the renderer before it draws the frame of `time`: puts up the answers that
    /// belong to it. `fresh` = this frame is drawn for the first time.
    func select(_ time: Double, fresh: Bool, device: MTLDevice) {
        guard enabled else { return }
        // what follows the face: the answer worked out on this frame, else the nearest in time,
        // else the last one before
        var pick: Int?
        var distance = Double.infinity
        for (i, one) in follows.enumerated() {
            let d = abs(one.time - time)
            if d < distance {
                distance = d
                pick = i
            }
        }
        if distance > 0.1 { pick = follows.lastIndex(where: { $0.time <= time }) }
        if fresh { exact = 0.97 * exact + (distance < 0.0005 ? 0.03 : 0) }
        if let pick, follows[pick].time != shownFollow {
            putUp(follows[pick], device: device)
            shownFollow = follows[pick].time
            version += 1
        }
        // the skin masks: the newest made from a frame no later than this one
        if let at = maskSets.lastIndex(where: { $0.time <= time + 0.0005 }) ?? (shownMasks == nil && !maskSets.isEmpty ? 0 : nil),
           maskSets[at].time != shownMasks {
            let set = maskSets[at]
            set.masks.withUnsafeBytes { bytes in
                maskTexture = maskRing.write(bytes, width: set.width, height: set.height, format: .rgba8Unorm,
                                             rowBytes: set.width * 4, device: device)
            }
            region = set.region
            gamma = set.gamma
            faceHeight = set.faceHeight
            faceChroma = set.chroma
            faceLuma = set.faceLuma
            shownMasks = set.time
            version += 1
        }
        // answers whose frames have gone by, or that belong to somewhere else in the video
        follows.removeAll { ($0.time < time - 0.25 || $0.time > time + 2) && $0.time != shownFollow }
        maskSets.removeAll { ($0.time < time - 1 || $0.time > time + 2) && $0.time != shownMasks }
    }

    private func putUp(_ result: BeautyResult, device: MTLDevice) {
        // the reshape field: a small two-channel float texture, read with interpolation
        if result.fieldWidth > 0, result.field.count == result.fieldWidth * result.fieldHeight * 2 {
            result.field.withUnsafeBytes { bytes in
                fieldTexture = fieldRing.write(bytes, width: result.fieldWidth, height: result.fieldHeight, format: .rg16Float,
                                               rowBytes: result.fieldWidth * 4, device: device)
            }
        } else {
            fieldTexture = nil
        }
        // the finishing layers' region masks: two small four-channel textures
        let cells = result.regionWidth * result.regionHeight
        if result.regionRect != nil, cells > 0, result.regionA.count == cells * 4, result.regionB.count == cells * 4 {
            result.regionA.withUnsafeBytes { bytes in
                regionA = regionARing.write(bytes, width: result.regionWidth, height: result.regionHeight, format: .rgba8Unorm,
                                            rowBytes: result.regionWidth * 4, device: device)
            }
            result.regionB.withUnsafeBytes { bytes in
                regionB = regionBRing.write(bytes, width: result.regionWidth, height: result.regionHeight, format: .rgba8Unorm,
                                            rowBytes: result.regionWidth * 4, device: device)
            }
            regionRect = regionA != nil && regionB != nil ? result.regionRect : nil
            eyeDistance = result.eyeDistance
        } else {
            regionRect = nil
        }
    }
}
