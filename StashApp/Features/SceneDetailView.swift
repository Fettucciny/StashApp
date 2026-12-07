import SwiftUI

struct SceneDetailView: View {
    @Environment(AppModel.self) private var model
    @State private var scene: StashScene
    @State private var playing = false

    init(scene: StashScene) {
        _scene = State(initialValue: scene)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Button {
                    playing = true
                } label: {
                    Color.black
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay { Thumb(url: model.server?.media(scene.paths.screenshot), fit: true) }
                        .overlay {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 64))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.45))
                        }
                        .clipShape(RoundedRectangle(cornerRadius: CardDesign.cardCorner, style: .continuous))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 900)

                Text(scene.displayTitle).font(.title3.weight(.semibold))

                Text(facts.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                if let resume = scene.resumeTime, resume > 5 {
                    Label("Continues at \(Fmt.time(resume))", systemImage: "clock.arrow.circlepath")
                        .font(.subheadline)
                }

                rating

                if let studio = scene.studio {
                    links("Studio", [studio], kind: .studios)
                }
                if !scene.performers.isEmpty {
                    links("Performers", scene.performers, kind: .performers)
                }
                if !scene.tags.isEmpty {
                    links("Tags", scene.tags, kind: .tags)
                }
                if let details = scene.details, !details.isEmpty {
                    Text(details).font(.body)
                }
                if let file = scene.files.first {
                    Text(fileFacts(file).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(CardDesign.listBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $playing, onDismiss: { Task { await refresh() } }) {
            PlayerView(scene: scene)
                .environment(model)
        }
    }

    private var facts: [String] {
        var out: [String] = []
        if let date = scene.date, !date.isEmpty { out.append(date) }
        if scene.duration > 0 { out.append(Fmt.time(scene.duration)) }
        if let resolution = scene.resolution { out.append(resolution) }
        if let plays = scene.playCount, plays > 0 { out.append(plays == 1 ? "played once" : "played \(plays) times") }
        return out
    }

    private func fileFacts(_ file: StashScene.VideoFile) -> [String] {
        var out: [String] = []
        if let name = file.basename { out.append(name) }
        if let codec = file.videoCodec { out.append(codec.uppercased()) }
        if let audio = file.audioCodec { out.append(audio.uppercased()) }
        if let rate = file.frameRate, rate > 0 { out.append(String(format: "%.0f fps", rate)) }
        if let bits = file.bitRate, bits > 0 { out.append(String(format: "%.1f Mbit/s", Double(bits) / 1_000_000)) }
        return out
    }

    private var rating: some View {
        let stars = Int((Double(scene.rating100 ?? 0) / 20).rounded())
        return HStack(spacing: 6) {
            ForEach(1...5, id: \.self) { n in
                Button {
                    setRating(n == stars ? nil : n * 20)
                } label: {
                    Image(systemName: n <= stars ? "star.fill" : "star")
                        .foregroundStyle(n <= stars ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .font(.title3)
    }

    private func links(_ title: String, _ items: [Item], kind: ItemKind) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(items) { item in
                        NavigationLink(value: SceneQuery(item, kind: kind)) {
                            Text(item.name)
                                .font(.subheadline)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .foregroundStyle(Color.accentColor)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func setRating(_ value: Int?) {
        let before = scene.rating100
        scene.rating100 = value
        Task {
            do {
                try await model.api?.setRating(id: scene.id, rating100: value)
            } catch {
                scene.rating100 = before
            }
        }
    }

    /// After playing: the resume time and play count changed on the server.
    private func refresh() async {
        if let fresh = try? await model.api?.scene(id: scene.id) { scene = fresh }
    }
}
