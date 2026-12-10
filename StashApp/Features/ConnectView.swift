import SwiftUI

/// First screen: the server's address and API key, checked before anything is saved as connected.
struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @State private var address = ""
    @State private var away = ""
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
                TextField("Away address (optional)", text: $away)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("API key", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Stash server")
            } footer: {
                Text("The API key is in Stash under Settings → Security. Leave it empty if your Stash has no sign-in. The away address is the one that works outside your home network; the app uses it whenever the first address doesn't answer.")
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
            away = model.awayAddress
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
        let other = away.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await StashAPI(server: server, timeout: other.isEmpty ? 20 : 5).version()
            model.connect(address: address, awayAddress: other, usingAway: false, apiKey: apiKey)
        } catch {
            // not at home: the away address will do
            if !other.isEmpty, await AppModel.answers(other, apiKey: apiKey, timeout: 15) {
                model.connect(address: address, awayAddress: other, usingAway: true, apiKey: apiKey)
            } else {
                problem = error.localizedDescription
            }
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var version: String?
    @AppStorage(AppTheme.key) private var appTheme = 0
    @State private var away = ""
    @AppStorage(PrivacyShield.key) private var requireUnlock = true
    @AppStorage(CoverWall.key) private var wall = true
    private var models: ModelStore { ModelStore.shared }
    @AppStorage(BeautyEngine.reshapeKey) private var reshape = true
    @AppStorage("player.details") private var details = false
    @AppStorage(BeautyEngine.layersKey) private var layers = true
    @AppStorage(BeautyEngine.womenOnlyKey) private var womenOnly = true

    var body: some View {
        Form {
            Section {
                LabeledContent("Address", value: model.address)
                TextField("Away address", text: $away)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { saveAway() }
                if away.trimmingCharacters(in: .whitespacesAndNewlines) != model.awayAddress {
                    Button("Save the away address") { saveAway() }
                }
                if !model.awayAddress.isEmpty {
                    LabeledContent("Using now", value: model.usingAway ? "Away address" : "Home address")
                }
                LabeledContent("Stash version", value: version ?? "…")
                Button("Disconnect", role: .destructive) { model.disconnect() }
            } header: {
                Text("Server")
            } footer: {
                Text("The away address reaches the same server from outside your home network. The app tries the home address first each time it opens and uses the away one when home doesn't answer.")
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
                Toggle("Require Face ID", isOn: $requireUnlock)
                    .onChange(of: requireUnlock) { _, _ in PrivacyShield.shared.settingChanged() }
                Toggle("Wall of covers", isOn: $wall)
            } header: {
                Text("Privacy")
            } footer: {
                Text("Asks for Face ID (or the device passcode) when the app opens and when it comes back from the background. The app is always blurred in the app switcher. The wall of covers shows random scene covers behind the unlock (or for a moment when the app opens, with Face ID off); tap it to skip. It is kept on the phone and a few covers change every few hours.")
            }
            Section {
                Toggle("Metal video renderer", isOn: Binding(get: { model.useMetal }, set: { model.setMetal($0) }))
                Toggle("Show playback details", isOn: $details)
            } header: {
                Text("Player")
            } footer: {
                Text("Draws each video frame through the app's own Metal pipeline, which the on-phone beauty filter will use. Turn off to compare with Apple's standard video layer. Playback details are the lines of technical text over the video (stream, renderer, filter timings).")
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
                    Button("Download the face models (\(models.missingMegabytes) MB)") { Task { await models.download(from: model.server) } }
                case .failed(let why):
                    Text(why).foregroundStyle(.red)
                    Button("Try again") { Task { await models.download(from: model.server) } }
                }
                Toggle("Reshape faces", isOn: $reshape)
                Toggle("Finishing touches", isOn: $layers)
                Toggle("Women's faces only", isOn: $womenOnly)
            } header: {
                Text("Beauty filter (美颜)")
            } footer: {
                Text("Runs on this device: skin smoothing and whitening on face and body, face reshaping (slimmer face and jaw, larger eyes, narrower nose) that adapts to each face, and finishing touches (even skin colour, sharper eyes and hair, lighter dark circles and smile lines, a little lip tint, blush and contour, brighter eyes and teeth). The 美颜 button is in the player, with the Metal renderer on. The models are fetched from the Stash server, checked against known checksums and prepared for this device.")
            }
            }
            Section("About") {
                LabeledContent("App version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
            }
        }
        .navigationTitle("Settings")
        .task {
            away = model.awayAddress
            version = (try? await model.api?.version()) ?? "not reachable"
        }
    }

    private func saveAway() {
        model.setAwayAddress(away)
        Task { await model.pickAddress() }
    }
}
