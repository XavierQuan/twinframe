import AppKit
import SwiftUI

/// Colours and small layout constants shared by every screen.
enum Theme {
    /// A colour with separate light and dark values.
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light)
        })
    }

    // Group kinds. Four hues in a fixed order, checked for colour-blind separation between
    // neighbours in both appearances. A kind is always shown with its symbol and name as well,
    // so the colour never carries the meaning alone.
    static let identical = dynamic(light: 0x2A78D6, dark: 0x3987E5)
    static let sameVideo = dynamic(light: 0x1BAF7A, dark: 0x199E70)
    static let contained = dynamic(light: 0xEDA100, dark: 0xC98500)
    static let overlap = dynamic(light: 0xE87BA4, dark: 0xD55181)
    static let otherKind = Color(nsColor: .systemGray)

    static func kindColor(_ kind: String) -> Color {
        switch GroupKind(rawValue: kind) {
        case .identical: return identical
        case .sameVideo: return sameVideo
        case .contained: return contained
        case .overlap: return overlap
        case nil: return otherKind
        }
    }

    // States. System colours, always paired with a symbol and a label.
    static let good = Color(nsColor: .systemGreen)
    static let warning = Color(nsColor: .systemOrange)
    static let critical = Color(nsColor: .systemRed)
    static let neutral = Color(nsColor: .systemGray)

    static func statusColor(_ status: String) -> Color {
        switch status {
        case "done": return good
        case "failed": return critical
        case "running": return Color.accentColor
        default: return neutral
        }
    }

    static func statusSymbol(_ status: String) -> String {
        switch status {
        case "done": return "checkmark.circle.fill"
        case "failed": return "xmark.octagon.fill"
        case "running": return "arrow.triangle.2.circlepath"
        default: return "clock"
        }
    }

    /// High, middling, low. Low confidence is a reason to look closer, not an error, so it stays grey.
    static func confidenceColor(_ value: Double) -> Color {
        value >= 0.9 ? good : value >= 0.7 ? warning : neutral
    }

    static let hairline = Color(nsColor: .separatorColor)
    /// Faint fill for tracks, placeholders and table headers.
    static let track = Color.primary.opacity(0.07)
    static let subtleFill = Color.primary.opacity(0.04)

    static let cornerRadius: CGFloat = 10
    static let pagePadding: CGFloat = 20
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// True while the app renders offscreen snapshots. Views use it to avoid effects that only the
/// window server can draw (the glass sidebar) and to skip animations.
private struct SnapshotModeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isSnapshot: Bool {
        get { self[SnapshotModeKey.self] }
        set { self[SnapshotModeKey.self] = newValue }
    }
}
