import AVFoundation
import Observation

/// One way to play a scene: the original file, or one of Stash's live HLS transcodes.
struct StreamOption: Identifiable, Hashable {
    let id: String
    let label: String
    let url: URL
}

@MainActor
@Observable
final class PlayerModel {
    let scene: StashScene
    let options: [StreamOption]
    let player = AVPlayer()
    /// Decoded frames for the Metal renderer (BGRA, Metal-compatible).
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ])

    /// The on-phone beauty filter for this video.
    let beauty = BeautyEngine()

    var current: StreamOption?
    var time = 0.0
    var duration: Double
    var playing = false
    var waiting = true
    var failure: String?
    /// True once the Metal renderer has received a frame of the current stream. Until then the
    /// player shows Apple's own video layer, so a stream Metal gets no frames from still plays.
    var metalFrames = false

    @ObservationIgnored private let server: Server
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var ready: NSKeyValueObservation?
    @ObservationIgnored private var played = 0.0          // seconds actually played since the last save
    @ObservationIgnored private var sinceSave = 0.0
    @ObservationIgnored private var totalPlayed = 0.0
    @ObservationIgnored private var counted = false
    @ObservationIgnored private var closed = false

    private static let tick = 0.25

    init(scene: StashScene, server: Server) {
        self.scene = scene
        self.server = server
        self.duration = scene.duration
        self.options = PlayerModel.streams(for: scene, server: server)

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: PlayerModel.tick, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }

        if let first = options.first {
            let resume = scene.resumeTime ?? 0
            let start = resume > 5 && (duration <= 0 || resume < duration - 15) ? resume : 0
            load(first, at: start)
        } else {
            failure = "Stash offered no stream this app can play."
            waiting = false
        }
    }

    /// The original file when iOS can play it as it is (MP4/MOV with H.264 or HEVC), then Stash's HLS
    /// streams. Everything else (MKV, WMV, …) plays through an HLS transcode on the server.
    static func streams(for scene: StashScene, server: Server) -> [StreamOption] {
        let codec = (scene.files.first?.videoCodec ?? "").lowercased()
        let playableCodec = ["h264", "hevc", "h265"].contains(codec)
        var direct: [StreamOption] = []
        var hls: [StreamOption] = []
        for stream in scene.sceneStreams {
            guard let url = server.media(stream.url) else { continue }
            let mime = (stream.mimeType ?? "").lowercased()
            if mime == "application/vnd.apple.mpegurl" {
                hls.append(StreamOption(id: stream.url, label: stream.label ?? "HLS", url: url))
            } else if url.path.hasSuffix("/stream"), playableCodec,
                      ["video/mp4", "video/quicktime", "video/x-m4v"].contains(mime) {
                direct.append(StreamOption(id: stream.url, label: "Original", url: url))
            }
        }
        return direct + hls
    }

    func load(_ option: StreamOption, at start: Double) {
        var settings: [String: Any] = [:]
        if !server.apiKey.isEmpty {
            settings["AVURLAssetHTTPHeaderFieldsKey"] = ["ApiKey": server.apiKey]
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: option.url, options: settings))
        if let old = player.currentItem, old.outputs.contains(output) { old.remove(output) }
        metalFrames = false
        // The frame output is attached once the item is ready: attached earlier, an HLS stream
        // can play with sound and never hand over a frame.
        let output = self.output
        ready = item.observe(\.status, options: [.initial, .new]) { item, _ in
            guard item.status == .readyToPlay else { return }
            DispatchQueue.main.async {
                if !item.outputs.contains(output) { item.add(output) }
            }
        }
        player.replaceCurrentItem(with: item)
        current = option
        failure = nil
        beauty.reset()
        waiting = true
        if start > 0 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            time = start
        }
        player.play()
    }

    func switchTo(_ option: StreamOption) {
        guard option != current else { return }
        load(option, at: time)
    }

    func togglePlay() {
        if player.timeControlStatus == .paused { player.play() } else { player.pause() }
    }

    func seek(to seconds: Double) {
        let target = max(0, duration > 0 ? min(seconds, duration - 1) : seconds)
        time = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    func skip(_ seconds: Double) { seek(to: time + seconds) }

    private func update() {
        guard !closed else { return }
        let now = player.currentTime().seconds
        if now.isFinite { time = now }
        playing = player.timeControlStatus == .playing
        waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if let item = player.currentItem {
            let length = item.duration.seconds
            if length.isFinite, length > 0 { duration = length }
            if item.status == .failed, failure == nil {
                // The original file can still be one iOS refuses (e.g. HEVC tagged hev1): fall back to HLS.
                if let now = current, now.label == "Original",
                   let next = options.first(where: { $0.label != "Original" }) {
                    load(next, at: time)
                    return
                }
                failure = item.error?.localizedDescription ?? "This stream can't be played."
                waiting = false
            }
        }
        if playing {
            played += PlayerModel.tick
            sinceSave += PlayerModel.tick
            totalPlayed += PlayerModel.tick
            if sinceSave >= 10 { save() }
            if !counted, totalPlayed >= 30 {
                counted = true
                let api = StashAPI(server: server), id = scene.id
                Task { try? await api.addPlay(id: id) }
            }
        }
    }

    private func save() {
        let api = StashAPI(server: server), id = scene.id, at = time, seconds = played
        played = 0
        sinceSave = 0
        guard at > 0 else { return }
        Task { try? await api.saveActivity(id: id, resumeTime: at, played: seconds) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        beauty.setEnabled(false)
        player.pause()
        save()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        ready = nil
        if let item = player.currentItem, item.outputs.contains(output) { item.remove(output) }
        player.replaceCurrentItem(with: nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
