import SwiftUI

@main
struct StashAppMain: App {
    @State private var model = AppModel()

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

    var body: some View {
        content.preferredColorScheme(AppTheme.scheme(appTheme))
    }

    @ViewBuilder
    private var content: some View {
        if model.connected {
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
