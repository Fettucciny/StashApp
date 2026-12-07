import Foundation

/// Stash's GraphQL API (`POST /graphql`, header `ApiKey`). One method per thing the app asks for.
struct StashAPI {
    let server: Server
    var timeout: TimeInterval = 20

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Envelope<T: Decodable>: Decodable {
        let data: T?
        let errors: [Problem]?
    }
    private struct Problem: Decodable { let message: String }
    private struct Ignored: Decodable { init(from decoder: Decoder) throws {} }

    private func run<T: Decodable>(_ query: String, _ variables: [String: Any] = [:]) async throws -> T {
        var request = URLRequest(url: server.base.appendingPathComponent("graphql"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !server.apiKey.isEmpty { request.setValue(server.apiKey, forHTTPHeaderField: "ApiKey") }
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables] as [String: Any])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure(message: "No answer from the server.") }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw Failure(message: "Stash refused the API key.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Failure(message: "The server answered with error \(http.statusCode).")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let envelope: Envelope<T>
        do {
            envelope = try decoder.decode(Envelope<T>.self, from: data)
        } catch {
            throw Failure(message: "This doesn't look like a Stash server (unreadable answer).")
        }
        if let problem = envelope.errors?.first { throw Failure(message: problem.message) }
        guard let result = envelope.data else { throw Failure(message: "The server sent an empty answer.") }
        return result
    }

    // MARK: Reading

    func version() async throws -> String {
        struct R: Decodable { let version: V; struct V: Decodable { let version: String? } }
        let r: R = try await run("{ version { version } }")
        return r.version.version ?? "unknown"
    }

    func scenes(_ query: SceneQuery, page: Int, perPage: Int = 40) async throws -> (count: Int, scenes: [StashScene]) {
        struct R: Decodable { let findScenes: Found; struct Found: Decodable { let count: Int; let scenes: [StashScene] } }
        var filter: [String: Any] = [
            "page": page,
            "per_page": perPage,
            "sort": query.sort == .random ? "random_\(query.seed)" : query.sort.rawValue,
            "direction": query.descending ? "DESC" : "ASC",
        ]
        if !query.text.isEmpty { filter["q"] = query.text }
        var scene: [String: Any] = [:]
        if let id = query.performer { scene["performers"] = ["value": [id], "modifier": "INCLUDES_ALL"] as [String: Any] }
        if let id = query.studio { scene["studios"] = ["value": [id], "modifier": "INCLUDES", "depth": 0] as [String: Any] }
        if let id = query.tag { scene["tags"] = ["value": [id], "modifier": "INCLUDES_ALL", "depth": 0] as [String: Any] }
        let r: R = try await run("""
        query($f: FindFilterType, $s: SceneFilterType) {
          findScenes(filter: $f, scene_filter: $s) { count scenes { \(StashScene.fields) } }
        }
        """, ["f": filter, "s": scene])
        return (r.findScenes.count, r.findScenes.scenes)
    }

    func scene(id: String) async throws -> StashScene? {
        struct R: Decodable { let findScene: StashScene? }
        let r: R = try await run("query($id: ID!) { findScene(id: $id) { \(StashScene.fields) } }", ["id": id])
        return r.findScene
    }

    func items(_ kind: ItemKind, text: String, byCount: Bool, page: Int, perPage: Int = 60) async throws -> (count: Int, items: [Item]) {
        struct R: Decodable { let found: Found; struct Found: Decodable { let count: Int; let items: [Item] } }
        var filter: [String: Any] = [
            "page": page,
            "per_page": perPage,
            "sort": byCount ? "scenes_count" : "name",
            "direction": byCount ? "DESC" : "ASC",
        ]
        if !text.isEmpty { filter["q"] = text }
        let r: R = try await run("""
        query($f: FindFilterType) {
          found: \(kind.finder)(filter: $f) { count items: \(kind.rawValue) { id name image_path scene_count favorite } }
        }
        """, ["f": filter])
        return (r.found.count, r.found.items)
    }

    // MARK: Writing

    /// Remembers where playback stopped and adds to the scene's play time.
    func saveActivity(id: String, resumeTime: Double, played: Double) async throws {
        let _: Ignored = try await run(
            "mutation($id: ID!, $t: Float, $d: Float) { sceneSaveActivity(id: $id, resume_time: $t, playDuration: $d) }",
            ["id": id, "t": resumeTime, "d": played])
    }

    func addPlay(id: String) async throws {
        let _: Ignored = try await run("mutation($id: ID!) { sceneAddPlay(id: $id) { count } }", ["id": id])
    }

    func setRating(id: String, rating100: Int?) async throws {
        let _: Ignored = try await run(
            "mutation($id: ID!, $r: Int) { sceneUpdate(input: { id: $id, rating100: $r }) { id } }",
            ["id": id, "r": rating100.map { $0 as Any } ?? NSNull()])
    }
}
