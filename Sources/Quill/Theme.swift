import AppKit

@MainActor
enum Theme {
    static func color(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }

    static let paper = color(0xF8FAFC, 0x0E1620)
    static let sheet = color(0xEEF3F9, 0x152130)
    static let ink = color(0x14212F, 0xEAF1F8)
    static let soft = color(0x4C5F73, 0xB3C2D2)
    static let faint = color(0x9FB0C2, 0x52657A)
    static let rule = color(0xDCE5EF, 0x233345)
    static let accent = color(0x396899, 0xB7D6F4)
    static let onAccent = color(0xF8FAFC, 0x0E1620)
    static let red = color(0xB3363F, 0xFF9AA2)
    static let mark = color(0xE2EEFA, 0x1C2E44)
    static let selection = color(0xCFE3F7, 0x27425F)
}
