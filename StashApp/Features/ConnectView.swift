import SwiftUI

/// First screen: the server's address and API key, checked before anything is saved as connected.
struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @State private var address = ""
    @State private var apiKey = ""
    @State private var checking = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                TextField("192.168.1.10:9999 or https://…", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("API key", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Stash server")
            } footer: {
                Text("The API key is in Stash under Settings → Security. Leave it empty if your Stash has no sign-in.")
            }

            if let problem {
                Section { Text(problem).foregroundStyle(.red) }
            }

            Section {
                Button {
                    Task { await connect() }
                } label: {
                    HStack {
                        Text("Connect")
                        if checking { Spacer(); ProgressView() }
                    }
                }
                .disabled(checking || address.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .navigationTitle("Connect to Stash")
        .onAppear {
            address = model.address
            apiKey = model.apiKey
        }
    }

    private func connect() async {
        guard let server = Server(address: address, apiKey: apiKey) else {
            problem = "That address isn't valid."
            return
        }
        checking = true
        problem = nil
        defer { checking = false }
        do {
            _ = try await StashAPI(server: server).version()
            model.connect(address: address, apiKey: apiKey)
        } catch {
            problem = error.localizedDescription
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var version: String?
    @AppStorage(AppTheme.key) private var appTheme = 0
    private var models: ModelStore { ModelStore.shared }

    var body: some View {
        Form {
            Section("Server") {
                LabeledContent("Address", value: model.address)
                LabeledContent("Stash version", value: version ?? "…")
                Button("Disconnect", role: .destructive) { model.disconnect() }
            }
            Section("Theme") {
                Picker("Theme", selection: $appTheme) {
                    Text("System").tag(0)
                    Text("Dark").tag(1)
                    Text("Light").tag(2)
                }
                .pickerStyle(.segmented)
            }
            Section {
                Toggle("Metal video renderer", isOn: Binding(get: { model.useMetal }, set: { model.setMetal($0) }))
            } header: {
                Text("Player")
            } footer: {
                Text("Draws each video frame through the app's own Metal pipeline, which the on-phone beauty filter will use. Turn off to compare with Apple's standard video layer.")
            }
            if FaceAnalyzer.available {
            Section {
                switch models.state {
                case .ready:
                    LabeledContent("Face models", value: "Downloaded")
                    Button("Remove the models", role: .destructive) { models.remove() }
                case .downloading(let what):
                    LabeledContent("Downloading", value: what)
                case .missing:
                    Button("Download the face models (111 MB)") { Task { await models.download() } }
                case .failed(let why):
                    Text(why).foregroundStyle(.red)
                    Button("Try again") { Task { await models.download() } }
                }
            } header: {
                Text("Beauty filter (美颜)")
            } footer: {
                Text("Runs on this device. Stage 1: face smoothing and whitening. The 美颜 button is in the player, with the Metal renderer on. The models come from their public hosts (InsightFace SCRFD via Hugging Face, face-parsing via GitHub) and are checked against known checksums.")
            }
            }
            Section("About") {
                LabeledContent("App version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
            }
        }
        .navigationTitle("Settings")
        .task {
            version = (try? await model.api?.version()) ?? "not reachable"
        }
    }
}
