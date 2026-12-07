import AVFoundation
import MetalKit
import SwiftUI

/// Pulls decoded frames from the player (`AVPlayerItemVideoOutput`) and draws them with Metal.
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
    private let output: AVPlayerItemVideoOutput
    private let beauty: BeautyEngine?
    private let onFrame: () -> Void
    private var cache: CVMetalTextureCache?
    private var frame: CVMetalTexture?      // keeps the pixel buffer alive while its texture is shown
    private var texture: MTLTexture?
    private var work: [MTLTexture] = []     // four half-size float textures: pair A (0, 1), pair B (2, 3)

    private struct BlurParams {
        var step: SIMD2<Float>
        var radius: Int32
        var unused: Int32 = 0
    }

    private struct FinalParams {
        var amount: Float
        var keep: Float
        var gamma: Float
        var rosy: Float
    }

    init?(output: AVPlayerItemVideoOutput, beauty: BeautyEngine?, onFrame: @escaping () -> Void) {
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
        self.output = output
        self.beauty = beauty
        self.onFrame = onFrame
        super.init()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        if output.hasNewPixelBuffer(forItemTime: time),
           let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil),
           let cache {
            var made: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, buffer, nil, .bgra8Unorm,
                CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &made)
            if let made, let fresh = CVMetalTextureGetTexture(made) {
                frame = made
                texture = fresh
                onFrame()
            }
            beauty?.submit(buffer, device: device)
        }

        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = queue.makeCommandBuffer() else { return }

        var filtered = false
        if let texture, let beauty, beauty.enabled, let masks = beauty.maskTexture,
           let prep, let blur, let coeff, let finish, prepareWork(for: texture) {
            // radius as in live.py: face height / 28 at full size; the guided filter works at half size
            let faceHeight = beauty.faceHeight > 0 ? beauty.faceHeight : Float(texture.height) * 0.25
            let radius = Int32(min(48, max(1, max(3, Int(faceHeight / 28)) / 2)))
            let across = BlurParams(step: SIMD2(1 / Float(work[0].width), 0), radius: radius)
            let down = BlurParams(step: SIMD2(0, 1 / Float(work[0].height)), radius: radius)
            var eps: Float = 0.008

            offscreen(commands, pipeline: prep, from: [texture], to: [work[0], work[1]])
            offscreen(commands, pipeline: blur, from: [work[0], work[1]], to: [work[2], work[3]], blur: across)
            offscreen(commands, pipeline: blur, from: [work[2], work[3]], to: [work[0], work[1]], blur: down)
            offscreen(commands, pipeline: coeff, from: [work[0], work[1]], to: [work[2], work[3]]) { encoder in
                encoder.setFragmentBytes(&eps, length: MemoryLayout<Float>.stride, index: 0)
            }
            offscreen(commands, pipeline: blur, from: [work[2], work[3]], to: [work[0], work[1]], blur: across)
            offscreen(commands, pipeline: blur, from: [work[0], work[1]], to: [work[2], work[3]], blur: down)

            if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
                var scale = letterbox(texture, in: view)
                var params = FinalParams(amount: BeautyEngine.smooth, keep: BeautyEngine.keepDetail,
                                         gamma: beauty.gamma, rosy: BeautyEngine.rosy)
                encoder.setRenderPipelineState(finish)
                encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setFragmentTexture(work[2], index: 1)
                encoder.setFragmentTexture(work[3], index: 2)
                encoder.setFragmentTexture(masks, index: 3)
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
                           from sources: [MTLTexture], to targets: [MTLTexture],
                           blur: BlurParams? = nil, configure: ((MTLRenderCommandEncoder) -> Void)? = nil) {
        let pass = MTLRenderPassDescriptor()
        for (i, target) in targets.enumerated() {
            pass.colorAttachments[i].texture = target
            pass.colorAttachments[i].loadAction = .dontCare
            pass.colorAttachments[i].storeAction = .store
        }
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        var whole = SIMD2<Float>(1, 1)
        encoder.setRenderPipelineState(pipeline)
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
    let output: AVPlayerItemVideoOutput
    let beauty: BeautyEngine?
    let onFrame: () -> Void

    func makeCoordinator() -> VideoRenderer? { VideoRenderer(output: output, beauty: beauty, onFrame: onFrame) }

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
