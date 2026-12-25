import AVFoundation
import Observation
import UIKit

/// One way to play a scene: the original file through Apple's player, the original file through
/// the app's own engine ("Direct"), or one of Stash's live HLS transcodes.
struct StreamOption: Identifiable, Hashable {
    let id: String
    let label: String
    let url: URL
    var engine = false
}

/// A subtitle choice: a text track inside the file (the app's engine reads those) or a subtitle
/// file Stash has for the scene.
struct SubtitleOption: Identifiable, Hashable {
    let id: String
    let label: String
    var track: Int?
    var url: URL?
}

@MainActor
@Observable
final class PlayerModel {
    let scene: StashScene
    let options: [StreamOption]
    let player = AVPlayer()
    /// Decoded frames of Apple's player for the Metal renderer (BGRA, Metal-compatible).
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ])

    /// The on-phone beauty filter for this video.
    let beauty = BeautyEngine()

    var current: StreamOption?
    var time = 0.0
    var duration: Double
    var playing = false {
        // only Apple's player keeps the screen on by itself
        didSet { if playing != oldValue { UIApplication.shared.isIdleTimerDisabled = playing } }
    }
    var waiting = true
    var failure: String?
    /// True once the Metal renderer has received a frame of the current stream. Until then the
    /// player shows Apple's own video layer, so a stream Metal gets no frames from still plays.
    var metalFrames = false
    /// Why the Metal renderer can't show the frames it gets, when that happens.
    var renderNote = ""
    /// What the app's engine found in the file (container, codecs, decoder), or why it gave up.
    var engineNote = ""

    /// Subtitles on offer for the current stream, the chosen one and the text to show now.
    var subtitleOptions: [SubtitleOption] = []
    var subtitle: SubtitleOption?
    var subtitleText = ""

    /// Where the Metal renderer takes its frames from right now.
    @ObservationIgnored private(set) var frameSource: FrameSource?

    @ObservationIgnored private let server: Server
    @ObservationIgnored private let itemFrames: PlayerItemFrames
    @ObservationIgnored private var engine: DirectEngine?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var ready: NSKeyValueObservation?
    @ObservationIgnored private var played = 0.0          // seconds actually played since the last save
    @ObservationIgnored private var sinceSave = 0.0
    @ObservationIgnored private var totalPlayed = 0.0
    @ObservationIgnored private var counted = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private let captionOptions: [SubtitleOption]
    @ObservationIgnored private var captionCues: [SubtitleCue] = []
    @ObservationIgnored private var captionLoad: Task<Void, Never>?
    @ObservationIgnored private var embeddedTracks = 0
    @ObservationIgnored private var check: Task<Void, Never>?
    @ObservationIgnored private var blind = 0.0           // seconds played with no picture drawn

    private static let tick = 0.1
    private static let subtitlesKey = "player.subtitles"

    /// `direct`: offer the app's own engine (it draws through Metal only).
    init(scene: StashScene, server: Server, direct: Bool) {
        self.scene = scene
        self.server = server
        self.duration = scene.duration
        self.options = PlayerModel.streams(for: scene, server: server, direct: direct)
        self.itemFrames = PlayerItemFrames(output: output)
        self.captionOptions = PlayerModel.captions(for: scene, server: server)
        self.subtitleOptions = captionOptions

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        timer = Timer.scheduledTimer(withTimeInterval: PlayerModel.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }

        // Apple's player pauses by itself for these, the app's engine doesn't
        let session = AVAudioSession.sharedInstance()
        observers = [
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
                let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                MainActor.assumeIsolated { self?.pause() }
            },
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { self?.pause() }
            },
        ]

        if let first = options.first {
            let resume = scene.resumeTime ?? 0
            let start = resume > 5 && (duration <= 0 || resume < duration - 15) ? resume : 0
            load(first, at: start)
        } else {
            failure = "Stash offered no stream this app can play."
            waiting = false
        }
    }

    /// In order of preference:
    /// - "Original": the file as it is through Apple's player (MP4/MOV with H.264 or HEVC);
    ///   Stash calls a Matroska file "video/mp4" too, so the file's own format decides;
    /// - "Direct": the file as it is through the app's engine (any container, H.264 or HEVC),
    ///   so Matroska files play without the server transcoding them;
    /// - Stash's HLS transcodes, for everything else and as the fallback.
    static func streams(for scene: StashScene, server: Server, direct: Bool) -> [StreamOption] {
        let codec = (scene.files.first?.videoCodec ?? "").lowercased()
        let playableCodec = ["h264", "hevc", "h265"].contains(codec)
        let format = (scene.files.first?.format ?? "").lowercased()
        let appleFile = format.isEmpty || ["mp4", "mov", "m4v", "quicktime"].contains { format.contains($0) }
        var original: [StreamOption] = []
        var engine: [StreamOption] = []
        var hls: [StreamOption] = []
        for stream in scene.sceneStreams {
            guard let url = server.media(stream.url) else { continue }
            let mime = (stream.mimeType ?? "").lowercased()
            if mime == "application/vnd.apple.mpegurl" {
                hls.append(StreamOption(id: stream.url, label: stream.label ?? "HLS", url: url))
            } else if url.path.hasSuffix("/stream"), playableCodec {
                if appleFile, ["video/mp4", "video/quicktime", "video/x-m4v"].contains(mime) {
                    original.append(StreamOption(id: stream.url, label: "Original", url: url))
                }
                if direct, engine.isEmpty {
                    engine.append(StreamOption(id: "direct:" + stream.url, label: "Direct", url: url, engine: true))
                }
            }
        }
        return original + engine + hls
    }

    /// The subtitle files Stash has for the scene (SRT / WebVTT next to the video).
    static func captions(for scene: StashScene, server: Server) -> [SubtitleOption] {
        guard let base = scene.paths.caption, !base.isEmpty else { return [] }
        var made: [SubtitleOption] = []
        for caption in scene.captions ?? [] {
            guard var parts = URLComponents(string: base) else { continue }
            parts.queryItems = (parts.queryItems ?? []) + [
                URLQueryItem(name: "lang", value: caption.languageCode),
                URLQueryItem(name: "type", value: caption.captionType),
            ]
            guard let url = server.media(parts.string) else { continue }
            let name = PlayerModel.language(caption.languageCode)
            made.append(SubtitleOption(id: "caption:\(caption.languageCode):\(caption.captionType)",
                                       label: "\(name) (\(caption.captionType))", url: url))
        }
        return made
    }

    static func language(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == "00" || trimmed == "und" { return "Subtitles" }
        return Locale.current.localizedString(forLanguageCode: trimmed) ?? trimmed
    }

    /// nil turns subtitles off. The choice of on or off is remembered for the next video.
    func chooseSubtitle(_ option: SubtitleOption?) {
        UserDefaults.standard.set(option != nil, forKey: PlayerModel.subtitlesKey)
        apply(option)
    }

    private func apply(_ option: SubtitleOption?) {
        subtitle = option
        subtitleText = ""
        captionCues = []
        captionLoad?.cancel()
        captionLoad = nil
        guard let option, let url = option.url else { return }
        let id = option.id
        captionLoad = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            let cues = Subtitles.parse(data)
            guard let self, !Task.isCancelled, self.subtitle?.id == id else { return }
            self.captionCues = cues
        }
    }

    /// The file's own subtitle tracks appear once the engine has opened it.
    private func refreshSubtitleOptions(_ tracks: [SubtitleTrack]) {
        embeddedTracks = tracks.count
        let embedded = tracks.map { track -> SubtitleOption in
            var label = PlayerModel.language(track.language)
            if !track.title.isEmpty { label += " · \(track.title)" }
            return SubtitleOption(id: "track:\(track.index)", label: "\(label) (in the file)", track: track.index)
        }
        subtitleOptions = embedded + captionOptions
        if let chosen = subtitle, !subtitleOptions.contains(chosen) { apply(nil) }
        // subtitles were on last time: turn the first one on
        if subtitle == nil, UserDefaults.standard.bool(forKey: PlayerModel.subtitlesKey), let first = subtitleOptions.first {
            apply(first)
        }
    }

    func load(_ option: StreamOption, at start: Double) {
        engine?.close()
        engine = nil
        refreshSubtitleOptions([])
        ready = nil
        check?.cancel()
        check = nil
        blind = 0
        if let old = player.currentItem, old.outputs.contains(output) { old.remove(output) }
        metalFrames = false
        renderNote = ""
        current = option
        failure = nil
        beauty.reset()
        waiting = true
        time = start

        if option.engine {
            player.replaceCurrentItem(with: nil)
            let made = DirectEngine(url: option.url.absoluteString, start: start)
            engine = made
            frameSource = made
            return
        }

        frameSource = itemFrames
        var settings: [String: Any] = [:]
        if !server.apiKey.isEmpty {
            settings["AVURLAssetHTTPHeaderFieldsKey"] = ["ApiKey": server.apiKey]
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: option.url, options: settings))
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
        if option.label == "Original" { checkPicture(of: item, option: option) }
        if start > 0 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.play()
    }

    /// Apple's player plays some files with sound and no picture, without reporting a failure:
    /// HEVC in an MP4 marked "hev1" is the common one. Looks at the file's video track and moves
    /// to the next stream when the phone's player won't show it.
    private func checkPicture(of item: AVPlayerItem, option: StreamOption) {
        let asset = item.asset
        check = Task { [weak self] in
            guard let tracks = try? await asset.loadTracks(withMediaType: .video) else { return }
            var reason: String?
            if tracks.isEmpty {
                reason = "Apple's player found no video in this file"
            }
            for track in tracks {
                let formats = (try? await track.load(.formatDescriptions)) ?? []
                let decodable = (try? await track.load(.isDecodable)) ?? true
                let playable = (try? await track.load(.isPlayable)) ?? true
                let kinds = formats.map { HDRConverter.letters($0.mediaSubType.rawValue) }
                if kinds.contains("hev1") || kinds.contains("dvhe") || !decodable || !playable {
                    reason = "Apple's player doesn't show this file's video (\(kinds.joined(separator: ", ")))"
                }
            }
            guard let self, let reason, !Task.isCancelled, self.current == option, !self.closed else { return }
            if self.fallBack() { self.engineNote = "Original: " + reason }
        }
    }

    /// Called every tick: counts the time a stream plays with nothing drawn by the Metal renderer.
    /// The original file with no picture after a few seconds goes to the next stream (the app's
    /// engine, then Stash's transcodes); so does the engine when its frames can't be drawn.
    private func watchPicture() {
        guard let current, playing, !metalFrames, frameSource != nil else {
            if metalFrames { blind = 0 }
            return
        }
        blind += PlayerModel.tick
        let limit = current.engine ? 4.0 : 3.0
        guard blind >= limit, current.engine || current.label == "Original",
              options.contains(where: { $0.engine }) else { return }
        let why = current.engine
            ? "Direct: frames were decoded but none could be drawn" + (renderNote.isEmpty ? "" : " (\(renderNote))")
            : "Original: sound but no picture from Apple's player"
        if fallBack() { engineNote = why }
    }

    func switchTo(_ option: StreamOption) {
        guard option != current else { return }
        load(option, at: time)
    }

    /// The current stream failed: try the next one down the list. False when there is none.
    private func fallBack() -> Bool {
        guard let current, let at = options.firstIndex(of: current), at + 1 < options.count else { return false }
        load(options[at + 1], at: time)
        return true
    }

    func togglePlay() {
        try? AVAudioSession.sharedInstance().setActive(true)     // a phone call switches it off
        if let engine {
            engine.setPlaying(!engine.wantsToPlay)
        } else if player.timeControlStatus == .paused {
            player.play()
        } else {
            player.pause()
        }
    }

    func pause() {
        if let engine { engine.setPlaying(false) } else { player.pause() }
    }

    func seek(to seconds: Double) {
        let target = max(0, duration > 0 ? min(seconds, duration - 1) : seconds)
        time = target
        if let engine {
            engine.seek(to: target)
        } else {
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        }
    }

    func skip(_ seconds: Double) { seek(to: time + seconds) }

    private func update() {
        guard !closed else { return }
        if let engine {
            let state = engine.state
            if let problem = state.failure {
                let note = "Direct: " + problem
                if fallBack() {
                    engineNote = note
                } else if failure == nil {
                    engineNote = note
                    failure = problem
                    waiting = false
                    playing = false
                }
                return
            }
            time = state.time
            if state.duration > 0 { duration = state.duration }
            playing = state.playing
            waiting = state.waiting
            if engineNote != state.detail { engineNote = state.detail }
            let tracks = engine.subtitleTracks
            if tracks.count != embeddedTracks { refreshSubtitleOptions(tracks) }
        } else {
            let now = player.currentTime().seconds
            // before the item is ready this can read 0, which would lose the place on a fall back
            if now.isFinite, player.currentItem?.status == .readyToPlay { time = now }
            playing = player.timeControlStatus == .playing
            waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            if let item = player.currentItem {
                let length = item.duration.seconds
                if length.isFinite, length > 0 { duration = length }
                if item.status == .failed, failure == nil {
                    // e.g. an original file iOS refuses after all (HEVC tagged hev1): next stream
                    let problem = item.error?.localizedDescription ?? "This stream can't be played."
                    if fallBack() { return }
                    failure = problem
                    waiting = false
                }
            }
        }
        var showing = ""
        if let subtitle {
            if let track = subtitle.track {
                showing = engine?.subtitle(track: track, at: time) ?? ""
            } else {
                showing = Subtitles.text(in: captionCues, at: time)
            }
        }
        if showing != subtitleText { subtitleText = showing }
        watchPicture()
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
        Task {
            do {
                try await api.saveActivity(id: id, resumeTime: at, played: seconds)
            } catch {
                played += seconds       // goes with the next save
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        playing = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        beauty.setEnabled(false)
        player.pause()
        engine?.close()
        engine = nil
        frameSource = nil
        save()
        timer?.invalidate()
        timer = nil
        ready = nil
        check?.cancel()
        captionLoad?.cancel()
        if let item = player.currentItem, item.outputs.contains(output) { item.remove(output) }
        player.replaceCurrentItem(with: nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
