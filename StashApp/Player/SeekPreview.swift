import CoreGraphics
import Foundation
import ImageIO
import Observation

/// The pictures Stash makes for seeking: one sheet of small thumbnails per scene, and a WebVTT
/// list saying which part of the sheet belongs to which stretch of the video. A scene without
/// them (not generated yet) simply has no preview.
@MainActor
@Observable
final class SeekPreview {
    struct Cue {
        var start: Double
        var end: Double
        var rect: CGRect
    }

    private var cues: [Cue] = []
    private var sheet: CGImage?
    @ObservationIgnored private var cached: (index: Int, image: CGImage)?

    func load(scene: StashScene, server: Server) async {
        guard let list = server.media(scene.paths.vtt), let picture = server.media(scene.paths.sprite) else { return }
        do {
            async let listData = URLSession.shared.data(from: list)
            async let pictureData = URLSession.shared.data(from: picture)
            let (text, textAnswer) = try await listData
            let (bytes, bytesAnswer) = try await pictureData
            guard (textAnswer as? HTTPURLResponse)?.statusCode == 200,
                  (bytesAnswer as? HTTPURLResponse)?.statusCode == 200,
                  let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
            let parsed = SeekPreview.parse(String(decoding: text, as: UTF8.self))
            guard !parsed.isEmpty else { return }
            sheet = image
            cues = parsed
        } catch {
            // no preview: seeking works without it
        }
    }

    /// The thumbnail for this moment of the video.
    func image(at time: Double) -> CGImage? {
        guard let sheet, !cues.isEmpty else { return nil }
        var lo = 0, hi = cues.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cues[mid].start <= time { lo = mid } else { hi = mid - 1 }
        }
        if let cached, cached.index == lo { return cached.image }
        guard let piece = sheet.cropping(to: cues[lo].rect) else { return nil }
        cached = (lo, piece)
        return piece
    }

    /// Cues look like "00:00:32.566 --> 00:01:05.133" followed by "name.jpg#xywh=160,0,160,84".
    nonisolated static func parse(_ text: String) -> [Cue] {
        func seconds(_ stamp: Substring) -> Double? {
            var total = 0.0
            for part in stamp.trimmingCharacters(in: .whitespaces).split(separator: ":") {
                guard let value = Double(part) else { return nil }
                total = total * 60 + value
            }
            return total
        }
        var cues: [Cue] = []
        var span: (Double, Double)?
        for line in text.split(whereSeparator: \.isNewline) {
            if let arrow = line.range(of: "-->") {
                let after = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ").first
                if let a = seconds(line[..<arrow.lowerBound]), let after, let b = seconds(after) {
                    span = (a, b)
                } else {
                    span = nil
                }
            } else if let span, let mark = line.range(of: "#xywh=") {
                let numbers = line[mark.upperBound...].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if numbers.count == 4, numbers[2] > 0, numbers[3] > 0 {
                    cues.append(Cue(start: span.0, end: span.1,
                                    rect: CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])))
                }
            }
        }
        return cues.sorted { $0.start < $1.start }
    }
}
