import SwiftUI

/// Full-screen player. Tap the picture to show or hide the controls.
struct PlayerView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let scene: StashScene
    @State private var model: PlayerModel?
    @State private var controls = true
    @State private var scrub: Double?

    init(scene: StashScene) {
        self.scene = scene
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model {
                ZStack {
                    // Apple's layer shows until Metal has a frame of this stream (and whenever it has none)
                    LayerVideoView(player: model.player)
                        .opacity(app.useMetal && model.metalFrames ? 0 : 1)
                    if app.useMetal {
                        MetalVideoView(source: { model.frameSource }, beauty: model.beauty) { problem in
                            if let problem {
                                if model.renderNote != problem { model.renderNote = problem }
                            } else if !model.metalFrames {
                                model.metalFrames = true
                            }
                        }
                        .opacity(model.metalFrames ? 1 : 0)
                    }
                }
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { controls.toggle() } }

                if !model.subtitleText.isEmpty {
                    VStack {
                        Spacer()
                        Text(model.subtitleText)
                            .font(.system(size: 20, weight: .semibold))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .shadow(color: .black, radius: 1.5)
                            .shadow(color: .black, radius: 1.5)
                            .shadow(color: .black.opacity(0.8), radius: 3, y: 1)
                            .padding(.horizontal, 24)
                            .padding(.bottom, controls ? 96 : 28)
                    }
                    .allowsHitTesting(false)
                }

                if model.waiting && model.failure == nil {
                    ProgressView().controlSize(.large).tint(.white)
                }
                if let failure = model.failure {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                        Text(failure).multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.white)
                    .padding()
                }
                if controls || model.failure != nil {
                    controlsOverlay(model)
                }
            }
        }
        .statusBarHidden(!controls)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .onAppear {
            if model == nil, let server = app.server {
                model = PlayerModel(scene: scene, server: server, direct: app.useMetal)
            }
        }
        .onChange(of: phase) { _, now in
            // the app's own engine can't decode or draw in the background, and nothing should
            // keep playing behind the lock
            if now == .background { model?.pause() }
        }
        .onDisappear { model?.close() }
    }

    private func controlsOverlay(_ model: PlayerModel) -> some View {
        VStack {
            HStack(spacing: 16) {
                Button {
                    model.close()
                    dismiss()
                } label: {
                    Image(systemName: "xmark").font(.title3.weight(.semibold))
                }
                Text(scene.displayTitle).font(.subheadline).lineLimit(1)
                Spacer()
                if app.useMetal && FaceAnalyzer.available {
                    Button {
                        model.beauty.setEnabled(!model.beauty.enabled)
                    } label: {
                        Text("美颜")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .foregroundStyle(model.beauty.enabled ? Color.black : Color.white)
                            .background(model.beauty.enabled ? Color.white : Color.white.opacity(0.2), in: Capsule())
                    }
                }
                if !model.subtitleOptions.isEmpty {
                    Menu {
                        Button {
                            model.chooseSubtitle(nil)
                        } label: {
                            if model.subtitle == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                        }
                        ForEach(model.subtitleOptions) { option in
                            Button {
                                model.chooseSubtitle(option)
                            } label: {
                                if option == model.subtitle {
                                    Label(option.label, systemImage: "checkmark")
                                } else {
                                    Text(option.label)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: model.subtitle == nil ? "captions.bubble" : "captions.bubble.fill")
                    }
                }
                if model.options.count > 1 {
                    Menu {
                        ForEach(model.options) { option in
                            Button {
                                model.switchTo(option)
                            } label: {
                                if option == model.current {
                                    Label(option.label, systemImage: "checkmark")
                                } else {
                                    Text(option.label)
                                }
                            }
                        }
                    } label: {
                        Text(model.current?.label ?? "Quality")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.white.opacity(0.2), in: Capsule())
                    }
                }
            }
            .padding()
            .background(LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom))

            Text("\(model.current?.label ?? "no stream") · \(app.useMetal ? (model.metalFrames ? "Metal" : "standard layer (no Metal frames yet)") : "standard layer")")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.7))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)

            if !model.renderNote.isEmpty {
                Text("Renderer: " + model.renderNote)
                    .font(.caption2)
                    .foregroundStyle(.yellow)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }

            if !model.engineNote.isEmpty {
                Text(model.engineNote)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }

            if !model.beauty.status.isEmpty {
                Text(model.beauty.status)
                    .font(.caption2.monospacedDigit())
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }

            Spacer()

            HStack(spacing: 44) {
                Button { model.skip(-10) } label: { Image(systemName: "gobackward.10") }
                Button { model.togglePlay() } label: {
                    Image(systemName: model.playing || model.waiting ? "pause.fill" : "play.fill")
                        .font(.system(size: 44))
                        .frame(width: 60)
                }
                Button { model.skip(30) } label: { Image(systemName: "goforward.30") }
            }
            .font(.system(size: 30))

            Spacer()

            VStack(spacing: 4) {
                Slider(
                    value: Binding(get: { scrub ?? model.time }, set: { scrub = $0 }),
                    in: 0...max(model.duration, 1),
                    onEditingChanged: { editing in
                        if !editing, let target = scrub {
                            model.seek(to: target)
                            scrub = nil
                        }
                    }
                )
                HStack {
                    Text(Fmt.time(scrub ?? model.time))
                    Spacer()
                    Text(Fmt.time(model.duration))
                }
                .font(.caption.monospacedDigit())
            }
            .padding()
            .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
        }
        .foregroundStyle(.white)
        .tint(.white)
    }
}
