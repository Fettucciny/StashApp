import CryptoKit
import Foundation
import Observation

/// The beauty filter's face models. They are not part of the app: the phone downloads them once
/// from their public hosts into Application Support and checks each file's SHA-256.
@MainActor
@Observable
final class ModelStore {
    static let shared = ModelStore()

    struct Model {
        let file: String
        let what: String
        let url: String
        let sha256: String
        let megabytes: Int
    }

    /// Same files as `Tools\Unraid\beauty-filter\models` on the PC (hashes taken from those).
    static let models = [
        Model(file: "det_10g.onnx", what: "face detector",
              url: "https://huggingface.co/immich-app/buffalo_l/resolve/main/detection/model.onnx",
              sha256: "5838f7fe053675b1c7a08b633df49e7af5495cee0493c7dcf6697200b85b5b91", megabytes: 17),
        Model(file: "faceparse_resnet34.onnx", what: "face parsing",
              url: "https://github.com/yakhyo/face-parsing/releases/download/weights/resnet34.onnx",
              sha256: "5b805bba7b5660ab7070b5a381dcf75e5b3e04199f1e9387232a77a00095102e", megabytes: 94),
    ]

    enum State: Equatable {
        case missing
        case downloading(String)
        case ready
        case failed(String)
    }

    private(set) var state: State = .missing

    init() {
        state = ModelStore.models.allSatisfy { FileManager.default.fileExists(atPath: ModelStore.path($0).path) } ? .ready : .missing
    }

    var ready: Bool { state == .ready }

    nonisolated static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("models", isDirectory: true)
    }

    nonisolated static func path(_ model: Model) -> URL { folder.appendingPathComponent(model.file) }

    func download() async {
        if case .downloading = state { return }
        do {
            try FileManager.default.createDirectory(at: ModelStore.folder, withIntermediateDirectories: true)
            for (n, model) in ModelStore.models.enumerated() {
                let target = ModelStore.path(model)
                if FileManager.default.fileExists(atPath: target.path) { continue }
                let label = "\(model.what) (\(n + 1) of \(ModelStore.models.count), \(model.megabytes) MB)"
                state = .downloading(label)
                guard let url = URL(string: model.url) else { continue }
                let watcher = ProgressWatcher { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading("\(label) \(Int(fraction * 100))%")
                    }
                }
                let (file, response) = try await URLSession.shared.download(from: url, delegate: watcher)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw StashAPI.Failure(message: "The download of the \(model.what) was refused.")
                }
                state = .downloading("checking the \(model.what)")
                let digest = try await Task.detached { try ModelStore.sha256(of: file) }.value
                guard digest == model.sha256 else {
                    try? FileManager.default.removeItem(at: file)
                    throw StashAPI.Failure(message: "The \(model.what) file isn't the expected one (checksum differs).")
                }
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: file, to: target)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var keep = target
                try? keep.setResourceValues(values)
            }
            state = .ready
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func remove() {
        for model in ModelStore.models { try? FileManager.default.removeItem(at: ModelStore.path(model)) }
        state = .missing
    }

    nonisolated static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Reports a download's progress (0…1).
private final class ProgressWatcher: NSObject, URLSessionTaskDelegate {
    private let report: (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(report: @escaping (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let report = self.report
        observation = task.progress.observe(\.fractionCompleted) { progress, _ in
            report(progress.fractionCompleted)
        }
    }
}
