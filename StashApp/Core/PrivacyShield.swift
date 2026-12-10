import LocalAuthentication
import Observation
import SwiftUI
import UIKit

/// Keeps the app's content away from other eyes, as CortEX does:
/// - whenever the app isn't in front (app switcher, a notification pulled down, swiping away) a
///   blurred cover goes over everything, so the switcher's snapshot shows nothing;
/// - after the app was in the background, and at launch, the cover stays until Face ID (or the
///   device passcode, which iOS offers when Face ID fails or isn't set up) unlocks it.
/// The cover is a window of its own above the app's, so sheets and the full-screen player are
/// covered too.
/// While the app is in front and locked, the cover shows CortEX's wall of covers, blurred; after
/// the unlock the blur clears, the wall stays sharp for a moment and fades. With Face ID off the
/// wall plays the same way once, when the app opens. The app switcher's snapshot never shows it.
@MainActor
@Observable
final class PrivacyShield {
    static let shared = PrivacyShield()
    /// Setting: require an unlock at launch and after the app was in the background (on by default).
    static let key = "privacy.requireUnlock"

    private(set) var locked: Bool
    /// Why the last unlock attempt didn't work, for the cover.
    private(set) var message: String?
    /// The app is in front (not in the switcher, nor behind Notification Centre).
    private(set) var inFront = false
    /// The wall is clearing and showing sharp, after an unlock or at launch.
    private(set) var revealing = false
    private(set) var wallBlur: CGFloat = 30
    private(set) var fading = false
    /// The launch wall (Face ID off) is still to come: keep the library hidden until then.
    private(set) var splashPending: Bool

    /// The library stays hidden under the cover.
    var hidesContent: Bool { locked || splashPending }

    @ObservationIgnored private var window: UIWindow?
    @ObservationIgnored private var checking = false
    @ObservationIgnored private var askWhenActive = true
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var revealRun = 0
    /// Face ID succeeded while iOS still had the app inactive: play the wall once it is in front.
    @ObservationIgnored private var revealWhenActive = false

    static var required: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    private init() {
        locked = PrivacyShield.required
        splashPending = !PrivacyShield.required && CoverWall.enabled && !CoverWall.shared.images.isEmpty
    }

    /// The wall is switched on and there are covers to show.
    var hasWall: Bool { CoverWall.enabled && !CoverWall.shared.images.isEmpty }

    /// Call once at launch.
    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { action() }
            })
        }
        on(UIApplication.willResignActiveNotification) { [weak self] in self?.leftFront() }
        on(UIApplication.didEnterBackgroundNotification) { [weak self] in self?.wentToBackground() }
        on(UIApplication.didBecomeActiveNotification) { [weak self] in self?.cameToFront() }
    }

    /// The setting was switched off: nothing to wait for any more.
    func settingChanged() {
        if !PrivacyShield.required, locked {
            locked = false
            uncover()
        }
    }

    private func leftFront() {
        // the Face ID prompt makes the app inactive too: keep the wall up behind it (the switcher's
        // snapshot is taken after the app enters the background, which hides the wall)
        if !checking {
            inFront = false
            stopReveal()
        }
        cover()
    }

    private func wentToBackground() {
        inFront = false
        stopReveal()
        splashPending = false
        revealWhenActive = false
        guard PrivacyShield.required else { return }
        locked = true
        message = nil
        askWhenActive = true
    }

    private func cameToFront() {
        inFront = true
        if locked {
            cover()
            if askWhenActive {
                askWhenActive = false
                unlock()
            }
        } else if revealWhenActive {
            revealWhenActive = false
            cover()
            reveal(after: 0)
        } else if splashPending {
            splashPending = false
            cover()
            reveal(after: 0.6)
        } else if !checking && !revealing {
            uncover()
        }
    }

    /// Clears the blur, holds the sharp wall, then fades the cover away.
    private func reveal(after wait: Double) {
        guard hasWall else { uncover(); return }
        revealRun += 1
        let run = revealRun
        revealing = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            guard run == revealRun else { return }
            withAnimation(.easeOut(duration: 0.3)) { wallBlur = 0 }
            try? await Task.sleep(for: .seconds(1.8))
            guard run == revealRun else { return }
            finishReveal()
        }
    }

    /// A tap on the wall: skip the rest of it.
    func skipReveal() {
        guard revealing, !fading else { return }
        revealRun += 1
        finishReveal()
    }

    private func finishReveal() {
        let run = revealRun
        withAnimation(.easeOut(duration: 0.2)) { fading = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.22))
            guard run == revealRun else { return }
            uncover()
        }
    }

    private func stopReveal() {
        revealRun += 1
        revealing = false
        fading = false
        wallBlur = 30
    }

    /// Asks for Face ID (or the passcode). Also what the cover's button does.
    func unlock() {
        guard locked, !checking else { return }
        let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            // the device has no passcode at all: there is nothing to check against
            locked = false
            uncover()
            return
        }
        checking = true
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Stash") { success, error in
            let code = (error as? LAError)?.code
            let text = error?.localizedDescription
            Task { @MainActor in
                self.checking = false
                if success {
                    self.locked = false
                    self.message = nil
                    if self.hasWall && self.inFront {
                        // the wall is already up behind the prompt: clear it straight away
                        self.reveal(after: 0)
                    } else if UIApplication.shared.applicationState == .active {
                        self.uncover()
                    } else {
                        self.revealWhenActive = self.hasWall
                    }
                    return
                }
                switch code {
                case .systemCancel?, .appCancel?:
                    // iOS interrupted it (app switching, launch): ask again when the app is in front
                    self.askWhenActive = true
                    if UIApplication.shared.applicationState == .active { self.cameToFront() }
                case .userCancel?:
                    self.message = nil
                default:
                    self.message = text
                }
            }
        }
    }

    private func cover() {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive }) ?? scenes.first else { return }
        let made = UIWindow(windowScene: scene)
        made.windowLevel = .alert + 1
        let host = UIHostingController(rootView: PrivacyCover())
        host.view.backgroundColor = .clear
        made.rootViewController = host
        made.isHidden = false
        window = made
    }

    private func uncover() {
        window?.isHidden = true
        window = nil
        stopReveal()
    }
}

