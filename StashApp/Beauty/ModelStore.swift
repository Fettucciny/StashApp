import CoreML
import CryptoKit
import Foundation
import Observation

/// The beauty filter's face models. They are not part of the app: they are Core ML conversions
/// of the PC version's models, kept on the Stash server (a served folder), and the phone fetches
/// them once into Application Support, checks every file's SHA-256 and compiles them for this device.
@MainActor
@Observable
final class ModelStore {
    static let shared = ModelStore()

    struct Part {
        let path: String
        let sha256: String
    }

    struct Model {
        let name: String
        let what: String
        let megabytes: Int
        let parts: [Part]
    }

    /// Where the packages are on the Stash server (Stash setting `custom_served_folders`).
    static let serverFolder = "custom/beauty-models"

    /// Made by the private conversion project (StashApp-models); hashes from its report.
    static let models = [
        Model(name: "scrfd10g", what: "face detector", megabytes: 9, parts: [
            Part(path: "Manifest.json", sha256: "c09441ff94dea0908ec78a53aeeea2db86fcb667096b941e4c3f3f37deff9ccf"),
            Part(path: "Data/com.apple.CoreML/model.mlmodel", sha256: "18c0a086f378dfa1280a0e6963fcb995b2ba5128fdf1a6ed32a14cd2077d7bb7"),
            Part(path: "Data/com.apple.CoreML/weights/weight.bin", sha256: "f296dbd7c5972494d76b4c1d24d536dabe6660fe3384605c1ee064c8b0bfd940"),
        ]),
        Model(name: "faceparse", what: "face parsing", megabytes: 47, parts: [
            Part(path: "Manifest.json", sha256: "98d4041d2f5f3f3ed8e2dd91719cb8750f6ab559de3ca19897e13c140f18846a"),
            Part(path: "Data/com.apple.CoreML/model.mlmodel", sha256: "7d443ec30f2dd8d2ce7a22a3fd263e371ab42bc3da5df7ba62016b89dc7658a3"),
            Part(path: "Data/com.apple.CoreML/weights/weight.bin", sha256: "e0115156d436d006cdd70c48ff63acecb7ae4b995b6e09506eafc0355793acd9"),
        ]),
        Model(name: "landmarks106", what: "face landmarks", megabytes: 3, parts: [
            Part(path: "Manifest.json", sha256: "83e00f05ebe4b5051011270b3668f19cd9dab6ea45b639cf0be30b838571a085"),
            Part(path: "Data/com.apple.CoreML/model.mlmodel", sha256: "a02d8e931d0ca6654b53563f031a469a4a0c85bbde4254f750bb932d843f0330"),
            Part(path: "Data/com.apple.CoreML/weights/weight.bin", sha256: "092d323d3414af2916d85490fa29747b207dfd4ed910ef23d8f9dffef9b15eb8"),
        ]),
        Model(name: "clipgender", what: "women-only check", megabytes: 168, parts: [
            Part(path: "Manifest.json", sha256: "0354614c97d3661789a4149ab104a91db9478e10380302b564b2793b3ca7a20f"),
            Part(path: "Data/com.apple.CoreML/model.mlmodel", sha256: "6361f8622eaa7170ec2c3a16eb0a42a48f1d4b001116631e2f76955d1c5621c2"),
            Part(path: "Data/com.apple.CoreML/weights/weight.bin", sha256: "12837191a318454b996547eb266c1b30d5edb19d62cbf426fc71401bdf78e8de"),
        ]),
    ]

    /// What is still to fetch, in MB (models already on the phone don't count).
    var missingMegabytes: Int {
        ModelStore.models.filter { !FileManager.default.fileExists(atPath: ModelStore.compiled($0).path) }
            .reduce(0) { $0 + $1.megabytes }
    }

    enum State: Equatable {
        case missing
        case downloading(String)
        case ready
        case failed(String)
    }

    private(set) var state: State = .missing

    init() {
        state = ModelStore.models.allSatisfy { FileManager.default.fileExists(atPath: ModelStore.compiled($0).path) } ? .ready : .missing
    }

    var ready: Bool { state == .ready }

    nonisolated static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("models", isDirectory: true)
    }

    /// The compiled model the app loads.
    nonisolated static func compiled(_ model: Model) -> URL {
        folder.appendingPathComponent(model.name + ".mlmodelc", isDirectory: true)
    }

    func download(from server: Server?) async {
        if case .downloading = state { return }
        guard let server else {
            state = .failed("Connect to the Stash server first.")
            return
        }
        let files = FileManager.default
        do {
            try files.createDirectory(at: ModelStore.folder, withIntermediateDirectories: true)
            for (n, model) in ModelStore.models.enumerated() {
                let target = ModelStore.compiled(model)
                if files.fileExists(atPath: target.path) { continue }
                let label = "\(model.what) (\(n + 1) of \(ModelStore.models.count), \(model.megabytes) MB)"
                state = .downloading(label)
                let package = files.temporaryDirectory.appendingPathComponent(model.name + ".mlpackage", isDirectory: true)
                try? files.removeItem(at: package)
                for part in model.parts {
                    let address = "\(server.base.absoluteString)/\(ModelStore.serverFolder)/\(model.name).mlpackage/\(part.path)"
                    guard let url = server.media(address) else { continue }
                    let watcher = ProgressWatcher { [weak self] fraction in
                        Task { @MainActor in
                            guard let self, case .downloading = self.state, part.path.hasSuffix(".bin") else { return }
                            self.state = .downloading("\(label) \(Int(fraction * 100))%")
                        }
                    }
                    let (file, response) = try await URLSession.shared.download(from: url, delegate: watcher)
                    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                        throw StashAPI.Failure(message: "The server doesn't have the \(model.what) (answer \(code)). The models folder may not be set up on it yet.")
                    }
                    let digest = try await Task.detached { try ModelStore.sha256(of: file) }.value
                    guard digest == part.sha256 else {
                        try? files.removeItem(at: file)
                        throw StashAPI.Failure(message: "The \(model.what) file isn't the expected one (checksum differs).")
                    }
                    let place = package.appendingPathComponent(part.path)
                    try files.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try files.moveItem(at: file, to: place)
                }
                state = .downloading("preparing the \(model.what)")
                let built = try await MLModel.compileModel(at: package)
                try? files.removeItem(at: target)
                try files.moveItem(at: built, to: target)
                try? files.removeItem(at: package)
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
        for model in ModelStore.models { try? FileManager.default.removeItem(at: ModelStore.compiled(model)) }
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
