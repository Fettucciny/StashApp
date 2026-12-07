import SwiftUI

/// The look shared with CortEX: system colours and accent, grouped-list backgrounds, cards with
/// continuous corners and a faint shadow, covers with smaller corners, tinted capsule badges.
enum CardDesign {
    static let cardCorner: CGFloat = 12
    static let coverCorner: CGFloat = 8

    static var cardBackground: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    static var listBackground: Color { Color(uiColor: .systemGroupedBackground) }

    static var cover: RoundedRectangle { RoundedRectangle(cornerRadius: coverCorner, style: .continuous) }

    static func cardChrome<V: View>(_ content: V, padding: CGFloat = 8) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cardCorner, style: .continuous)
                    .fill(cardBackground)
                    .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
            )
    }
}

/// A capsule badge: 16% of the colour behind text in the same colour.
struct TintedBadge: View {
    let text: String
    let color: Color
    var font: Font = .caption2.weight(.semibold)

    var body: some View {
        Text(text)
            .font(font)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
    }
}

/// System / Dark / Light, as in CortEX's Settings (stored as 0 / 1 / 2 under `appTheme`).
enum AppTheme {
    static let key = "appTheme"

    static func scheme(_ value: Int) -> ColorScheme? {
        switch value {
        case 1: return .dark
        case 2: return .light
        default: return nil
        }
    }
}
