import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
import Foundation

/// The app's own playback engine, for files Apple's player can't open (Matroska and others) so
/// they play as they are, without the server transcoding them.
///
///   file over http(s) -- FFmpeg (demux.c) --> video packets -- VideoToolbox --> BGRA frames --> Metal
///                                         \-> audio, decoded by FFmpeg to PCM --> audio renderer
///
/// The audio renderer's synchronizer is the clock: frames are shown when their time comes on it.
/// One thread reads and decodes; the renderer pulls frames on the main thread; `lock` guards the
/// state they share.
final class DirectEngine: FrameSource, @unchecked Sendable {
    struct State {
        var time = 0.0
        var duration = 0.0
        var playing = false
        var waiting = true
        var ended = false
        var failure: String?
        var detail = ""
    }

    private let lock = NSLock()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let audioFormat: CMAudioFormatDescription?

    // shared, under `lock`
    // decoded, sorted by time; `announced` = already handed out early by `upcomingFrames`
    private var frames: [(pts: Double, buffer: CVPixelBuffer, announced: Bool)] = []
    private var capacity = 8
    private var wantPlay = true
    private var buffering = true
    private var clockSet = false
    private var clockStart = 0.0            // the time the clock was last set to, and when (host time)
    private var clockStartHost = 0.0
    private var clockFixed = 0.0            // when a wrong clock was last put right (host time)
    private var finishedReading = false
    private var ended = false
    private var stopped = false
    private var seekTarget: Double?
    private var position = 0.0              // shown while the clock isn't set (opening, seeking)
    private var lastShown = -Double.infinity
    private var duration = 0.0
    private var failure: String?
    private var detail = ""
    private var demux: OpaquePointer?
    private var tracks: [SubtitleTrack] = []
    private var cues: [[SubtitleCue]] = []      // per subtitle track, sorted by start

    init(url: String, start: Double) {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        audioFormat = format
        position = start
        // the clock is set outright; waiting for the audio renderer left the old time running
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        let thread = Thread { [self] in run(url: url, start: start) }
        thread.name = "engine.reader"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    // MARK: Controls (any thread)

    var state: State {
        lock.lock()
        defer { lock.unlock() }
        var now = clockSet ? clock : position
        if clockSet, now < clockStart - 0.1 || now > clockStart + (CACurrentMediaTime() - clockStartHost) + 0.3 {
            now = lastShown.isFinite ? max(lastShown, clockStart) : clockStart     // not right yet: see nextFrame
        }
        if ended { now = duration > 0 ? duration : max(now, lastShown) }
        if duration > 0 { now = min(now, duration) }
        return State(time: max(0, now), duration: duration, playing: wantPlay && !buffering && !ended,
                     waiting: buffering && failure == nil && !ended, ended: ended, failure: failure, detail: detail)
    }

    func setPlaying(_ on: Bool) {
        lock.lock()
        defer { lock.unlock() }
        wantPlay = on
        if on && ended {
            requestSeek(0)
        } else if clockSet && !buffering {
            synchronizer.rate = on ? 1 : 0
        }
    }

    var wantsToPlay: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wantPlay
    }

    func seek(to seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        requestSeek(max(0, seconds))
    }

    /// Call with the lock held.
    private func requestSeek(_ seconds: Double) {
        seekTarget = seconds
        position = seconds
        buffering = true
        clockSet = false
        ended = false
        synchronizer.setRate(0, time: CMTime(seconds: seconds, preferredTimescale: 90_000))
    }

    func close() {
        lock.lock()
        stopped = true
        if let demux { sx_stop(demux) }
        frames.removeAll()
        lock.unlock()
        synchronizer.rate = 0
        audioRenderer.flush()
    }

    // MARK: Subtitles (any thread)

    /// The text subtitle tracks inside the file (known once it is open).
    var subtitleTracks: [SubtitleTrack] {
        lock.lock()
        defer { lock.unlock() }
        return tracks
    }

