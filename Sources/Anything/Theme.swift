import AppKit

/// Syntax colours, each defined for light and dark and resolved at draw time.
enum Theme {
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        func rgb(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                    blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light) }
    }

    // Indexed by the renderer's token numbers: comment, string, number, keyword, type, function, key, tag.
    private static let colors: [NSColor] = [
        dynamic(0x6E7781, 0x8B949E), dynamic(0x0A3069, 0xA5D6FF), dynamic(0x0550AE, 0x79C0FF),
        dynamic(0xCF222E, 0xFF7B72), dynamic(0x953800, 0xFFA657), dynamic(0x8250DF, 0xD2A8FF),
        dynamic(0x0550AE, 0x79C0FF), dynamic(0x116329, 0x7EE787),
    ]

    static func color(_ token: Int) -> NSColor? {
        token >= 1 && token <= colors.count ? colors[token - 1] : nil
    }
}
