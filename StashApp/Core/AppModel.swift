import Foundation
import Observation
import SwiftUI

/// A Stash server: where it is and the API key (Stash → Settings → Security → API key).
struct Server: Equatable {
    let base: URL
    let apiKey: String

    init?(address: String, apiKey: String) {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            // a bare name (a tunnel or domain) means https; a number or a name with a port, http
            let host = text.split(separator: "/").first.map(String.init) ?? text
            let local = host.contains(":") || host.hasSuffix(".local") || !host.contains(".")
                || host.allSatisfy { $0.isNumber || $0 == "." }
            text = (local ? "http://" : "https://") + text
        }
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
    /// A second address for the same server, used when the first can't be reached (away from home).
    private(set) var awayAddress: String
    private(set) var usingAway = false
    /// False until the first check of which address answers.
    private(set) var addressChecked = false
    private(set) var apiKey: String
    /// True once a connection test succeeded; the browsing screens show only then.
    private(set) var connected: Bool
    /// Draw video frames through Metal (the path the on-phone beauty filter will use). Off = Apple's own layer.
    private(set) var useMetal: Bool
    /// The chosen tab and each tab's open pages: here rather than in the views, so they survive the iPhone Duo's
    /// fold and unfold.
    var tab = "scenes"
    var paths: [String: NavigationPath] = [:]

    init() {
        let defaults = UserDefaults.standard
        address = defaults.string(forKey: "server.address") ?? ""
        awayAddress = defaults.string(forKey: "server.awayAddress") ?? ""
        apiKey = Keychain.get("apiKey") ?? ""
        connected = defaults.bool(forKey: "server.connected")
        useMetal = defaults.object(forKey: "player.metal") as? Bool ?? true
    }

    var activeAddress: String { usingAway && !awayAddress.isEmpty ? awayAddress : address }
    var server: Server? { connected ? Server(address: activeAddress, apiKey: apiKey) : nil }
    var api: StashAPI? { server.map { StashAPI(server: $0) } }

    /// Called after a successful connection test (`usingAway`: which of the two answered).
    func connect(address: String, awayAddress: String, usingAway: Bool, apiKey: String) {
        self.address = address
        self.awayAddress = awayAddress
        self.usingAway = usingAway
        addressChecked = true
        self.apiKey = apiKey
        connected = true
        UserDefaults.standard.set(address, forKey: "server.address")
        UserDefaults.standard.set(awayAddress, forKey: "server.awayAddress")
        UserDefaults.standard.set(true, forKey: "server.connected")
        Keychain.set(apiKey, for: "apiKey")
    }

    func setAwayAddress(_ text: String) {
        awayAddress = text.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(awayAddress, forKey: "server.awayAddress")
        if awayAddress.isEmpty { usingAway = false }
    }

    /// Finds which address answers: the home one if it does within a few seconds, else the away one.
    /// Run when the app opens and each time it comes back to the front.
    func pickAddress() async {
        defer { addressChecked = true }
        guard connected, !awayAddress.isEmpty else {
            usingAway = false
            return
        }
        if await AppModel.isStash(address), await AppModel.answers(address, apiKey: apiKey) {
            usingAway = false
        } else if await AppModel.answers(awayAddress, apiKey: apiKey, timeout: 8) {
            usingAway = true
        }
    }

    /// Asked without the API key: on another network the home address can be someone else's device.
    private static func isStash(_ address: String) async -> Bool {
        guard let server = Server(address: address, apiKey: "") else { return false }
        let request = URLRequest(url: server.base.appendingPathComponent("healthz"), timeoutInterval: 2.5)
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200 && data == Data(".".utf8)
    }

    static func answers(_ address: String, apiKey: String, timeout: TimeInterval = 2.5) async -> Bool {
        guard let server = Server(address: address, apiKey: apiKey) else { return false }
        return (try? await StashAPI(server: server, timeout: timeout).version()) != nil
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
