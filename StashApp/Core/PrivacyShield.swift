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
@MainActor
@Observable
final class PrivacyShield {
    static let shared = PrivacyShield()
    /// Setting: require an unlock at launch and after the app was in the background (on by default).
    static let key = "privacy.requireUnlock"

    private(set) var locked: Bool
    /// Why the last unlock attempt didn't work, for the cover.
    private(set) var message: String?

    @ObservationIgnored private var window: UIWindow?
    @ObservationIgnored private var checking = false
    @ObservationIgnored private var askWhenActive = true
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    static var required: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    private init() {
        locked = PrivacyShield.required
    }

    /// Call once at launch.
    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { action() }
            })
        }
        on(UIApplication.willResignActiveNotification) { [weak self] in self?.cover() }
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

    private func wentToBackground() {
        guard PrivacyShield.required else { return }
        locked = true
        message = nil
        askWhenActive = true
    }

    private func cameToFront() {
        if locked {
            cover()
            if askWhenActive {
                askWhenActive = false
                unlock()
            }
        } else if !checking {
            uncover()
        }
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
                    if UIApplication.shared.applicationState == .active { self.uncover() }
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
    }
}

/// What the cover shows: a heavy blur over the app, and the way back in while it is locked.
private struct PrivacyCover: View {
    private var shield: PrivacyShield { PrivacyShield.shared }

    var body: some View {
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
        .preferredColorScheme(.dark)
    }
}
