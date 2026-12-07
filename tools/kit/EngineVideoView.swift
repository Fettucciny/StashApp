// The smallest way to put the engine's picture on screen in another project: a SwiftUI view over
// an MTKView that draws each frame letterboxed, tone-mapping HDR frames on the way.
// Not part of StashApp (its own renderer, Player/MetalVideoView.swift, adds the beauty passes);
// CI type-checks this file against the engine so it stays in step.
//
//     let engine = DirectEngine(url: "https://server/video.mkv", start: 0)
//     EngineVideoView(source: { engine })
//
import MetalKit
import SwiftUI

@MainActor
final class EngineRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let hdr: HDRConverter?
    private let source: () -> FrameSource?
    private var cache: CVMetalTextureCache?
    private var holder: CVMetalTexture?     // keeps the frame alive while its texture is shown
    private var texture: MTLTexture?
    private var drawnSize = CGSize.zero

    init?(source: @escaping () -> FrameSource?) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "engine_fit_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "engine_frame")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.hdr = HDRConverter(device: device, library: library)
        self.source = source
        super.init()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        var fresh = false
        var started: MTLCommandBuffer?
        if let buffer = source()?.nextFrame(), let cache {
            if HDRConverter.handles(buffer) {
                if let hdr, let commands = queue.makeCommandBuffer() {
                    if let converted = hdr.convert(buffer, cache: cache, commands: commands) {
                        holder = converted.holder
                        texture = converted.texture
                        fresh = true
                    }
                    started = commands
                }
            } else {
                var made: CVMetalTexture?
                CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, buffer, nil, .bgra8Unorm,
                    CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &made)
                if let made, let found = CVMetalTextureGetTexture(made) {
                    holder = made
                    texture = found
                    fresh = true
                }
            }
        }
        // nothing new to show: leave the screen as it is
        if !fresh, view.drawableSize == drawnSize {
            started?.commit()
            return
        }
        drawnSize = view.drawableSize
        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = started ?? queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            started?.commit()
            return
        }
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

#if canImport(UIKit)
struct EngineVideoView: UIViewRepresentable {
    let source: () -> FrameSource?

    func makeCoordinator() -> EngineRenderer? { EngineRenderer(source: source) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator?.device)
        view.delegate = context.coordinator
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = 60
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {}
}
#endif
