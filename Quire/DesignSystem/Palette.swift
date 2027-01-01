/// The raw colours, without any UI framework, so their contrast can be tested.
enum Palette {
    static let paper: UInt32 = 0xF6F3EC
    static let ink: UInt32 = 0x16150F
    static let stone: UInt32 = 0x8C877B
    static let hairline: UInt32 = 0xDED9CD
    static let oxblood: UInt32 = 0x6E1F2A

    /// Oxblood itself is 1.7:1 on Ink. This is the same hue at 7:1.
    static let oxbloodDark: UInt32 = 0xD98E96
    /// A large area of the light accent glares at night, so the main button stays deep there.
    static let oxbloodFillDark: UInt32 = 0x86303C
    /// Stone is only 3.2:1 on Paper, so small secondary text uses these.
    static let stoneTextLight: UInt32 = 0x5F5B51
    static let stoneTextDark: UInt32 = 0xB5AFA1
    static let surfaceLight: UInt32 = 0xFFFDF8
    static let surfaceDark: UInt32 = 0x201E17
    static let hairlineDark: UInt32 = 0x3A372E
}
