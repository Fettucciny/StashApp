import Foundation
import Observation

/// A Stash server: where it is and the API key (Stash → Settings → Security → API key).
struct Server: Equatable {
    let base: URL
    let apiKey: String

    init?(address: String, apiKey: String) {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard let url = URL(string: text), url.host != nil else { return nil }
        self.base = url
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A picture or stream address from Stash, pointed at the address this phone uses (Stash builds
    /// them from the request it saw, which can differ behind a tunnel) and carrying the API key.
    func media(_ string: String?) -> URL? {
        guard let string, !string.isEmpty,
              var parts = URLComponents(string: string),
              let mine = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = mine.scheme
        parts.host = mine.host
        parts.port = mine.port
        if !apiKey.isEmpty {
            var items = parts.queryItems ?? []
            if !items.contains(where: { $0.name == "apikey" }) {
                items.append(URLQueryItem(name: "apikey", value: apiKey))
            }
            parts.queryItems = items
        }
        return parts.url
    }
}

@MainActor
@Observable
final class AppModel {
    private(set) var address: String
    private(set) var apiKey: String
    /// True once a connection test succeeded; the browsing screens show only then.
    private(set) var connected: Bool
    /// Draw video frames through Metal (the path the on-phone beauty filter will use). Off = Apple's own layer.
    private(set) var useMetal: Bool

    init() {
        let defaults = UserDefaults.standard
        address = defaults.string(forKey: "server.address") ?? ""
        apiKey = Keychain.get("apiKey") ?? ""
        connected = defaults.bool(forKey: "server.connected")
        useMetal = defaults.object(forKey: "player.metal") as? Bool ?? true
    }

    var server: Server? { connected ? Server(address: address, apiKey: apiKey) : nil }
    var api: StashAPI? { server.map { StashAPI(server: $0) } }

    /// Called after a successful connection test.
    func connect(address: String, apiKey: String) {
        self.address = address
        self.apiKey = apiKey
        connected = true
        UserDefaults.standard.set(address, forKey: "server.address")
        UserDefaults.standard.set(true, forKey: "server.connected")
        Keychain.set(apiKey, for: "apiKey")
    }

    func disconnect() {
        connected = false
        UserDefaults.standard.set(false, forKey: "server.connected")
    }

    func setMetal(_ on: Bool) {
        useMetal = on
        UserDefaults.standard.set(on, forKey: "player.metal")
    }
}

enum Fmt {
    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let t = Int(seconds)
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
