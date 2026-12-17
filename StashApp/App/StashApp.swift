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

    /// One TabView on every screen (iPhone Duo rules, see ScreenLayout.swift): on the Duo's inner screen the system
    /// moves these tabs and every toolbar button into the bar on the right; folded, it is an ordinary iPhone.
    private var tabs: some View {
        @Bindable var model = model
        return TabView(selection: $model.tab) {
            Tab("Scenes", systemImage: "play.rectangle.fill", value: "scenes") {
                NavigationStack(path: path("scenes")) {
                    ScenesGrid(query: SceneQuery())
                        .stashDestinations()
                }
            }

            ForEach(ItemKind.allCases, id: \.self) { kind in
                Tab(kind.title, systemImage: kind.symbol, value: kind.rawValue) {
                    NavigationStack(path: path(kind.rawValue)) {
                        ItemsGrid(kind: kind)
                            .stashDestinations()
                    }
                }
            }

            Tab("Settings", systemImage: "gearshape.fill", value: "settings") {
                NavigationStack { SettingsView() }
            }
        }
        .minimizingTabBar()
        .id(model.usingAway)        // the other address: load everything again from it
        .unfoldAware()
    }

    private func path(_ tab: String) -> Binding<NavigationPath> {
        Binding(get: { model.paths[tab] ?? NavigationPath() }, set: { model.paths[tab] = $0 })
    }

    @ViewBuilder
    private var content: some View {
        if model.connected && !model.addressChecked {
            // a moment, while the app finds out whether it is at home or away
            ProgressView("Finding the server…")
        } else if model.connected {
            tabs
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
