import ArcaeaCore
import SwiftUI

extension Ink {
    /// Converts an `0xRRGGBB` or `0xAARRGGBB` color token into a SwiftUI `Color`.
    static func color(_ hex: UInt32) -> Color {
        if hex > 0x00FF_FFFF {
            return argb(hex)
        }
        return rgb(hex)
    }

    /// Converts an `0xRRGGBB` token with an explicit opacity into a SwiftUI `Color`.
    static func rgb(_ value: UInt32, alpha: Double = 1.0) -> Color {
        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        return Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// Converts an `0xAARRGGBB` token into a SwiftUI `Color`.
    static func argb(_ value: UInt32) -> Color {
        let alpha = Double((value >> 24) & 0xFF) / 255.0
        return rgb(value & 0x00FF_FFFF, alpha: alpha)
    }
}
