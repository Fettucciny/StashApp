import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Where the Metal renderer gets its frames: Apple's player or the app's own engine.
protocol FrameSource: AnyObject {
    /// A frame that is due now and hasn't been handed out yet, or nil.
    func nextFrame() -> CVPixelBuffer?
    /// The same with the frame's time in the video (seconds); the time is not a number when the source has none.
    func nextTimedFrame() -> (time: Double, buffer: CVPixelBuffer)?
    /// Frames that will be due within `seconds` and haven't been announced yet, earliest first.
    /// They stay with the source and still come from `nextTimedFrame` when their time is there:
    /// this only lets whoever draws them start working on them early.
    func upcomingFrames(within seconds: Double) -> [(time: Double, buffer: CVPixelBuffer)]
}

extension FrameSource {
    func nextTimedFrame() -> (time: Double, buffer: CVPixelBuffer)? {
        nextFrame().map { (time: Double.nan, buffer: $0) }
    }
    func upcomingFrames(within seconds: Double) -> [(time: Double, buffer: CVPixelBuffer)] { [] }
}

/// H.264 / HEVC through the device's own decoder (VideoToolbox), straight into buffers the Metal
/// renderer can use as textures: BGRA for 8-bit video, and for 10-bit video (HDR or not) the
/// decoder's own 10-bit YCbCr, which `HDRConverter` turns into BGRA (asking the decoder for BGRA
/// from a 10-bit source gave no usable frames on an iPhone). Frames come out in decoding order;
/// the engine sorts them.
final class VideoDecoder {
    let format: CMVideoFormatDescription
    /// 0: ordinary video, 1: HDR PQ, 2: HDR HLG.
    let transfer: Int
    let tenBit: Bool
    private var session: VTDecompressionSession?
    private(set) var hardware = false

    /// `record` is the file's avcC / hvcC setup record.
    init?(hevc: Bool, width: Int, height: Int, record: Data, transfer: Int = 0, tenBit: Bool = false) {
        self.transfer = transfer
        self.tenBit = tenBit || transfer != 0
        let atoms: [CFString: Any] = [(hevc ? "hvcC" : "avcC") as CFString: record as CFData]
        var extensions: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms]
        if transfer != 0 {
            // said outright, so every decoded frame carries it for the converter
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_TransferFunction] = transfer == 2
                ? kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
                : kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        }
        var made: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            width: Int32(width), height: Int32(height),
            extensions: extensions as CFDictionary, formatDescriptionOut: &made)
        guard status == noErr, let made else { return nil }
        format = made
        guard makeSession() else { return nil }
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    private func makeSession() -> Bool {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        let buffers: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: tenBit
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var made: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: buffers as CFDictionary, outputCallback: nil, decompressionSessionOut: &made)
        guard status == noErr, let made else { return false }
        session = made
        var value: CFBoolean?
        let status2 = withUnsafeMutablePointer(to: &value) { out in
            VTSessionCopyProperty(made, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: kCFAllocatorDefault, valueOut: UnsafeMutableRawPointer(out))
        }
        hardware = status2 == noErr && value.map { CFBooleanGetValue($0) } == true
        return true
    }

    /// Wraps one stored access unit (length-prefixed NAL units, as in MP4 and Matroska).
    func sample(data: UnsafePointer<UInt8>, size: Int, pts: Double, dts: Double, duration: Double) -> CMSampleBuffer? {
        guard let block = VideoDecoder.block(data, size) else { return nil }
        let scale: CMTimeScale = 90_000
        var timing = CMSampleTimingInfo(
            duration: duration > 0 ? CMTime(seconds: duration, preferredTimescale: scale) : .invalid,
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: scale),
            decodeTimeStamp: dts.isFinite ? CMTime(seconds: dts, preferredTimescale: scale) : .invalid)
        var sizes = [size]
        var made: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sizes, sampleBufferOut: &made)
        return status == noErr ? made : nil
    }

    /// A copy of `size` bytes in a block buffer of its own.
    static func block(_ data: UnsafeRawPointer, _ size: Int) -> CMBlockBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
            let block,
            CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) == kCMBlockBufferNoErr
        else { return nil }
        return block
    }

    /// Decodes one sample; `output` is called before this returns, with the frame's time. False on failure.
    func decode(_ sample: CMSampleBuffer, output: @escaping (Double, CVPixelBuffer) -> Void) -> Bool {
        for attempt in 0..<2 {
            guard let session else { return false }
            var info = VTDecodeInfoFlags()
            var frameStatus: OSStatus = noErr
            let status = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sample, flags: [], infoFlagsOut: &info
            ) { status, _, image, time, _ in
                frameStatus = status
                if status == noErr, let image { output(time.seconds, image) }
            }
            if status == noErr && frameStatus == noErr { return true }
            // the system takes the decoder away while the app is in the background: make a new one, once
            if attempt == 0, status == kVTInvalidSessionErr, makeSession() { continue }
            return false
        }
        return false
    }

    func flush() {
        if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
    }
}
