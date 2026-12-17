import SwiftUI

/// A picture from the server, filling (or fitting into) whatever frame it is given.
struct Thumb: View {
    let url: URL?
    var fit = false

    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                if fit {
                    image.resizable().scaledToFit()
                } else {
                    image.resizable().scaledToFill()
                }
            case .failure:
                Color.gray.opacity(0.2).overlay(Image(systemName: "photo").foregroundStyle(.secondary))
            default:
                Color.gray.opacity(0.15)
            }
        }
    }
}

struct SceneCard: View {
    @Environment(AppModel.self) private var model
    let scene: StashScene

    var body: some View {
        CardDesign.cardChrome(VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay { Thumb(url: model.server?.media(scene.paths.screenshot)) }
                .clipShape(CardDesign.cover)
                .overlay(alignment: .bottomTrailing) {
                    if scene.duration > 0 {
                        Text(Fmt.time(scene.duration))
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let resume = scene.resumeTime, resume > 0, scene.duration > 0 {
                        GeometryReader { box in
                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(width: box.size.width * min(1, resume / scene.duration), height: 3)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                }
            Text(scene.displayTitle)
                .font(.callout)
                .fontWeight(.semibold)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                if let resolution = scene.resolution {
                    TintedBadge(text: resolution, color: .accentColor)
                }
                Text([scene.date, scene.studio?.name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        })
    }
}

/// A searchable, sortable, endlessly scrolling grid of scenes.
struct ScenesGrid: View {
    @Environment(AppModel.self) private var model
    @State private var query: SceneQuery
    @State private var search = ""
    @State private var scenes: [StashScene] = []
    @State private var count = 0
    @State private var page = 0
    @State private var loading = false
    @State private var problem: String?

    init(query: SceneQuery) {
        _query = State(initialValue: query)
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 10)], spacing: 10) {
                ForEach(scenes) { scene in
                    NavigationLink(value: scene) {
                        SceneCard(scene: scene)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if scene.id == scenes.last?.id { Task { await loadMore() } }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)

            if let problem {
                ContentUnavailableView("Couldn't load scenes", systemImage: "wifi.exclamationmark", description: Text(problem))
            } else if loading {
                ProgressView().padding()
            } else if scenes.isEmpty {
                ContentUnavailableView("No scenes", systemImage: "film")
            }
        }
        .background(CardDesign.listBackground.ignoresSafeArea())
        .navigationTitle(query.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search scenes")
        .onSubmit(of: .search) { query.text = search }
        .onChange(of: search) { _, new in
            if new.isEmpty && !query.text.isEmpty { query.text = "" }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort by", selection: $query.sort) {
                        ForEach(SceneSort.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Divider()
                    Toggle("Descending", isOn: $query.descending)
                    if query.sort == .random {
                        Button("Shuffle again") { query.seed = Int.random(in: 1...9_999_999) }
                    }
                } label: {
                    // a titled Label: the iPhone Duo's side bar and VoiceOver need the name
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if count > 0 {
                Text("\(scenes.count) of \(count)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.bottom, 4)
            }
        }
        .task(id: query) { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        page = 0
        await load(replacing: true)
    }

    private func loadMore() async {
        guard !loading, scenes.count < count else { return }
        await load(replacing: false)
    }

    private func load(replacing: Bool) async {
        guard let api = model.api else { return }
        loading = true
        defer { loading = false }
        do {
            let asked = query
            let result = try await api.scenes(asked, page: page + 1)
            guard asked == query else { return }   // the question changed while waiting
            page += 1
            count = result.count
            if replacing {
                scenes = result.scenes
            } else {
                let have = Set(scenes.map(\.id))
                scenes += result.scenes.filter { !have.contains($0.id) }
            }
            problem = nil
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            problem = error.localizedDescription
            if replacing { scenes = [] }
        }
    }
}
