import CoreVideo
import Foundation
import Metal

/// Turns an HDR frame (10-bit YCbCr from `VideoDecoder`) into an ordinary BGRA frame with the
/// `hdr_to_sdr` pass in EngineShaders.metal. The result is a pixel buffer of its own, so it can be
/// drawn as a texture and also read by anything else that works on ordinary frames.
final class HDRConverter {
    struct Output {
        let buffer: CVPixelBuffer       // ordinary BGRA; complete once `commands` has finished
        let holder: CVMetalTexture      // keep while `texture` is in use
        let texture: MTLTexture
    }

    private struct Params {
        var mode: Int32
        var fullRange: Int32
        var peak: Float
        var white: Float
    }

    /// Things the GPU still reads from after this call returns.
    private final class Keep: @unchecked Sendable {
        let items: [Any]
        init(_ items: [Any]) { self.items = items }
    }

    private let pipeline: MTLRenderPipelineState
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)

    init?(device: MTLDevice, library: MTLLibrary) {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "engine_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "hdr_to_sdr")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard descriptor.vertexFunction != nil, descriptor.fragmentFunction != nil,
              let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.pipeline = pipeline
    }

    /// True for the 10-bit two-plane frames the decoder produces for HDR video.
    static func isHDR(_ buffer: CVPixelBuffer) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        return format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    }

    /// Adds the conversion to `commands` and returns where the ordinary frame will be.
    func convert(_ buffer: CVPixelBuffer, cache: CVMetalTextureCache, commands: MTLCommandBuffer) -> Output? {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard CVPixelBufferGetPlaneCount(buffer) == 2, width > 0, height > 0 else { return nil }

        func plane(_ index: Int, _ format: MTLPixelFormat) -> (CVMetalTexture, MTLTexture)? {
            var made: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, buffer, nil, format,
                CVPixelBufferGetWidthOfPlane(buffer, index), CVPixelBufferGetHeightOfPlane(buffer, index), index, &made)
            guard let made, let texture = CVMetalTextureGetTexture(made) else { return nil }
            return (made, texture)
        }
        guard let luma = plane(0, .r16Unorm), let chroma = plane(1, .rg16Unorm) else { return nil }

        if pool == nil || poolSize != (width, height) {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var made: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &made)
            pool = made
            poolSize = (width, height)
        }
        guard let pool else { return nil }
        var target: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &target)
        guard let target else { return nil }
        var targetHolder: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, target, nil, .bgra8Unorm, width, height, 0, &targetHolder)
        guard let targetHolder, let targetTexture = CVMetalTextureGetTexture(targetHolder) else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTexture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }

        let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
        let hlg = transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
        let full = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        var params = Params(mode: hlg ? 2 : 1, fullRange: full ? 1 : 0, peak: 1000, white: 203)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(luma.1, index: 0)
        encoder.setFragmentTexture(chroma.1, index: 1)
        encoder.setFragmentBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        let keep = Keep([buffer, luma.0, chroma.0, targetHolder])
        commands.addCompletedHandler { _ in _ = keep }
        return Output(buffer: target, holder: targetHolder, texture: targetTexture)
    }
}