    /// What track `track` shows at `time`, or "".
    func subtitle(track: Int, at time: Double) -> String {
        lock.lock()
        defer { lock.unlock() }
        guard cues.indices.contains(track) else { return "" }
        return Subtitles.text(in: cues[track], at: time)
    }

    private func addSubtitle(_ packet: SXPacket, ass: [Bool]) {
        let track = Int(packet.track)
        guard let data = packet.data, packet.size > 0, ass.indices.contains(track) else { return }
        let raw = String(decoding: UnsafeBufferPointer(start: data, count: Int(packet.size)), as: UTF8.self)
        let text = Subtitles.clean(raw, ass: ass[track])
        guard !text.isEmpty, packet.pts.isFinite else { return }
        let cue = SubtitleCue(start: packet.pts, end: packet.pts + (packet.duration > 0 ? packet.duration : 4), text: text)
        lock.lock()
        defer { lock.unlock() }
        guard cues.indices.contains(track) else { return }
        var at = cues[track].count
        while at > 0, cues[track][at - 1].start > cue.start { at -= 1 }
        // read again after a seek: already there
        var same = at
        while same > 0, cues[track][same - 1].start == cue.start {
            if cues[track][same - 1].text == cue.text { return }
            same -= 1
        }
        cues[track].insert(cue, at: at)
    }

    // MARK: Frames (main thread)

    private var clock: Double { CMTimebaseGetTime(synchronizer.timebase).seconds }

    func nextFrame() -> CVPixelBuffer? { nextTimedFrame()?.buffer }

    func upcomingFrames(within seconds: Double) -> [(time: Double, buffer: CVPixelBuffer)] {
        lock.lock()
        defer { lock.unlock() }
        guard clockSet, !buffering, seekTarget == nil else { return [] }
        let now = clock
        guard now >= clockStart - 0.1, now <= clockStart + (CACurrentMediaTime() - clockStartHost) + 0.3 else { return [] }
        var out: [(time: Double, buffer: CVPixelBuffer)] = []
        for i in frames.indices where !frames[i].announced && frames[i].pts <= now + seconds {
            frames[i].announced = true
            out.append((time: frames[i].pts, buffer: frames[i].buffer))
        }
        return out
    }

    func nextTimedFrame() -> (time: Double, buffer: CVPixelBuffer)? {
        lock.lock()
        defer { lock.unlock() }
        guard clockSet else { return nil }
        var now = clock
        // The clock can't be before where it was set, nor further on than the time that has
        // passed since. If it is (the old time still running after a seek), frames would be
        // shown as fast as they decode: put it right and show nothing until it is.
        let host = CACurrentMediaTime()
        if now < clockStart - 0.1 || now > clockStart + (host - clockStartHost) + 0.3 {
            if host - clockFixed > 0.25 {
                clockFixed = host
                let at = lastShown.isFinite ? max(lastShown, clockStart) : clockStart
                clockStart = at
                clockStartHost = host
                synchronizer.setRate(wantPlay && !buffering ? 1 : 0, time: CMTime(seconds: at, preferredTimescale: 90_000))
            }
            now = clock
            if now < clockStart - 0.1 || now > clockStart + (host - clockStartHost) + 0.3 { return nil }
        }
        var picked: (time: Double, buffer: CVPixelBuffer)?
        while let first = frames.first, first.pts <= now + 0.005 {
            picked = (time: first.pts, buffer: first.buffer)
            lastShown = first.pts
            frames.removeFirst()
        }
        if frames.isEmpty, !buffering, !ended {
            if finishedReading {
                ended = true
                wantPlay = false
                synchronizer.rate = 0
            } else if wantPlay {
                // ran dry (slow network or decoder): stop the clock until there is a buffer again
                buffering = true
                synchronizer.rate = 0
            }
        }
        return picked
    }

    // MARK: Reading and decoding (the engine's thread)

    private func fail(_ message: String) {
        lock.lock()
        if failure == nil { failure = message }
        buffering = false
        synchronizer.rate = 0
        lock.unlock()
    }

