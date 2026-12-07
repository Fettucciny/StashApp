import CoreVideo
import Foundation
import Metal
import Observation

/// Connects the player to the beauty filter: takes frames from the renderer, runs the analysis in
/// the background (one frame at a time; frames that arrive meanwhile are skipped), and keeps what
/// the Metal passes need: the mask texture and the settings. Stage 1: face smoothing and whitening.
@MainActor
@Observable
final class BeautyEngine {
    /// The approved settings from the PC version (`live.py`).
    static let smooth: Float = 0.55
    static let keepDetail: Float = 0.35
    static let whiteAmount: Float = 0.5
    static let rosy: Float = 0.15

    private(set) var enabled = false
    /// Numbers only: what the analysis found and how long it took.
    private(set) var status = ""

    @ObservationIgnored private(set) var maskTexture: MTLTexture?
    @ObservationIgnored private(set) var gamma: Float = 1
    @ObservationIgnored private(set) var faceHeight: Float = 0

    @ObservationIgnored private var busy = false
    @ObservationIgnored private var loading = false
    @ObservationIgnored private var modelsLoaded = false
    @ObservationIgnored private var lastResult: CFAbsoluteTime = 0
    @ObservationIgnored private var rate = 0.0
    @ObservationIgnored private var provider = ""

    func setEnabled(_ on: Bool) {
        enabled = on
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
        gamma = 1
        faceHeight = 0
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
            let detector = ModelStore.path(ModelStore.models[0]).path
            let parser = ModelStore.path(ModelStore.models[1]).path
            analyzer.queue.async {
                var problem: String?
                var provider = ""
                let started = CFAbsoluteTimeGetCurrent()
                do {
                    try analyzer.load(detectorPath: detector, parserPath: parser)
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
        analyzer.queue.async {
            var result: BeautyResult?
            var problem: String?
            do {
                result = try analyzer.analyse(buffer, whiteAmount: BeautyEngine.whiteAmount)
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
        guard enabled, result.width > 0, result.masks.count == result.width * result.height * 2 else { return }
        if maskTexture == nil || maskTexture?.width != result.width || maskTexture?.height != result.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rg8Unorm, width: result.width, height: result.height, mipmapped: false)
            descriptor.usage = [.shaderRead]
            maskTexture = device.makeTexture(descriptor: descriptor)
        }
        if let texture = maskTexture {
            result.masks.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    texture.replace(region: MTLRegionMake2D(0, 0, result.width, result.height),
                                    mipmapLevel: 0, withBytes: base, bytesPerRow: result.width * 2)
                }
            }
        }
        gamma = result.gamma
        faceHeight = result.faceHeight

        let now = CFAbsoluteTimeGetCurrent()
        if lastResult > 0 {
            let instant = 1 / max(0.001, now - lastResult)
            rate = rate == 0 ? instant : 0.8 * rate + 0.2 * instant
        }
        lastResult = now
        status = String(
            format: "faces %d (+%d not faces) · detect %.0f ms · parse %.0f ms · total %.0f ms · %.1f analyses/s · skin luma %.0f · gamma %.2f · %@",
            result.faces, result.rejected, result.detectMs, result.parseMs, result.totalMs, rate,
            result.skinLuma, result.gamma, provider)
    }
}
