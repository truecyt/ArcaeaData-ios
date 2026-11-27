import SwiftUI

/// Dark theme color tokens shared across the app and extensions.
public enum Ink {
    public static let background: UInt32 = 0x101321
    public static let surface: UInt32 = 0x1A2034
    public static let line: UInt32 = 0x36415D
    public static let text: UInt32 = 0xF5F2FF
    public static let muted: UInt32 = 0xB0B9D4
    public static let primary: UInt32 = 0xC5B8FF
    public static let aqua: UInt32 = 0x98E4ED
    public static let dangerText: UInt32 = 0xFFA4BF
    public static let overlayCanvas: UInt32 = 0x0B0E19
    public static let zoomPillBg: UInt32 = 0xD91A2034

    /// Converts an `0xRRGGBB` or `0xAARRGGBB` color token into a SwiftUI `Color`.
    public static func color(_ hex: UInt32) -> Color {
        if hex > 0x00FF_FFFF {
            return argb(hex)
        }
        return rgb(hex)
    }

    /// Converts an `0xRRGGBB` token with an explicit opacity into a SwiftUI `Color`.
    public static func rgb(_ value: UInt32, alpha: Double = 1.0) -> Color {
        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        return Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// Converts an `0xAARRGGBB` token into a SwiftUI `Color`.
    public static func argb(_ value: UInt32) -> Color {
        let alpha = Double((value >> 24) & 0xFF) / 255.0
        return rgb(value & 0x00FF_FFFF, alpha: alpha)
    }
}
