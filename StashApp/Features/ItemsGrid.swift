import SwiftUI

/// Performers, studios or tags; each opens the scenes it appears in.
struct ItemsGrid: View {
    @Environment(AppModel.self) private var model
    let kind: ItemKind
    @State private var search = ""
    @State private var asked = Ask()
    @State private var items: [Item] = []
    @State private var count = 0
    @State private var page = 0
    @State private var loading = false
    @State private var problem: String?

    private struct Ask: Equatable {
        var text = ""
        var byCount = false
    }

    init(kind: ItemKind) {
        self.kind = kind
    }

    private var portrait: Bool { kind == .performers }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: portrait ? 110 : 150), spacing: 10)], spacing: 10) {
                ForEach(items) { item in
                    NavigationLink(value: SceneQuery(item, kind: kind)) {
                        card(item)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if item.id == items.last?.id { Task { await loadMore() } }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)

            if let problem {
                ContentUnavailableView("Couldn't load \(kind.rawValue)", systemImage: "wifi.exclamationmark", description: Text(problem))
            } else if loading {
                ProgressView().padding()
            } else if items.isEmpty {
                ContentUnavailableView("Nothing here", systemImage: kind.symbol)
            }
        }
        .background(CardDesign.listBackground.ignoresSafeArea())
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search \(kind.rawValue)")
        .onSubmit(of: .search) { asked.text = search }
        .onChange(of: search) { _, new in
            if new.isEmpty && !asked.text.isEmpty { asked.text = "" }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort by", selection: $asked.byCount) {
                        Text("Name").tag(false)
                        Text("Most scenes").tag(true)
                    }
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
            }
        }
        .task(id: asked) { await reload() }
        .refreshable { await reload() }
    }

    private func card(_ item: Item) -> some View {
        CardDesign.cardChrome(VStack(alignment: .leading, spacing: 6) {
            Color.gray.opacity(0.12)
                .aspectRatio(portrait ? 2.0 / 3.0 : 16.0 / 9.0, contentMode: .fit)
                .overlay { Thumb(url: model.server?.media(item.imagePath), fit: !portrait) }
                .clipShape(CardDesign.cover)
            Text(item.name)
                .font(.callout)
                .fontWeight(.semibold)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let scenes = item.sceneCount {
                Text(scenes == 1 ? "1 scene" : "\(scenes) scenes")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        })
    }

    private func reload() async {
        page = 0
        await load(replacing: true)
    }

    private func loadMore() async {
        guard !loading, items.count < count else { return }
        await load(replacing: false)
    }

    private func load(replacing: Bool) async {
        guard let api = model.api else { return }
        loading = true
        defer { loading = false }
        do {
            let question = asked
            let result = try await api.items(kind, text: question.text, byCount: question.byCount, page: page + 1)
            guard question == asked else { return }
            page += 1
            count = result.count
            if replacing {
                items = result.items
            } else {
                let have = Set(items.map(\.id))
                items += result.items.filter { !have.contains($0.id) }
            }
            problem = nil
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            problem = error.localizedDescription
            if replacing { items = [] }
        }
    }
}