    private static func text<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private func run(url: String, start: Double) {
        var message = [CChar](repeating: 0, count: 256)
        guard let d = sx_open(url, &message, 256) else {
            fail(String(cString: message))
            return
        }
        lock.lock()
        let gone = stopped
        if !gone { demux = d }
        lock.unlock()
        if gone {
            sx_close(d)
            return
        }
        defer {
            lock.lock()
            demux = nil
            lock.unlock()
            sx_close(d)
        }

        let info = sx_info(d).pointee
        let videoName = DirectEngine.text(info.video_name)
        let audioName = DirectEngine.text(info.audio_name)
        let hevc = info.video_codec == 2            // SX_VIDEO_HEVC
        guard info.video_codec == 1 || hevc else {  // SX_VIDEO_H264
            fail("The video is \(videoName.isEmpty ? "in a format" : videoName), which the phone's decoder doesn't take.")
            return
        }
        guard info.packaged != 0, let record = info.extradata, info.extradata_size > 0 else {
            fail("This file stores its video setup in a form the direct player doesn't read yet.")
            return
        }
        guard let decoder = VideoDecoder(
            hevc: hevc, width: Int(info.width), height: Int(info.height),
            record: Data(bytes: record, count: Int(info.extradata_size)), transfer: Int(info.transfer),
            tenBit: info.bit_depth > 8) else {
            fail("The phone's decoder refused this video (\(videoName) \(info.width)x\(info.height)).")
            return
        }
        let hasAudio = info.has_audio != 0 && audioFormat != nil
        if hasAudio { synchronizer.addRenderer(audioRenderer) }

        var parts = [DirectEngine.text(info.container).split(separator: ",").first.map(String.init) ?? "file"]
        var video = "\(videoName) \(info.width)x\(info.height)"
        if info.bit_depth > 8 { video += " \(info.bit_depth)-bit" }
        if info.transfer != 0 { video += info.transfer == 2 ? " HDR (HLG), tone-mapped" : " HDR (PQ), tone-mapped" }
        if info.fps > 0 { video += String(format: " %.2f fps", info.fps) }
        parts.append(video)
        parts.append(audioName.isEmpty ? "no audio" : (hasAudio ? audioName : "\(audioName) (can't be decoded: silent)"))
        parts.append(decoder.hardware ? "hardware decoder" : "software decoder")

        var found: [SubtitleTrack] = []
        var ass: [Bool] = []
        for index in 0..<Int(info.subtitle_tracks) {
            var one = SXSubtitle()
            guard sx_subtitle(d, Int32(index), &one) == 0 else { break }
            found.append(SubtitleTrack(index: index, language: DirectEngine.text(one.language),
                                       title: DirectEngine.text(one.title), codec: DirectEngine.text(one.codec)))
            ass.append(one.ass != 0)
        }

        lock.lock()
        tracks = found
        cues = Array(repeating: [], count: found.count)
        duration = info.duration
        capacity = Int(info.width) * Int(info.height) > 2_500_000 ? 8 : 18     // a 4K BGRA frame is 33 MB, a 1080p one 8
        detail = parts.joined(separator: " · ")
        lock.unlock()

        var dropBefore = 0.0
        if start > 1 {
            sx_seek(d, start)
            dropBefore = start
        }
        var pending: [CMSampleBuffer] = []      // video read ahead of decoding, so audio stays well ahead too
        var pendingBytes = 0
        var nextAudio: Double?
        var readEnd = false
        var badFrames = 0
        var packet = SXPacket()

        reading: while true {
            lock.lock()
            if stopped {
                lock.unlock()
                break
            }
            let target = seekTarget
            seekTarget = nil
            if target != nil {
                frames.removeAll()
                finishedReading = false
                lastShown = -Double.infinity
            }
            let room = frames.count < capacity
            lock.unlock()

            if let target {
                audioRenderer.flush()
                sx_seek(d, target)
                pending.removeAll()
                pendingBytes = 0
                nextAudio = nil
                readEnd = false
                dropBefore = target
                continue
            }

            if room, !pending.isEmpty {
                let sample = pending.removeFirst()
                pendingBytes -= CMSampleBufferGetTotalSampleSize(sample)
                let from = dropBefore
                let ok = decoder.decode(sample) { [self] pts, buffer in insert(pts, buffer, from: from) }
                badFrames = ok ? 0 : badFrames + 1
                if decoder.remade {
                    decoder.remade = false
                    lock.lock()
                    if seekTarget == nil { requestSeek(lastShown.isFinite ? lastShown : position) }
                    lock.unlock()
                    Thread.sleep(forTimeInterval: 0.2)      // still in the background: don't spin
                }
                if badFrames > 90 {
                    fail("The phone's decoder couldn't decode this video.")
                    break
                }
                startIfReady()
                continue
            }

            let audioHungry = !hasAudio || audioRenderer.isReadyForMoreMediaData
            if !readEnd, pending.count < 150, pendingBytes < 64 << 20, pending.isEmpty || audioHungry {
                switch sx_read(d, &packet) {
                case 1:     // SX_VIDEO
                    if let data = packet.data,
                       let sample = decoder.sample(data: data, size: Int(packet.size), pts: packet.pts,
                                                   dts: packet.dts, duration: packet.duration) {
                        pending.append(sample)
                        pendingBytes += Int(packet.size)
                    }
                case 2:     // SX_AUDIO
                    if hasAudio { enqueueAudio(packet, next: &nextAudio, from: dropBefore) }
                case 3:     // SX_SUBTITLE
                    addSubtitle(packet, ass: ass)
                case 0:     // SX_END
                    readEnd = true
                case -2:    // SX_STOPPED
                    break
                default:
                    fail("The connection to the server was lost.")
                    break reading
                }
                continue
            }

            if readEnd && pending.isEmpty {
                lock.lock()
                finishedReading = true
                lock.unlock()
            }
            startIfReady()
            Thread.sleep(forTimeInterval: 0.004)
        }
    }

