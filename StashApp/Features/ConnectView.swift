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
