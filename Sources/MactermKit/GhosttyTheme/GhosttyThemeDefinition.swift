import Foundation

public struct GhosttyThemeDefinition: Sendable, Hashable, Identifiable {
    public var id: String {
        name
    }

    public let name: String
    public let background: String
    public let foreground: String
    public let cursorColor: String?
    public let cursorText: String?
    public let selectionBackground: String?
    public let selectionForeground: String?
    public let palette: [Int: String]

    public init(
        name: String,
        background: String,
        foreground: String,
        cursorColor: String? = nil,
        cursorText: String? = nil,
        selectionBackground: String? = nil,
        selectionForeground: String? = nil,
        palette: [Int: String] = [:]
    ) {
        self.name = name
        self.background = background
        self.foreground = foreground
        self.cursorColor = cursorColor
        self.cursorText = cursorText
        self.selectionBackground = selectionBackground
        self.selectionForeground = selectionForeground
        self.palette = palette
    }

    /// Whether this theme appears to be a dark theme based on background luminance.
    public var isDark: Bool {
        let hex = background.hasPrefix("#") ? background.dropFirst() : background[...]
        guard hex.count >= 6, let rgb = UInt32(hex.prefix(6), radix: 16) else { return true }
        let r = Double((rgb >> 16) & 0xFF)
        let g = Double((rgb >> 8) & 0xFF)
        let b = Double(rgb & 0xFF)
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        return luminance < 128
    }
}

public extension GhosttyThemeDefinition {
    static let gitHub_Dark = GhosttyThemeDefinition(
        name: "GitHub Dark",
        background: "101216",
        foreground: "8b949e",
        cursorColor: "c9d1d9",
        cursorText: "101216",
        selectionBackground: "3b5070",
        selectionForeground: "ffffff",
        palette: [0: "000000", 1: "f78166", 2: "56d364", 3: "e3b341", 4: "6ca4f8", 5: "db61a2", 6: "2b7489", 7: "ffffff", 8: "4d4d4d", 9: "f78166", 10: "56d364", 11: "e3b341", 12: "6ca4f8", 13: "db61a2", 14: "2b7489", 15: "ffffff"]
    )

    static let gitHub_Light = GhosttyThemeDefinition(
        name: "GitHub Light",
        background: "ffffff",
        foreground: "1f2328",
        cursorColor: "0969da",
        cursorText: "3c9cff",
        selectionBackground: "1f2328",
        selectionForeground: "ffffff",
        palette: [0: "24292f", 1: "cf222e", 2: "116329", 3: "4d2d00", 4: "0969da", 5: "8250df", 6: "1b7c83", 7: "6e7781", 8: "57606a", 9: "a40e26", 10: "1a7f37", 11: "633c01", 12: "218bff", 13: "a475f9", 14: "3192aa", 15: "8c959f"]
    )
}
