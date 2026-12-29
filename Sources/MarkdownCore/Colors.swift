import AppKit

extension NSColor {
    // System fill colours (quaternarySystemFill etc.) resolve to opaque black inside a
    // Quick Look preview, so backgrounds use explicit light/dark tints instead.
    static let blockFill = tint(0.07)
    static let blockFillFaint = tint(0.04)

    static let jsonKey = dynamic(
        light: NSColor(srgbRed: 0.24, green: 0.23, blue: 0.83, alpha: 1), dark: NSColor(srgbRed: 0.65, green: 0.64, blue: 1, alpha: 1))
    static let jsonString = dynamic(
        light: NSColor(srgbRed: 0.01, green: 0.34, blue: 0.25, alpha: 1), dark: NSColor(srgbRed: 0.5, green: 0.82, blue: 0.66, alpha: 1))

    private static func tint(_ alpha: CGFloat) -> NSColor {
        dynamic(light: .black.withAlphaComponent(alpha), dark: .white.withAlphaComponent(alpha + 0.02))
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
                .map { $0 == .darkAqua || $0 == .vibrantDark } ?? false
            return isDark ? dark : light
        }
    }
}
