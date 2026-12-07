import CoreVideo
import Foundation
import Metal
import Observation

/// Connects the player to the beauty filter: takes frames from the renderer, runs the analysis in
/// the background (one frame at a time; frames that arrive meanwhile are skipped), and keeps what
/// the Metal passes need: the mask texture, the reshape field and the settings.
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

    @ObservationIgnored private(set) var maskTexture: MTLTexture?
    /// Where each pixel takes its colour from (reshape), as offsets in texture coordinates; nil = no reshape.
    @ObservationIgnored private(set) var fieldTexture: MTLTexture?
    @ObservationIgnored private var fieldStore: MTLTexture?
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

    @ObservationIgnored private var busy = false
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var modelsLoaded = false
    @ObservationIgnored private var lastResult: CFAbsoluteTime = 0
    @ObservationIgnored private var rate = 0.0
    @ObservationIgnored private var provider = ""
    @ObservationIgnored private var fullLine = ""
    @ObservationIgnored private var followMs = 0.0

    func setEnabled(_ on: Bool) {
        enabled = on
        version += 1
        if !on {
            status = ""
        } else if !ModelStore.shared.ready {
            status = "Download the face models in Settings first."
        } else {
            status = "Starting…"
        }
    }

    /// A new video: start the masks and the brightness average again.
    func reset() {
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

    /// Called by the renderer for every new video frame.
    func submit(_ buffer: CVPixelBuffer, device: MTLDevice) {
        guard enabled, !busy, !loading, ModelStore.shared.ready else { return }
        let analyzer = FaceAnalyzer.shared
        if !modelsLoaded {
            loading = true
            status = "Loading the face models (slow the first time)…"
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
                        self.enabled = false
                    } else {
                        self.modelsLoaded = true
                        self.provider = provider
                        self.status = String(format: "Models loaded in %.1f s (%@)", seconds, provider)
                    }
                }
            }
            return
        }
        busy = true
        let womenOnly = BeautyEngine.setting(BeautyEngine.womenOnlyKey)
        layersOn = BeautyEngine.setting(BeautyEngine.layersKey)
        let reshape: Reshape.Settings? = BeautyEngine.setting(BeautyEngine.reshapeKey) ? Reshape.Settings() : nil
        analyzer.queue.async {
            var result: BeautyResult?
            var problem: String?
            do {
                result = try analyzer.analyse(buffer, whiteAmount: BeautyEngine.whiteAmount,
                                              womenOnly: womenOnly, reshape: reshape)
            } catch {
                problem = error.localizedDescription
            }
            Task { @MainActor in
                self.busy = false
                if let result {
                    self.apply(result, device: device)
                } else if let problem {
                    self.status = "Analysis failed: \(problem)"
                }
            }
        }
    }

    private func apply(_ result: BeautyResult, device: MTLDevice) {
        guard enabled, result.width > 0 else { return }
        let newMasks = result.masks.count == result.width * result.height * 4
        if newMasks, maskTexture == nil || maskTexture?.width != result.width || maskTexture?.height != result.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: result.width, height: result.height, mipmapped: false)
            descriptor.usage = [.shaderRead]
            maskTexture = device.makeTexture(descriptor: descriptor)
        }
        if newMasks, let texture = maskTexture {
            result.masks.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    texture.replace(region: MTLRegionMake2D(0, 0, result.width, result.height),
                                    mipmapLevel: 0, withBytes: base, bytesPerRow: result.width * 4)
                }
            }
        }
        // the reshape field: a small two-channel float texture, read with interpolation
        if result.fieldWidth > 0, result.field.count == result.fieldWidth * result.fieldHeight * 2 {
            if fieldStore == nil || fieldStore?.width != result.fieldWidth || fieldStore?.height != result.fieldHeight {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rg16Float, width: result.fieldWidth, height: result.fieldHeight, mipmapped: false)
                descriptor.usage = [.shaderRead]
                fieldStore = device.makeTexture(descriptor: descriptor)
            }
            if let texture = fieldStore {
                result.field.withUnsafeBytes { bytes in
                    if let base = bytes.baseAddress {
                        texture.replace(region: MTLRegionMake2D(0, 0, result.fieldWidth, result.fieldHeight),
                                        mipmapLevel: 0, withBytes: base, bytesPerRow: result.fieldWidth * 4)
                    }
                }
            }
            fieldTexture = fieldStore
        } else {
            fieldTexture = nil
        }
        // the finishing layers' region masks: two small four-channel textures
        let cells = result.regionWidth * result.regionHeight
        if result.regionRect != nil, cells > 0, result.regionA.count == cells * 4, result.regionB.count == cells * 4 {
            if regionA == nil || regionA?.width != result.regionWidth || regionA?.height != result.regionHeight {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba8Unorm, width: result.regionWidth, height: result.regionHeight, mipmapped: false)
                descriptor.usage = [.shaderRead]
                regionA = device.makeTexture(descriptor: descriptor)
                regionB = device.makeTexture(descriptor: descriptor)
            }
            for (texture, bytes) in [(regionA, result.regionA), (regionB, result.regionB)] {
                bytes.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        texture?.replace(region: MTLRegionMake2D(0, 0, result.regionWidth, result.regionHeight),
                                         mipmapLevel: 0, withBytes: base, bytesPerRow: result.regionWidth * 4)
                    }
                }
            }
            regionRect = result.regionRect
            eyeDistance = result.eyeDistance
        } else {
            regionRect = nil
        }
        faceChroma = result.chroma
        faceLuma = result.faceLuma
        gamma = result.gamma
        faceHeight = result.faceHeight
        region = result.region
        version += 1

        let now = CFAbsoluteTimeGetCurrent()
        if lastResult > 0 {
            let instant = 1 / max(0.001, now - lastResult)
            rate = rate == 0 ? instant : 0.8 * rate + 0.2 * instant
        }
        lastResult = now
        if result.full {
            fullLine = String(
                format: "faces %d (+%d not faces, %d left alone) · detect %.0f · landmarks %.0f · parse %.0f · women-only %.0f · body %.0f · total %.0f ms",
                result.faces, result.rejected, result.others, result.detectMs, result.landmarkMs, result.parseMs,
                result.genderMs, result.bodyMs, result.totalMs)
        } else {
            followMs = followMs == 0 ? result.totalMs : 0.8 * followMs + 0.2 * result.totalMs
        }
        status = fullLine + String(
            format: "\nreshaping %d · field %.0f · layer masks %.0f · follow %.0f ms · %.1f analyses/s · skin luma %.0f · gamma %.2f · %@",
            result.reshaped, result.fieldMs, result.regionMs, followMs, rate, result.skinLuma, result.gamma, provider)
    }
}
