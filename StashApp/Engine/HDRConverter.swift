import CoreVideo
import Foundation
import Metal

/// Turns a frame as the decoder stores it (two planes of YCbCr, 8 or 10 bit) into an ordinary
/// BGRA frame with the `hdr_to_sdr` pass in EngineShaders.metal: a plain colour conversion for
/// ordinary video, plus tone mapping for HDR (PQ, HLG). The result is a pixel buffer of its own,
/// so it can be drawn as a texture and also read by anything else that works on ordinary frames.
final class HDRConverter {
    struct Output {
        let buffer: CVPixelBuffer       // ordinary BGRA; complete once `commands` has finished
        let holder: CVMetalTexture      // keep while `texture` is in use
        let texture: MTLTexture
    }

    private struct Params {
        var mode: Int32
        var fullRange: Int32
        var bits: Int32
        var matrix: Int32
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

    /// True for the two-plane YCbCr frames this class converts (anything else must already be BGRA).
    static func handles(_ buffer: CVPixelBuffer) -> Bool {
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return true
        default:
            return false
        }
    }

    /// A pixel format as its four letters ("BGRA", "x420", ...), for messages.
    static func name(of buffer: CVPixelBuffer) -> String { letters(CVPixelBufferGetPixelFormatType(buffer)) }

    static func letters(_ code: UInt32) -> String {
        let letters = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return letters.allSatisfy { $0 >= 32 && $0 < 127 } ? String(decoding: letters, as: UTF8.self) : "\(code)"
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
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let deep = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard let luma = plane(0, deep ? .r16Unorm : .r8Unorm),
              let chroma = plane(1, deep ? .rg16Unorm : .rg8Unorm) else { return nil }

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

        // what the frame says about itself (the decoder passes on what the file declares)
        let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
        let mode: Int32 = transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) ? 1
            : transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) ? 2 : 0
        let flavour = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        var matrix: Int32 = 0
        if mode != 0 || flavour == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
            matrix = 2
        } else if flavour == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
            matrix = 1
        } else if flavour == nil, height < 720 {
            matrix = 1          // undeclared standard-definition video is BT.601
        }
        let full = format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var params = Params(mode: mode, fullRange: full ? 1 : 0, bits: deep ? 10 : 8, matrix: matrix,
                            peak: 1000, white: 203)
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
