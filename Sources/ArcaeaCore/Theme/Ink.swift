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
}

public enum JudgmentColors {
    public static let pure: UInt32 = 0xD8B6FF
    public static let far: UInt32 = 0xFFCE91
    public static let lost: UInt32 = 0xFFA5BE
}

public enum RegionColors {
    public static let title: UInt32 = 0x84D7F4
    public static let level: UInt32 = 0xC7AFFF
    public static let score: UInt32 = 0xFFD57A
    public static let far = JudgmentColors.far
    public static let lost = JudgmentColors.lost
}
