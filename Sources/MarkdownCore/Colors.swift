import AppKit

extension NSColor {
    // System fill colours (quaternarySystemFill etc.) resolve to opaque black inside a
    // Quick Look preview, so backgrounds use explicit light/dark tints instead.
    static let blockFill = tint(0.07)
    static let blockFillFaint = tint(0.04)

    private static func tint(_ alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
                .map { $0 == .darkAqua || $0 == .vibrantDark } ?? false
            return (dark ? NSColor.white : NSColor.black).withAlphaComponent(dark ? alpha + 0.02 : alpha)
        }
    }
}