/// What the cover shows: the blurred wall of covers while the app is in front (CortEX's lock
/// screen), else a heavy blur over the app; and the way back in while it is locked.
private struct PrivacyCover: View {
    private var shield: PrivacyShield { PrivacyShield.shared }
    @State private var greeting = PrivacyCover.greeting()

    var body: some View {
        Group {
            if shield.inFront && (shield.locked || shield.revealing) && shield.hasWall {
                wall
            } else {
                plain
            }
        }
        .opacity(shield.fading ? 0 : 1)
        .preferredColorScheme(.dark)
    }

    private var wall: some View {
        ZStack {
            CoverWallView(images: CoverWall.shared.images)
                .blur(radius: shield.wallBlur, opaque: true)
                .ignoresSafeArea()
            Color.black.opacity(0.3).ignoresSafeArea()
            VStack(spacing: 20) {
                Image(systemName: PrivacyShield.required ? "faceid" : "play.rectangle.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(.white.opacity(0.7))
                Text("Stash")
                    .font(.title.bold())
                    .foregroundStyle(.white)
                Text(greeting)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                if shield.locked {
                    if let message = shield.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    Button {
                        shield.unlock()
                    } label: {
                        Label("Unlock", systemImage: "faceid")
                            .font(.headline)
                            .padding(.vertical, 10)
                            .frame(maxWidth: 220)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { shield.skipReveal() }
    }

    private var plain: some View {
        ZStack {
            Rectangle().fill(.thickMaterial).ignoresSafeArea()
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: shield.locked ? "lock.fill" : "eye.slash.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                if shield.locked {
                    if let message = shield.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    Button {
                        shield.unlock()
                    } label: {
                        Label("Unlock", systemImage: "faceid")
                            .font(.headline)
                            .padding(.vertical, 10)
                            .frame(maxWidth: 220)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    /// A line for the time of day, as CortEX greets.
    static func greeting() -> String {
        let lines: [[String]] = [
            ["Good morning", "Early start?"],                       // 5-9
            ["Good morning", "What shall we watch?"],               // 9-12
            ["Lunch break?", "Something quick?"],                   // 12-14
            ["Good afternoon", "Maybe something good"],             // 14-17
            ["Welcome back", "Evening watch?"],                     // 17-21
            ["Still up?", "Night owl?", "One more?"],               // 21-1
            ["It's late...", "Time to sleep?", "Take care"],        // 1-5
        ]
        let hour = Calendar.current.component(.hour, from: Date())
        let slot: Int
        switch hour {
        case 5..<9: slot = 0
        case 9..<12: slot = 1
        case 12..<14: slot = 2
        case 14..<17: slot = 3
        case 17..<21: slot = 4
        case 21...23, 0: slot = 5
        default: slot = 6
        }
        return lines[slot].randomElement() ?? ""
    }
}
