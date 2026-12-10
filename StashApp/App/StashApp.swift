import SwiftUI

@main
struct StashAppMain: App {
    @State private var model = AppModel()

    init() {
        PrivacyShield.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppTheme.key) private var appTheme = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        content
            // nothing of the library shows before the first unlock (the cover's window can only
            // go up once the app's scene is running)
            .opacity(PrivacyShield.shared.hidesContent ? 0 : 1)
            .preferredColorScheme(AppTheme.scheme(appTheme))
            .task {
                await model.pickAddress()
                await refreshWall()
            }
            .onChange(of: phase) { _, now in
                if now == .active {
                    Task {
                        await model.pickAddress()
                        await refreshWall()
                    }
                }
            }
    }

    /// New random covers for the next launch's wall (does nothing if done lately).
    private func refreshWall() async {
        guard CoverWall.enabled, let server = model.server else { return }
        await CoverWall.shared.refresh(server: server)
    }

    @ViewBuilder
    private var content: some View {
        if model.connected && !model.addressChecked {
            // a moment, while the app finds out whether it is at home or away
            ProgressView("Finding the server…")
        } else if model.connected {
            TabView {
                NavigationStack {
                    ScenesGrid(query: SceneQuery())
                        .stashDestinations()
                }
                .tabItem { Label("Scenes", systemImage: "play.rectangle.fill") }

                ForEach(ItemKind.allCases, id: \.self) { kind in
                    NavigationStack {
                        ItemsGrid(kind: kind)
                            .stashDestinations()
                    }
                    .tabItem { Label(kind.title, systemImage: kind.symbol) }
                }

                NavigationStack { SettingsView() }
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }
            }
            .id(model.usingAway)        // the other address: load everything again from it
        } else {
            NavigationStack { ConnectView() }
        }
    }
}

extension View {
    /// Where links lead inside every tab: a scene's page, or a list of scenes.
    func stashDestinations() -> some View {
        self
            .navigationDestination(for: StashScene.self) { SceneDetailView(scene: $0) }
            .navigationDestination(for: SceneQuery.self) { ScenesGrid(query: $0) }
    }
}
