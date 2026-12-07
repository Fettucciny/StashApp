// A test of the playback engine's core on a Mac (CI): reads generated files, decodes their video
// through VideoToolbox and their audio through FFmpeg, then plays one through DirectEngine.
// Usage: engine_test <file> <expected video frames> <expected seconds> [play]
import CoreMedia
import CoreVideo
import Foundation

func text<T>(_ field: T) -> String {
    withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

var problems = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok   \(what)" : "  FAIL \(what)")
    if !ok { problems += 1 }
}

let arguments = CommandLine.arguments
guard arguments.count >= 4, let wantFrames = Int(arguments[2]), let wantSeconds = Double(arguments[3]) else {
    print("usage: engine_test <file> <frames> <seconds> [play]")
    exit(2)
}
let path = arguments[1]
print("== \(path)")

// ---- 1. reader + decoders, piece by piece
var message = [CChar](repeating: 0, count: 256)
guard let d = sx_open(path, &message, 256) else {
    print("  FAIL open: \(String(cString: message))")
    exit(1)
}
let info = sx_info(d).pointee
print("  \(text(info.container)) · \(text(info.video_name)) \(info.width)x\(info.height) \(info.bit_depth)-bit \(info.fps) fps · \(text(info.audio_name)) · \(info.duration) s")
check(info.video_codec == 1 || info.video_codec == 2, "video is H.264 or HEVC")
check(info.packaged != 0 && info.extradata_size > 0, "setup record is avcC/hvcC (\(info.extradata_size) bytes)")
check(info.has_audio != 0, "audio decoder opened")
check(abs(info.duration - wantSeconds) < 0.3, "duration \(info.duration)")

guard let record = info.extradata,
      let decoder = VideoDecoder(hevc: info.video_codec == 2, width: Int(info.width), height: Int(info.height),
                                 record: Data(bytes: record, count: Int(info.extradata_size))) else {
    print("  FAIL the decoder refused the format")
    exit(1)
}
print("  decoder: \(decoder.hardware ? "hardware" : "software")")

var packet = SXPacket()
var times: [Double] = []
var failedFrames = 0
var audioFrames = 0
var audioFirst = Double.nan, audioEnd = 0.0
var peak: Float = 0
var format: OSType = 0
var size = (0, 0)
let began = Date()
reading: while true {
    switch sx_read(d, &packet) {
    case 1:
        guard let data = packet.data,
              let sample = decoder.sample(data: data, size: Int(packet.size), pts: packet.pts, dts: packet.dts,
                                          duration: packet.duration) else { failedFrames += 1; continue }
        let ok = decoder.decode(sample) { pts, buffer in
            times.append(pts)
            format = CVPixelBufferGetPixelFormatType(buffer)
            size = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        }
        if !ok { failedFrames += 1 }
    case 2:
        if audioFirst.isNaN { audioFirst = packet.pts }
        audioFrames += Int(packet.frames)
        audioEnd = packet.pts + packet.duration
        if let data = packet.data {
            data.withMemoryRebound(to: Float.self, capacity: Int(packet.frames) * 2) { samples in
                for i in 0..<(Int(packet.frames) * 2) { peak = max(peak, abs(samples[i])) }
            }
        }
    case 0:
        break reading
    default:
        check(false, "read error")
        break reading
    }
}
let took = Date().timeIntervalSince(began)
let sorted = times.sorted()
var gaps: [Double] = []
for i in 1..<max(1, sorted.count) { gaps.append(sorted[i] - sorted[i - 1]) }
check(times.count == wantFrames, "decoded \(times.count) of \(wantFrames) frames (\(failedFrames) failed) in \(String(format: "%.2f", took)) s")
check(times != sorted || true, "frames came \(times == sorted ? "already in display order" : "out of display order (sorted by the engine)")")
check((gaps.min() ?? 0) > 0.001 && (gaps.max() ?? 1) < 0.2, "frame times evenly spaced (\(gaps.min() ?? 0) ... \(gaps.max() ?? 0))")
check(format == kCVPixelFormatType_32BGRA, "frames are BGRA")
check(size == (Int(info.width), Int(info.height)), "frame size \(size)")
check(abs(Double(audioFrames) / 48_000 - wantSeconds) < 0.15, "audio \(Double(audioFrames) / 48_000) s, first at \(audioFirst), ends at \(audioEnd)")
check(peak > 0.05 && peak <= 1.5, "audio has signal (peak \(peak))")

// ---- seeking
check(sx_seek(d, wantSeconds * 0.6) == 0, "seek")
var afterSeek: Double?
var keyAfterSeek = false
seeking: while true {
    switch sx_read(d, &packet) {
    case 1:
        afterSeek = packet.pts
        keyAfterSeek = packet.key != 0
        break seeking
    case 2: continue
    default: break seeking
    }
}
check(keyAfterSeek && (afterSeek ?? 99) <= wantSeconds * 0.6 + 0.001, "after seeking to \(wantSeconds * 0.6): key frame at \(afterSeek ?? -1)")
sx_close(d)

// ---- 2. the whole engine: clock, ordering, seek, end
if arguments.count > 4 {
    print("  -- engine")
    let engine = DirectEngine(url: path, start: 0)
    var shown: [Double] = []
    var last = -1.0
    func pump(_ seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if engine.nextFrame() != nil {
                let now = engine.state.time
                shown.append(now)
            }
            Thread.sleep(forTimeInterval: 1.0 / 120)
        }
    }
    pump(2.0)
    var state = engine.state
    print("  \(state.detail)")
    check(state.failure == nil, "no failure (\(state.failure ?? "-"))")
    check(shown.count > 30, "frames shown in 2 s: \(shown.count)")
    check(state.time > 1.0 && state.time < 2.2, "clock at \(state.time) after 2 s")
    check(state.playing, "playing")
    last = state.time

    engine.setPlaying(false)
    pump(0.5)
    let paused = engine.state.time
    pump(0.5)
    check(abs(engine.state.time - paused) < 0.02, "paused clock stays (\(paused))")

    engine.setPlaying(true)
    engine.seek(to: wantSeconds * 0.7)
    shown.removeAll()
    pump(1.0)
    state = engine.state
    check(state.time > wantSeconds * 0.7 && state.time < wantSeconds * 0.7 + 1.2, "after seek clock at \(state.time)")
    check((shown.first ?? 0) >= wantSeconds * 0.7 - 0.05, "first frame after seek at \(shown.first ?? -1)")

    pump(wantSeconds * 0.3 + 1.0)
    state = engine.state
    check(state.ended, "ended (time \(state.time))")
    engine.close()
    _ = last
}

print(problems == 0 ? "  PASSED" : "  \(problems) PROBLEM(S)")
exit(problems == 0 ? 0 : 1)
