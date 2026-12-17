import SwiftUI

/// Which kind of screen the app is on, to notice the iPhone Duo being unfolded.
///
/// The Duo's outer screen is 466 × 678 pt; its inner screen 669 × 951 pt as rendered (about 626 × 890 from the panel's
/// pixels; sources differ). Flat iPhones are at most 440 pt on their short side (Pro Max), so a phone window with a
/// short side of 560 or more is the inner screen. The Duo reports the phone idiom on both screens; an iPad never counts.
/// The layout itself needs no switch: the system moves the tab bar and toolbars into the inner screen's reserved bar
/// on the right, below the camera. Same rules as MailHub (its apps/ios/DESIGN-IPHONE-DUO.md).
enum ScreenKind: Equatable {
    case phone       // flat iPhones and the Duo's outer screen
    case foldInner   // the Duo's inner screen

    static let innerShortSide: CGFloat = 560

    static func of(_ size: CGSize) -> ScreenKind {
        guard UIDevice.current.userInterfaceIdiom == .phone, size.width > 0, size.height > 0 else { return .phone }
        return min(size.width, size.height) >= innerShortSide ? .foldInner : .phone
    }
}

extension View {
    /// Plays the unfold animation each time the phone goes from the outer to the inner screen (not at launch).
    func unfoldAware() -> some View { modifier(UnfoldWatcher()) }
}

private struct UnfoldWatcher: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var screen: ScreenKind?
    @State private var unfolds = 0

    func body(content: Content) -> some View {
        content
            .modifier(UnfoldEffect(trigger: unfolds, enabled: !reduceMotion))
            .background {
                GeometryReader { geo in
                    Color.clear
                        .onAppear { screen = ScreenKind.of(geo.size) }   // at launch: no animation
                        .onChange(of: geo.size) { _, size in
                            let kind = ScreenKind.of(size)
                            guard kind != screen else { return }
                            if kind == .foldInner && screen != nil { unfolds += 1 }
                            screen = kind
                        }
                }
            }
    }
}

/// The page opens out from the middle (0.94 → 1 with a soft spring) and a light runs from the crease to both edges,
/// while the system moves the tabs into the reserved bar. Off with Reduce Motion.
private struct UnfoldEffect: ViewModifier {
    let trigger: Int
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: CGFloat(1), trigger: trigger) { view, scale in
                view.scaleEffect(enabled ? scale : 1, anchor: .center)
            } keyframes: { _ in
                KeyframeTrack {
                    MoveKeyframe(0.94)
                    SpringKeyframe(1, duration: 0.55, spring: .init(duration: 0.55, bounce: 0.16))
                }
            }
            .overlay { if enabled { CreaseLight(trigger: trigger) } }
    }
}

/// A soft vertical light at the crease that widens to both edges and fades, each time `trigger` changes.
private struct CreaseLight: View {
    let trigger: Int

    var body: some View {
        LinearGradient(colors: [.clear, Color.white.opacity(0.24), Color.accentColor.opacity(0.16), .clear],
                       startPoint: .leading, endPoint: .trailing)
            .keyframeAnimator(initialValue: CGFloat(1), trigger: trigger) { light, t in
                light
                    .scaleEffect(x: max(0.02, t), y: 1, anchor: .center)
                    .opacity(Double(1 - t))
            } keyframes: { _ in
                KeyframeTrack {
                    MoveKeyframe(0)
                    CubicKeyframe(1, duration: 0.8)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

extension View {
    /// The Liquid Glass tab bar shrinks while scrolling down (iOS 26 and later).
    @ViewBuilder
    func minimizingTabBar() -> some View {
        if #available(iOS 26.0, *) {
            self.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self
        }
    }
}