    private func insert(_ pts: Double, _ buffer: CVPixelBuffer, from: Double) {
        guard pts.isFinite, pts >= from - 0.001 else { return }     // before the seek target: decoded only to get there
        lock.lock()
        defer { lock.unlock() }
        guard pts > lastShown else { return }                        // arrived after its turn
        var at = frames.count
        while at > 0, frames[at - 1].pts > pts { at -= 1 }
        frames.insert((pts, buffer, false), at: at)
    }

    /// Starts (or restarts) the clock once enough frames are waiting.
    private func startIfReady() {
        lock.lock()
        defer { lock.unlock() }
        guard buffering, failure == nil, seekTarget == nil else { return }
        if frames.count >= capacity || (finishedReading && !frames.isEmpty) {
            buffering = false
            if clockSet {
                synchronizer.rate = wantPlay ? 1 : 0
            } else {
                let first = frames[0].pts
                clockSet = true
                position = first
                clockStart = first
                clockStartHost = CACurrentMediaTime()
                synchronizer.setRate(wantPlay ? 1 : 0, time: CMTime(seconds: first, preferredTimescale: 90_000))
            }
        } else if finishedReading {
            buffering = false
            ended = true
            wantPlay = false
        }
    }

    private func enqueueAudio(_ packet: SXPacket, next: inout Double?, from: Double) {
        guard let data = packet.data, packet.frames > 0, let audioFormat else { return }
        let length = Double(packet.frames) / 48_000
        var pts = packet.pts
        // pieces follow each other exactly unless the file really jumps
        if let expected = next, !pts.isFinite || abs(pts - expected) < 0.08 { pts = expected }
        guard pts.isFinite else { return }
        next = pts + length
        guard pts + length > from else { return }
        if audioRenderer.status == .failed { audioRenderer.flush() }
        guard let block = VideoDecoder.block(data, Int(packet.size)) else { return }
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: audioFormat,
            sampleCount: CMItemCount(packet.frames),
            presentationTimeStamp: CMTime(value: CMTimeValue((pts * 48_000).rounded()), timescale: 48_000),
            packetDescriptions: nil, sampleBufferOut: &sample)
        if status == noErr, let sample { audioRenderer.enqueue(sample) }
    }
}
