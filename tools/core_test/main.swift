// Checks the app's plain logic on a Mac (CI, before every build): server addresses and the API
// key on links, page-by-page lists, subtitle and seek preview files.
import Foundation

var problems = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok   \(what)" : "  FAIL \(what)")
    if !ok { problems += 1 }
}

// ---- addresses: a public name must never end up on plain http
for (typed, want) in [
    ("192.168.1.10:9999", "http://192.168.1.10:9999"),
    ("192.168.1.10", "http://192.168.1.10"),
    ("tower", "http://tower"),
    ("tower.local", "http://tower.local"),
    ("stash.example.com", "https://stash.example.com"),
    (" https://stash.example.com:8443/ ", "https://stash.example.com:8443"),
] {
    let got = Server(address: typed, apiKey: "")?.base.absoluteString
    check(got == want, "'\(typed)' -> \(got ?? "nil")")
}
check(Server(address: "  ", apiKey: "") == nil, "an empty address is refused")

let away = Server(address: "https://stash.example.com", apiKey: " KEY ")
check(away?.media("http://192.168.1.10:9999/scene/1/stream?t=2")?.absoluteString
      == "https://stash.example.com/scene/1/stream?t=2&apikey=KEY", "links use the current address and carry the key once")
check(away?.media("http://a/b?apikey=KEY")?.absoluteString == "https://stash.example.com/b?apikey=KEY", "a key already there stays single")

// ---- subtitles and the seek preview's list
check(Subtitles.clean("<i>I <3 you</i>", ass: false) == "I <3 you", "a lone < is text")
let cues = SeekPreview.parse("WEBVTT\n\n00:00:00.000 --> 00:00:32.566\na.jpg#xywh=0,0,160,84\n\n00:00:32.566 --> 00:01:05.133\na.jpg#xywh=160,0,160,84\n")
check(cues.count == 2 && cues[1].start == 32.566 && cues[1].rect.minX == 160, "seek preview list read")

// ---- a refresh while the next page is still loading
struct Row: Identifiable { let id: Int }
func rows(_ page: Int) -> (count: Int, items: [Row]) { (6, [Row(id: page * 2 - 1), Row(id: page * 2)]) }
let list = PagedList<Row>()
await list.reload { rows($0) }
let slow = Task { @MainActor in
    await list.loadMore { page in
        try await Task.sleep(for: .milliseconds(200))
        return rows(page)
    }
}
try await Task.sleep(for: .milliseconds(50))
await list.reload { rows($0) }
await slow.value
check(list.items.map(\.id) == [1, 2] && !list.loading, "the late page is dropped")
await list.loadMore { rows($0) }
await list.loadMore { rows($0) }
check(list.items.map(\.id) == [1, 2, 3, 4, 5, 6], "no page is skipped: \(list.items.map(\.id))")

print(problems == 0 ? "PASSED" : "\(problems) PROBLEM(S)")
exit(problems == 0 ? 0 : 1)
