import Foundation

/// A scene as Stash returns it (decoded with snake_case → camelCase).
struct StashScene: Decodable, Identifiable, Hashable {
    let id: String
    var title: String?
    var date: String?
    var details: String?
    var rating100: Int?
    var oCounter: Int?
    var playCount: Int?
    var resumeTime: Double?
    var paths: Paths
    var files: [VideoFile]
    var studio: Item?
    var performers: [Item]
    var tags: [Item]
    var sceneStreams: [Stream]
    var captions: [Caption]?

    struct Paths: Decodable {
        var screenshot: String?
        var preview: String?
        var stream: String?
        var caption: String?
        var sprite: String?
        var vtt: String?
    }

    /// A subtitle file Stash found next to the video.
    struct Caption: Decodable, Hashable {
        var languageCode: String
        var captionType: String
    }

    struct VideoFile: Decodable {
        var basename: String?
        var duration: Double?
        var width: Int?
        var height: Int?
        var videoCodec: String?
        var audioCodec: String?
        var format: String?
        var frameRate: Double?
        var bitRate: Int?
    }

    struct Stream: Decodable {
        var url: String
        var mimeType: String?
        var label: String?
    }

    static func == (a: StashScene, b: StashScene) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return files.first?.basename ?? "Scene \(id)"
    }
    var duration: Double { files.first?.duration ?? 0 }
    var resolution: String? {
        guard let h = files.first?.height, let w = files.first?.width, h > 0 else { return nil }
        let short = min(w, h)
        if short >= 2160 { return "4K" }
        return "\(short)p"
    }

    static let fields = """
    id title date details rating100 o_counter play_count resume_time
    paths { screenshot preview stream caption sprite vtt }
    captions { language_code caption_type }
    files { basename duration width height video_codec audio_codec format frame_rate bit_rate }
    studio { id name image_path }
    performers { id name image_path }
    tags { id name }
    sceneStreams { url mime_type label }
    """
}

/// A performer, studio or tag: in lists and as a link on a scene.
struct Item: Decodable, Identifiable, Hashable {
    let id: String
    var name: String
    var imagePath: String?
    var sceneCount: Int?
    var favorite: Bool?
}

enum ItemKind: String, CaseIterable, Hashable {
    case performers, studios, tags

    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .performers: return "person.2.fill"
        case .studios: return "film.stack.fill"
        case .tags: return "tag.fill"
        }
    }
    var finder: String {
        switch self {
        case .performers: return "findPerformers"
        case .studios: return "findStudios"
        case .tags: return "findTags"
        }
    }
}

/// What a scene list shows: search text, order, and at most one performer / studio / tag.
struct SceneQuery: Hashable {
    var title = "Scenes"
    var text = ""
    var sort = SceneSort.date
    var descending = true
    var seed = Int.random(in: 1...9_999_999)   // keeps a random order stable while paging
    var performer: String?
    var studio: String?
    var tag: String?

    init(title: String = "Scenes") { self.title = title }

    init(_ item: Item, kind: ItemKind) {
        title = item.name
        switch kind {
        case .performers: performer = item.id
        case .studios: studio = item.id
        case .tags: tag = item.id
        }
    }
}

enum SceneSort: String, CaseIterable, Hashable {
    case date, createdAt = "created_at", title, rating, duration, playCount = "play_count"
    case lastPlayed = "last_played_at", random

    var label: String {
        switch self {
        case .date: return "Date"
        case .createdAt: return "Added"
        case .title: return "Title"
        case .rating: return "Rating"
        case .duration: return "Length"
        case .playCount: return "Play count"
        case .lastPlayed: return "Last played"
        case .random: return "Random"
        }
    }
}
