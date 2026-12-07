import AVFoundation
import MetalKit
import SwiftUI

/// Carries values the compiler can't check into a closure that runs later.
struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Apple's player as a frame source.
final class PlayerItemFrames: FrameSource {
    let output: AVPlayerItemVideoOutput

    init(output: AVPlayerItemVideoOutput) {
        self.output = output
    }

    func nextFrame() -> CVPixelBuffer? {
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: time) else { return nil }
        return output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
    }

    func nextTimedFrame() -> (time: Double, buffer: CVPixelBuffer)? {
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: time) else { return nil }
        var shown = CMTime.invalid
        guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shown) else { return nil }
        return (time: shown.isNumeric ? shown.seconds : Double.nan, buffer: buffer)
    }
}

/// Pulls decoded frames from the current source (Apple's player or the app's engine) and draws them with Metal.
/// Each frame arrives as a GPU texture without a copy (`CVMetalTextureCache`). With the beauty
/// filter on, the frame goes through the passes in Shaders.metal on its way to the screen.
@MainActor
final class VideoRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let plain: MTLRenderPipelineState
    private let prep: MTLRenderPipelineState?
    private let blur: MTLRenderPipelineState?
    private let coeff: MTLRenderPipelineState?
    private let finish: MTLRenderPipelineState?
    private let enhancePrep: MTLRenderPipelineState?
    private let enhanceBlur: MTLRenderPipelineState?
    private let source: () -> FrameSource?
    private let beauty: BeautyEngine?
    /// Called for every frame: nil when it is on its way to the screen, or why it can't be shown.
    private let onFrame: (String?) -> Void
    private var cache: CVMetalTextureCache?
    private let hdr: HDRConverter?
    private var frame: CVMetalTexture?      // keeps the pixel buffer alive while its texture is shown
    private var texture: MTLTexture?
    /// A frame made ready for drawing (and handed to the beauty filter) before its turn.
    private struct Ready {
        var time: Double
        var holder: CVMetalTexture
        var texture: MTLTexture
    }
    private var ahead: [Ready] = []
    private var shownTime = 0.0
    private var work: [MTLTexture] = []     // four half-size float textures: pair A (0, 1), pair B (2, 3)
    private var quarter: [MTLTexture] = []  // five quarter-size float textures for the finishing layers
    // what the last drawn picture was made from, to skip drawing the same thing again
    private var drawnVersion = -1
    private var drawnSize = CGSize.zero

    private struct BlurParams {
        var step: SIMD2<Float>
        var radius: Int32
        var unused: Int32 = 0
    }

    private struct WideBlurParams {
        var step: SIMD2<Float>
        var radius: Int32
        var level: Float
    }

    /// As in Shaders.metal.
    private struct FinalParams {
        var smooth: SIMD4<Float>
        var flags: SIMD4<Float>
        var face: SIMD4<Float>
        var size: SIMD4<Float>
        var layersA: SIMD4<Float>
        var layersB: SIMD4<Float>
        var layersC: SIMD4<Float>
    }

    init?(source: @escaping () -> FrameSource?, beauty: BeautyEngine?, onFrame: @escaping (String?) -> Void) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        func pipeline(_ fragment: String, _ formats: [MTLPixelFormat]) -> MTLRenderPipelineState? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "video_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            for (i, format) in formats.enumerated() { descriptor.colorAttachments[i].pixelFormat = format }
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        guard let plain = pipeline("video_fragment", [.bgra8Unorm]) else { return nil }
        let pair: [MTLPixelFormat] = [.rgba16Float, .rgba16Float]
        self.device = device
        self.queue = queue
        self.plain = plain
        self.prep = pipeline("beauty_prep", pair)
        self.blur = pipeline("beauty_blur", pair)
        self.coeff = pipeline("beauty_coeff", pair)
        self.finish = pipeline("beauty_final", [.bgra8Unorm])
        self.enhancePrep = pipeline("enhance_prep", [.rgba16Float])
        self.enhanceBlur = pipeline("enhance_blur_h", pair)
        self.source = source
        self.hdr = HDRConverter(device: device, library: library)
        self.beauty = beauty
        self.onFrame = onFrame
        super.init()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// Makes a frame drawable (10-bit and HDR frames are converted first) and hands it to the
    /// beauty filter with its time.
    private func ready(_ buffer: CVPixelBuffer, time: Double) -> Ready? {
        guard let cache else { return nil }
        if HDRConverter.handles(buffer) {
            // the decoder's own YCbCr (10-bit video, HDR): make an ordinary frame of it first
            // (tone-mapped if HDR); everything after works on that
            guard let hdr, let commands = queue.makeCommandBuffer() else {
                onFrame("no converter for \(HDRConverter.name(of: buffer)) frames")
                return nil
            }
            guard let converted = hdr.convert(buffer, cache: cache, commands: commands) else {
                commands.commit()
                onFrame("a \(HDRConverter.name(of: buffer)) frame couldn't be converted")
                return nil
            }
            if let beauty, beauty.enabled {
                // the analysis reads the converted frame from memory: only once the GPU has written it
                let box = Unchecked((converted.buffer, device))
                commands.addCompletedHandler { _ in
                    Task { @MainActor in beauty.submit(box.value.0, time: time, device: box.value.1) }
                }
            }
            commands.commit()
            return Ready(time: time, holder: converted.holder, texture: converted.texture)
        }
        var made: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, buffer, nil, .bgra8Unorm,
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &made)
        guard let made, let texture = CVMetalTextureGetTexture(made) else {
            onFrame("frames arrive as \(HDRConverter.name(of: buffer)), which Metal didn't take")
            return nil
        }
        beauty?.submit(buffer, time: time, device: device)
        return Ready(time: time, holder: made, texture: texture)
    }

    func draw(in view: MTKView) {
        var fresh = false
        let frames = source()
        // With the beauty filter on, frames are taken in hand a little before they are due, so
        // each is drawn with the masks worked out on that very frame.
        if let beauty, beauty.enabled, let frames {
            for coming in frames.upcomingFrames(within: beauty.lookahead) where ahead.count < 24 {
                if let one = ready(coming.buffer, time: coming.time) { ahead.append(one) }
            }
        }
        if let incoming = frames?.nextTimedFrame() {
            fresh = true
            // a source without times (or none that can be trusted): the moment it is drawn
            let time = incoming.time.isFinite ? incoming.time : CACurrentMediaTime()
            let one = ahead.first(where: { abs($0.time - time) < 0.0005 }) ?? ready(incoming.buffer, time: time)
            if let one {
                frame = one.holder
                texture = one.texture
                shownTime = time
                onFrame(nil)
            }
            ahead.removeAll { $0.time <= time + 0.0005 || $0.time > time + 2 }
        }
        if let beauty, beauty.enabled, texture != nil {
            beauty.select(shownTime, fresh: fresh, device: device)
        }

        // The display refreshes more often than most videos have frames: with no new frame, no
        // new masks and the same size, what is on screen is already right.
        let version = beauty?.version ?? 0
        if !fresh, version == drawnVersion, view.drawableSize == drawnSize { return }
        drawnVersion = version
        drawnSize = view.drawableSize

        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = queue.makeCommandBuffer() else { return }

        var filtered = false
        if let texture, let beauty, beauty.enabled, let masks = beauty.maskTexture, let finish {
            // textures the last pass doesn't need this time are stood in for by the mask texture
            var coeffA = masks, coeffB = masks
            if let region = beauty.region, let prep, let blur, let coeff, prepareWork(for: texture) {
                // radius as in live.py: face height / 28 at full size; the guided filter works at half size
                let faceHeight = beauty.faceHeight > 0 ? beauty.faceHeight : Float(texture.height) * 0.25
                let radius = Int32(min(48, max(1, max(3, Int(faceHeight / 28)) / 2)))
                let across = BlurParams(step: SIMD2(1 / Float(work[0].width), 0), radius: radius)
                let down = BlurParams(step: SIMD2(0, 1 / Float(work[0].height)), radius: radius)
                var eps: Float = 0.008

                // Only the masks' rectangle goes through the smoothing passes, widened by what the
                // two rounds of blurring read beyond it.
                let area = scissor(region, in: work[0], pad: 2 * Int(radius) + 6)
                offscreen(commands, pipeline: prep, from: [texture], to: [work[0], work[1]], area: area)
                offscreen(commands, pipeline: blur, from: [work[0], work[1]], to: [work[2], work[3]], area: area, blur: across)
                offscreen(commands, pipeline: blur, from: [work[2], work[3]], to: [work[0], work[1]], area: area, blur: down)
                offscreen(commands, pipeline: coeff, from: [work[0], work[1]], to: [work[2], work[3]], area: area) { encoder in
                    encoder.setFragmentBytes(&eps, length: MemoryLayout<Float>.stride, index: 0)
                }
                offscreen(commands, pipeline: blur, from: [work[2], work[3]], to: [work[0], work[1]], area: area, blur: across)
                offscreen(commands, pipeline: blur, from: [work[0], work[1]], to: [work[2], work[3]], area: area, blur: down)
                coeffA = work[2]
                coeffB = work[3]
            }

            // the finishing layers' own passes, at quarter size over the faces' rectangle
            var regions = false
            if beauty.layersOn, let rect = beauty.regionRect, beauty.regionA != nil, beauty.regionB != nil,
               let enhancePrep, let enhanceBlur, let blur, prepareQuarter(for: texture) {
                let w = quarter[0].width, h = quarter[0].height
                // the PC blurs twice with a box of 0.87 x sigma; one box 1.41 times as wide comes close
                let sigma = 0.16 * beauty.eyeDistance / 4
                let radius = Int32(min(40, max(1, Int((sigma * 0.87 * 1.41).rounded()))))
                var wideParams = WideBlurParams(step: SIMD2(1 / Float(w), 0), radius: radius, level: beauty.faceLuma)
                let down = BlurParams(step: SIMD2(0, 1 / Float(h)), radius: radius)
                offscreen(commands, pipeline: enhancePrep, from: [texture, masks], to: [quarter[0]],
                          area: scissor(rect, in: quarter[0], pad: 2 * Int(radius) + 6))
                let area = scissor(rect, in: quarter[0], pad: Int(radius) + 4)
                offscreen(commands, pipeline: enhanceBlur, from: [quarter[0]], to: [quarter[1], quarter[2]], area: area) { encoder in
                    encoder.setFragmentBytes(&wideParams, length: MemoryLayout<WideBlurParams>.stride, index: 0)
                }
                offscreen(commands, pipeline: blur, from: [quarter[1], quarter[2]], to: [quarter[3], quarter[4]], area: area, blur: down)
                regions = true
            }

            if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
                var scale = letterbox(texture, in: view)
                let field = beauty.fieldTexture
                let chroma = beauty.faceChroma
                let layers: Float = beauty.layersOn ? 1 : 0
                var params = FinalParams(
                    smooth: SIMD4(BeautyEngine.smooth, BeautyEngine.keepDetail, BeautyEngine.keepBodyDetail, beauty.gamma),
                    flags: SIMD4(BeautyEngine.rosy, field == nil ? 0 : 1, regions ? 1 : 0, chroma == nil ? 0 : 1),
                    face: SIMD4(chroma?.x ?? 0, chroma?.y ?? 0, 0, beauty.eyeDistance),
                    size: SIMD4(1 / Float(texture.width), 1 / Float(texture.height),
                                1.075 * max(1, Float(texture.height) / 900), layers),
                    layersA: SIMD4(BeautyEngine.grade, BeautyEngine.sharpen, BeautyEngine.darkCircles, BeautyEngine.smileLines),
                    layersB: SIMD4(BeautyEngine.lips, BeautyEngine.blush, BeautyEngine.contour, BeautyEngine.eyeBright),
                    layersC: SIMD4(BeautyEngine.teeth, 0, 0, 0))
                encoder.setRenderPipelineState(finish)
                encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setFragmentTexture(coeffA, index: 1)
                encoder.setFragmentTexture(coeffB, index: 2)
                encoder.setFragmentTexture(masks, index: 3)
                encoder.setFragmentTexture(field ?? masks, index: 4)
                encoder.setFragmentTexture(regions ? beauty.regionA : masks, index: 5)
                encoder.setFragmentTexture(regions ? beauty.regionB : masks, index: 6)
                encoder.setFragmentTexture(regions ? quarter[0] : masks, index: 7)
                encoder.setFragmentTexture(regions ? quarter[3] : masks, index: 8)
                encoder.setFragmentTexture(regions ? quarter[4] : masks, index: 9)
                encoder.setFragmentBytes(&params, length: MemoryLayout<FinalParams>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                encoder.endEncoding()
                filtered = true
            }
        }

        if !filtered, let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
            if let texture {
                var scale = letterbox(texture, in: view)
                encoder.setRenderPipelineState(plain)
                encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            encoder.endEncoding()
        }
        commands.present(drawable)
        commands.commit()
    }

    /// How much of the view the video covers in each direction, keeping its shape.
    private func letterbox(_ texture: MTLTexture, in view: MTKView) -> SIMD2<Float> {
        let size = view.drawableSize
        let video = Float(texture.width) / Float(max(texture.height, 1))
        let screen = Float(size.width) / Float(max(size.height, 1))
        return video > screen ? SIMD2<Float>(1, screen / video) : SIMD2<Float>(video / screen, 1)
    }

    /// A rectangle given in 0...1 of the picture as pixels of `target`, widened by `pad`.
    private func scissor(_ rect: SIMD4<Float>, in target: MTLTexture, pad: Int) -> MTLScissorRect {
        let w = target.width, h = target.height
        let x0 = max(0, Int(rect.x * Float(w)) - pad), y0 = max(0, Int(rect.y * Float(h)) - pad)
        let x1 = min(w, Int((rect.z * Float(w)).rounded(.up)) + pad)
        let y1 = min(h, Int((rect.w * Float(h)).rounded(.up)) + pad)
        return MTLScissorRect(x: min(x0, w - 1), y: min(y0, h - 1), width: max(1, x1 - x0), height: max(1, y1 - y0))
    }

    /// The quarter-size textures of the finishing layers, remade when the video's size changes.
    private func prepareQuarter(for texture: MTLTexture) -> Bool {
        let width = max(1, texture.width / 4), height = max(1, texture.height / 4)
        if quarter.count == 5, quarter[0].width == width, quarter[0].height == height { return true }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        quarter = (0..<5).compactMap { _ in device.makeTexture(descriptor: descriptor) }
        return quarter.count == 5
    }

    /// The half-size work textures, remade when the video's size changes.
    private func prepareWork(for texture: MTLTexture) -> Bool {
        let width = max(1, texture.width / 2), height = max(1, texture.height / 2)
        if work.count == 4, work[0].width == width, work[0].height == height { return true }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        work = (0..<4).compactMap { _ in device.makeTexture(descriptor: descriptor) }
        return work.count == 4
    }

    private func offscreen(_ commands: MTLCommandBuffer, pipeline: MTLRenderPipelineState,
                           from sources: [MTLTexture], to targets: [MTLTexture], area: MTLScissorRect,
                           blur: BlurParams? = nil, configure: ((MTLRenderCommandEncoder) -> Void)? = nil) {
        let pass = MTLRenderPassDescriptor()
        for (i, target) in targets.enumerated() {
            pass.colorAttachments[i].texture = target
            pass.colorAttachments[i].loadAction = .dontCare   // outside `area` nothing is read later
            pass.colorAttachments[i].storeAction = .store
        }
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        var whole = SIMD2<Float>(1, 1)
        encoder.setRenderPipelineState(pipeline)
        encoder.setScissorRect(area)
        encoder.setVertexBytes(&whole, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        for (i, source) in sources.enumerated() { encoder.setFragmentTexture(source, index: i) }
        if var blur {
            encoder.setFragmentBytes(&blur, length: MemoryLayout<BlurParams>.stride, index: 0)
        }
        configure?(encoder)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }
}

struct MetalVideoView: UIViewRepresentable {
    let source: () -> FrameSource?
    let beauty: BeautyEngine?
    let onFrame: (String?) -> Void

    func makeCoordinator() -> VideoRenderer? { VideoRenderer(source: source, beauty: beauty, onFrame: onFrame) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator?.device)
        view.delegate = context.coordinator
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = 60
        view.isOpaque = true
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {}
}

/// Apple's own video layer, for comparison with the Metal path (Settings → Metal video renderer).
struct LayerVideoView: UIViewRepresentable {
    let player: AVPlayer

    final class Host: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: Host, context: Context) {}
}
