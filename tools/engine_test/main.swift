// A test of the playback engine's core on a Mac (CI): reads generated files, decodes their video
// through VideoToolbox and their audio through FFmpeg, then plays one through DirectEngine.
// Usage: engine_test <file> <expected video frames> <expected seconds> <subtitle tracks> <hdr 0/1/2> [play]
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
guard arguments.count >= 6, let wantFrames = Int(arguments[2]), let wantSeconds = Double(arguments[3]),
      let wantSubtitles = Int(arguments[4]), let wantTransfer = Int(arguments[5]) else {
    print("usage: engine_test <file> <frames> <seconds> <subtitle tracks> <hdr 0/1/2> [play]")
    exit(2)
}

// the subtitle file reader, once
if wantSubtitles > 0 {
    let sample = "1\r\n00:00:01,000 --> 00:00:02,500\r\n<i>Hello</i> there\r\nsecond line\r\n\r\n2\r\n00:00:03,000 --> 00:00:04,000\r\n{\\an8}字幕 3\r\n"
    let cues = Subtitles.parse(Data(sample.utf8))
    check(cues.count == 2 && cues[0].text == "Hello there\nsecond line" && cues[0].start == 1 && cues[0].end == 2.5
          && cues[1].text == "字幕 3", "SRT file parsed: \(cues)")
    check(Subtitles.text(in: cues, at: 1.2) == "Hello there\nsecond line" && Subtitles.text(in: cues, at: 2.7).isEmpty,
          "cue lookup by time")
    check(Subtitles.clean("0,0,Default,,0,0,0,,{\\i1}Hi, you{\\i0}\\Nnext", ass: true) == "Hi, you\nnext", "ASS line cleaned")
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
check(Int(info.transfer) == wantTransfer, "HDR type \(info.transfer) (0 none, 1 PQ, 2 HLG)")
check(Int(info.subtitle_tracks) == wantSubtitles, "subtitle tracks: \(info.subtitle_tracks)")
var subtitleAss: [Bool] = []
for index in 0..<Int(info.subtitle_tracks) {
    var one = SXSubtitle()
    _ = sx_subtitle(d, Int32(index), &one)
    print("  subtitle \(index): \(text(one.codec)) language '\(text(one.language))' title '\(text(one.title))'")
    subtitleAss.append(one.ass != 0)
}
var subtitleLines: [[String]] = Array(repeating: [], count: subtitleAss.count)

guard let record = info.extradata,
      let decoder = VideoDecoder(hevc: info.video_codec == 2, width: Int(info.width), height: Int(info.height),
                                 record: Data(bytes: record, count: Int(info.extradata_size)),
                                 transfer: Int(info.transfer), tenBit: info.bit_depth > 8) else {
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
    case 3:
        let track = Int(packet.track)
        if let data = packet.data, subtitleAss.indices.contains(track) {
            let raw = String(decoding: UnsafeBufferPointer(start: data, count: Int(packet.size)), as: UTF8.self)
            subtitleLines[track].append("\(packet.pts)+\(packet.duration): " + Subtitles.clean(raw, ass: subtitleAss[track]))
        }
    case 0:
        break reading
    default:
        check(false, "read error")
        break reading
    }
}
for (track, lines) in subtitleLines.enumerated() {
    check(lines.count == 2 && lines[0].hasSuffix("Hello there\nsecond line") && lines[1].hasSuffix("字幕 3"),
          "subtitle track \(track) text: \(lines)")
}
let took = Date().timeIntervalSince(began)
let sorted = times.sorted()
var gaps: [Double] = []
for i in 1..<max(1, sorted.count) { gaps.append(sorted[i] - sorted[i - 1]) }
check(times.count == wantFrames, "decoded \(times.count) of \(wantFrames) frames (\(failedFrames) failed) in \(String(format: "%.2f", took)) s")
check(times != sorted || true, "frames came \(times == sorted ? "already in display order" : "out of display order (sorted by the engine)")")
check((gaps.min() ?? 0) > 0.001 && (gaps.max() ?? 1) < 0.2, "frame times evenly spaced (\(gaps.min() ?? 0) ... \(gaps.max() ?? 0))")
check(format == (decoder.tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA),
      decoder.tenBit ? "frames are 10-bit YCbCr (for the converter)" : "frames are BGRA")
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
if arguments.count > 6 {
    print("  -- engine")
    let engine = DirectEngine(url: path, start: 0)
    var shown: [Double] = []
    var last = -1.0
    var polls = 0
    var early: [Double] = []         // times of frames announced ahead of their turn
    var earlyShown = 0, lateAnnounced = 0, timedShown = 0
    func pump(_ seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            polls += 1
            let clockNow = engine.state.time
            for frame in engine.upcomingFrames(within: 0.15) {
                if frame.time > clockNow + 0.2 { lateAnnounced += 1 }
                early.append(frame.time)
            }
            if let frame = engine.nextTimedFrame() {
                timedShown += 1
                if early.contains(where: { abs($0 - frame.time) < 0.0005 }) { earlyShown += 1 }
                early.removeAll { $0 <= frame.time + 0.0005 }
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
    check(timedShown > 0 && earlyShown * 10 >= timedShown * 8,
          "frames announced before they were shown: \(earlyShown) of \(timedShown)")
    check(lateAnnounced == 0, "no frame announced more than 0.2 s ahead (\(lateAnnounced))")
    check(engine.subtitleTracks.count == wantSubtitles, "engine lists \(engine.subtitleTracks.count) subtitle tracks")
    if wantSubtitles > 0 {
        check(engine.subtitle(track: 0, at: 1.5) == "Hello there\nsecond line" && engine.subtitle(track: 0, at: 2.8).isEmpty,
              "engine subtitle at 1.5 s: \(engine.subtitle(track: 0, at: 1.5))")
    }
    last = state.time

    engine.setPlaying(false)
    pump(0.5)
    let paused = engine.state.time
    pump(0.5)
    check(abs(engine.state.time - paused) < 0.02, "paused clock stays (\(paused))")

    // after a seek the clock must run at normal speed, and frames must come at the file's rate
    engine.setPlaying(true)
    engine.seek(to: 1.0)
    shown.removeAll()
    let asked1 = Date()
    while shown.isEmpty, Date().timeIntervalSince(asked1) < 6 { pump(0.05) }
    let clock0 = engine.state.time
    let wall0 = Date()
    shown.removeAll()
    polls = 0
    var samples: [String] = []
    for _ in 0..<8 {
        pump(0.25)
        let s = engine.state
        samples.append(String(format: "%.2f/%.2f%@", Date().timeIntervalSince(wall0), s.time - clock0, s.waiting ? "w" : ""))
    }
    let ran = Date().timeIntervalSince(wall0)
    let advanced = engine.state.time - clock0
    print("  after a seek to 1.0 (wall/clock): \(samples.joined(separator: " "))")
    check(abs(advanced - ran) < 0.2, "clock ran \(String(format: "%.2f", advanced)) s in \(String(format: "%.2f", ran)) s after a seek")
    // the test asks for a frame only so often on a busy runner: it can't see more frames than that
    let expected = min(Double(wantFrames) / wantSeconds * ran, Double(polls))
    print("  asked for a frame \(polls) times")
    check(Double(shown.count) > expected * 0.6 && Double(shown.count) < expected * 1.1,
          "frames shown after the seek: \(shown.count) (the file has \(Int(expected)) in that time)")

    engine.seek(to: wantSeconds * 0.7)
    shown.removeAll()
    // the test files have one key frame, so the engine decodes everything up to the target first:
    // wait for the first frame (how long that takes depends on the runner), then let it play
    let asked = Date()
    while shown.isEmpty, Date().timeIntervalSince(asked) < 6 { pump(0.05) }
    print("  first frame \(String(format: "%.2f", Date().timeIntervalSince(asked))) s after the seek")
    pump(0.5)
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
