import Foundation
import Observation

/// A list loaded page by page while scrolling. A reload drops whatever was still on its way, so a
/// late answer can't put the page number (and with it the list) out of step.
@MainActor
@Observable
final class PagedList<Element: Identifiable> {
    typealias Fetch = @MainActor (_ page: Int) async throws -> (count: Int, items: [Element])

    private(set) var items: [Element] = []
    private(set) var count = 0
    private(set) var loading = false
    private(set) var problem: String?
    @ObservationIgnored private var page = 0
    @ObservationIgnored private var run = 0

    func reload(_ fetch: Fetch) async {
        run += 1
        await load(1, fetch)
    }

    func loadMore(_ fetch: Fetch) async {
        guard !loading, items.count < count else { return }
        await load(page + 1, fetch)
    }

    private func load(_ wanted: Int, _ fetch: Fetch) async {
        let mine = run
        loading = true
        defer { if mine == run { loading = false } }
        do {
            let result = try await fetch(wanted)
            guard mine == run else { return }
            page = wanted
            count = result.count
            if wanted == 1 {
                items = result.items
            } else {
                let have = Set(items.map(\.id))
                items += result.items.filter { !have.contains($0.id) }
            }
            problem = nil
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            guard mine == run else { return }
            problem = error.localizedDescription
            if wanted == 1 { items = [] }
        }
    }
}
