import AVFoundation
import MetalKit
import SwiftUI

/// Pulls decoded frames from the player (`AVPlayerItemVideoOutput`) and draws them with Metal.
/// Each frame arrives as a GPU texture without a copy (`CVMetalTextureCache`).
@MainActor
final class VideoRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let output: AVPlayerItemVideoOutput
    private var cache: CVMetalTextureCache?
    private var frame: CVMetalTexture?      // keeps the pixel buffer alive while its texture is shown
    private var texture: MTLTexture?

    init?(output: AVPlayerItemVideoOutput) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "video_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "video_fragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.output = output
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
            }
        }

        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let texture {
            let size = view.drawableSize
            let video = Float(texture.width) / Float(max(texture.height, 1))
            let screen = Float(size.width) / Float(max(size.height, 1))
            var scale = video > screen ? SIMD2<Float>(1, screen / video) : SIMD2<Float>(video / screen, 1)
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        commands.present(drawable)
        commands.commit()
    }
}

struct MetalVideoView: UIViewRepresentable {
    let output: AVPlayerItemVideoOutput

    func makeCoordinator() -> VideoRenderer? { VideoRenderer(output: output) }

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
