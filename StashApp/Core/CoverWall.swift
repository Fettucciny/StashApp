import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The wall of scene covers the app opens on, as CortEX does: random covers from the library, kept
/// small on the phone so the wall is there the instant the app opens (nothing is fetched while it
/// shows). After each launch a few covers are swapped for fresh random ones, at most every few hours.
@MainActor
final class CoverWall {
    static let shared = CoverWall()
    /// Setting: show the wall when the app opens (on by default).
    static let key = "wall.enabled"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    /// Covers ready to draw (16:9, about 480 pixels wide).
    private(set) var images: [UIImage] = []

    private let folder: URL
    private let keep = 48            // covers kept on the phone
    private let swapEach = 16        // replaced per refresh
    private let refreshEvery: TimeInterval = 6 * 3600
    private var refreshing = false

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        folder = caches.appendingPathComponent("CoverWall", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        images = stored().compactMap { UIImage(contentsOfFile: $0.path) }.shuffled()
    }

    /// Stored covers, oldest first.
    private func stored() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return files.filter { $0.pathExtension == "jpg" }.sorted { date($0) < date($1) }
    }

    /// Fetches fresh random covers for the next launch. Cheap to call: does nothing if the last
    /// refresh was recent.
    func refresh(server: Server) async {
        let last = UserDefaults.standard.double(forKey: "wall.refreshed")
        let have = stored()
        guard !refreshing,
              have.count < keep / 2 || Date().timeIntervalSince1970 - last > refreshEvery else { return }
        refreshing = true
        defer { refreshing = false }

        let wanted = have.count < keep ? keep - have.count + swapEach : swapEach
        var query = SceneQuery()
        query.sort = .random
        guard let found = try? await StashAPI(server: server).scenes(query, page: 1, perPage: wanted * 2) else { return }
        let haveNames = Set(have.map(\.lastPathComponent))
        let picks = found.scenes.compactMap { scene -> (String, URL)? in
            let name = "\(scene.id).jpg"
            guard !haveNames.contains(name), let url = server.media(scene.paths.screenshot) else { return nil }
            return (name, url)
        }.prefix(wanted)

        let folder = self.folder
        var added = 0
        await withTaskGroup(of: Bool.self) { group in
            var pending = Array(picks)
            func next() {
                guard let (name, url) = pending.popLast() else { return }
                group.addTask { await CoverWall.fetch(url, to: folder.appendingPathComponent(name)) }
            }
            for _ in 0..<4 { next() }           // four at a time
            for await saved in group {
                if saved { added += 1 }
                next()
            }
        }
        // drop the oldest beyond what we keep
        let all = stored()
        for old in all.prefix(max(0, all.count - keep)) { try? FileManager.default.removeItem(at: old) }
        if added > 0 { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "wall.refreshed") }
        // what's on disk now is what the next launch shows; this launch keeps its wall
        if images.isEmpty {
            images = stored().compactMap { UIImage(contentsOfFile: $0.path) }.shuffled()
        }
    }

    /// Downloads one cover, shrinks it to a 16:9 crop and saves it as JPEG.
    nonisolated private static func fetch(_ url: URL, to file: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 640,
              ] as CFDictionary) else { return false }
        // centre crop to 16:9 (portrait videos too), then 480 wide
        let w = CGFloat(thumb.width), h = CGFloat(thumb.height)
        let crop: CGRect = w / h > 16.0 / 9.0
            ? CGRect(x: (w - h * 16 / 9) / 2, y: 0, width: h * 16 / 9, height: h)
            : CGRect(x: 0, y: (h - w * 9 / 16) / 2, width: w, height: w * 9 / 16)
        guard let cropped = thumb.cropping(to: crop.integral) else { return false }
        let size = CGSize(width: 480, height: 270)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.75) { _ in
            UIImage(cgImage: cropped).draw(in: CGRect(origin: .zero, size: size))
        }
        return (try? jpeg.write(to: file, options: .atomic)) != nil
    }
}

/// The wall itself: rows of covers drifting slowly upwards, endlessly.
struct CoverWallView: View {
    let images: [UIImage]
    /// Points per second.
    var speed: Double = 30

    @State private var start = Date()

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let cols = max(2, Int((size.width / 130).rounded()))
            let tileW = size.width / CGFloat(cols)
            let tileH = tileW * 9 / 16
            // enough rows to fill the screen twice, so the wrap never shows
            let rows = max(Int(ceil(size.height * 2 / tileH)), Int(ceil(Double(images.count) / Double(cols))))
            let total = CGFloat(rows) * tileH
            TimelineView(.animation) { timeline in
                let offset = CGFloat(timeline.date.timeIntervalSince(start) * speed)
                    .truncatingRemainder(dividingBy: total)
                Canvas { context, _ in
                    guard !images.isEmpty else { return }
                    for row in 0..<rows {
                        var y = CGFloat(row) * tileH - offset
                        if y < -tileH { y += total }
                        guard y < size.height else { continue }
                        for col in 0..<cols {
                            let image = images[(row * cols + col) % images.count]
                            let rect = CGRect(x: CGFloat(col) * tileW, y: y, width: tileW, height: tileH)
                            context.draw(Image(uiImage: image).resizable(), in: rect)
                        }
                    }
                }
            }
        }
        .background(Color.black)
    }
}
