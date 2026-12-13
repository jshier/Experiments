import Disk

/// The Finder flags Apple's tools keep when they decode (measured bit by bit, macOS 27.2).
extension FinderInfo {
    /// The Finder flags Apple's `binhex` and `applesingle` keep when they decode (Archive Utility runs them): the label
    /// color, `kIsShared`, `kHasCustomIcon`, `kIsStationery`, `kHasBundle`, `kIsAlias`. `kIsOnDesk`, `kHasBeenInited`,
    /// `kNameLocked`, `kIsInvisible`, and the reserved bits are cleared.
    static let keptFlags: UInt16 = 0xAC4E
    /// The Finder flags Apple's `macbinary` keeps: the whole low byte (`kIsOnDesk`, the color, `kIsShared`, …), bit 9,
    /// `kHasCustomIcon`, `kIsStationery`, `kIsInvisible`; `kHasBeenInited`, `kNameLocked`, `kHasBundle`, and `kIsAlias`
    /// are cleared.
    static let macBinaryKeptFlags: UInt16 = 0x4EFF
    /// The extended flags byte (`FXInfo` offset 8) keeps only 0x04 in both tools.
    static let keptExtendedFlags: UInt8 = 0x04

    /// The bytes as the `FInfo` and `FXInfo` records Apple's tools write from AppleSingle's Finder info entry: flags
    /// masked, `FXInfo`'s extended flags masked and its comment ID cleared, the rest as stored.
    mutating func maskForAppleSingle() {
        flags &= Self.keptFlags
        extendedInfo[8] &= Self.keptExtendedFlags
        extendedInfo[12] = 0
        extendedInfo[13] = 0
    }
}
