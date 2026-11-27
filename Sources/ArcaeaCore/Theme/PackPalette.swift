public enum PackPalette {
    private static let palettes: [(gradientHex: UInt32, accentHex: UInt32)] = [
        (0x34255A, 0xC4ABFF),
        (0x1F4664, 0x85DCFF),
        (0x572B50, 0xFFADD2),
        (0x215055, 0x95E4CE),
        (0x53364A, 0xE8B3A1),
        (0x2D3965, 0xB1B9FF),
    ]

    public static func colors(for pack: String) -> (gradientHex: UInt32, accentHex: UInt32) {
        let hash = pack.utf16.reduce(Int32(0)) { 31 &* $0 &+ Int32($1) }
        let count = Int32(palettes.count)
        let index = (hash % count + count) % count
        return palettes[Int(index)]
    }
}
