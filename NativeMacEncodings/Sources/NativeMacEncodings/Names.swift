import Bytes

/// File names as the formats store them, made into one path component as Archive Utility (through Apple's `macbinary`,
/// `binhex`, and `applesingle` tools) writes them.
enum Names {
    /// The longest name written, in UTF-8 bytes: `NAME_MAX`.
    static let maximumByteCount = 255

    /// A Mac name (Mac Roman, as MacBinary, BinHex, and AppleSingle store it) as one component in UTF-8, decomposed as
    /// Apple's tools and unar write it (`é` as `e` and U+0301: Mac Roman's NFD), `/` as `:` (the Finder shows a `:` in
    /// a file system name as `/`), cut at the first NUL (as Apple's tools cut it).
    ///
    /// - Returns: The name, or `nil` if nothing usable is left (empty, `.`, `..`): the caller names the file another way.
    static func macRoman(_ stored: RawSpan) -> String? {
        var utf8: [UInt8] = []
        utf8.reserveCapacity(stored.byteCount * 3)
        for index in 0..<stored.byteCount {
            let byte = stored.load(fromByteOffset: index, as: UInt8.self)
            if byte == 0 { break }
            if byte < 0x80 {
                utf8.append(byte == 0x2F ? 0x3A : byte)
                continue
            }
            // Up to 3 bytes, the length in the top byte's place: `count << 24 | b0 << 16 | b1 << 8 | b2`.
            let entry = Self.upperHalf[Int(byte &- 0x80)]
            let count = Int(entry &>> 24)
            for position in 0..<count {
                utf8.append(UInt8(truncatingIfNeeded: entry &>> (16 &- 8 &* UInt32(position))))
            }
        }
        return component(utf8)
    }

    /// A uuencoded file's name (the rest of its `begin` line: any bytes) as one component: its last path component (so
    /// `../../etc/passwd` is `passwd`, `/tmp/a` is `a`), cut at the first NUL, invalid UTF-8 repaired.
    ///
    /// - Returns: The name, or `nil` if nothing usable is left.
    static func lastComponent(_ stored: RawSpan) -> String? {
        var end = stored.byteCount
        if let nul = stored.firstByteOffset(where: { $0.matching(0) }) { end = nul }
        // Trailing slashes don't make a component.
        while end > 0, stored.load(fromByteOffset: end &- 1, as: UInt8.self) == 0x2F {
            end &-= 1
        }
        var start = end
        while start > 0, stored.load(fromByteOffset: start &- 1, as: UInt8.self) != 0x2F {
            start &-= 1
        }
        // Repaired: APFS refuses names that aren't UTF-8.
        let name = String(decoding: stored.extracting(start..<end), as: UTF8.self)
        return component(Array(name.utf8))
    }

    /// `utf8` as one component: `nil` for empty, `.`, `..`; cut to ``maximumByteCount`` at a character boundary.
    static func component(_ utf8: [UInt8]) -> String? {
        var bytes = utf8
        if bytes.count > maximumByteCount {
            var end = maximumByteCount
            // Back to a character's first byte (not a continuation byte, 10xxxxxx).
            while end > 0, bytes[end] & 0xC0 == 0x80 {
                end -= 1
            }
            bytes.removeSubrange(end...)
        }
        if bytes.isEmpty || bytes == [0x2E] || bytes == [0x2E, 0x2E] { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The name for a file whose own name isn't usable, or for a uuencoded file named as Archive Utility names one: the
    /// encoded file's name less its extension (`notes.hqx` → `notes`), or the whole name if it has none.
    static func fallback(archiveName: String) -> String {
        var name = Substring(archiveName)
        if let dot = name.lastIndex(of: "."), dot != name.startIndex { name = name[..<dot] }
        return component(Array(name.utf8)) ?? "Untitled"
    }

    /// Mac Roman's characters 0x80–0xFF as NFD UTF-8: each `length << 24` then up to three bytes, high to low. (From
    /// Perl's `Encode` and `Unicode::Normalize`; 0xDB is the euro sign, as in Mac OS 8.5 and later, and 0xF0 Apple's
    /// logo, U+F8FF.)
    static let upperHalf: InlineArray<128, UInt32> = [
        0x0341_CC88, 0x0341_CC8A, 0x0343_CCA7, 0x0345_CC81, 0x034E_CC83, 0x034F_CC88, 0x0355_CC88, 0x0361_CC81, // 80–87
        0x0361_CC80, 0x0361_CC82, 0x0361_CC88, 0x0361_CC83, 0x0361_CC8A, 0x0363_CCA7, 0x0365_CC81, 0x0365_CC80, // 88–8F
        0x0365_CC82, 0x0365_CC88, 0x0369_CC81, 0x0369_CC80, 0x0369_CC82, 0x0369_CC88, 0x036E_CC83, 0x036F_CC81, // 90–97
        0x036F_CC80, 0x036F_CC82, 0x036F_CC88, 0x036F_CC83, 0x0375_CC81, 0x0375_CC80, 0x0375_CC82, 0x0375_CC88, // 98–9F
        0x03E2_80A0, 0x02C2_B000, 0x02C2_A200, 0x02C2_A300, 0x02C2_A700, 0x03E2_80A2, 0x02C2_B600, 0x02C3_9F00, // A0–A7
        0x02C2_AE00, 0x02C2_A900, 0x03E2_84A2, 0x02C2_B400, 0x02C2_A800, 0x033D_CCB8, 0x02C3_8600, 0x02C3_9800, // A8–AF
        0x03E2_889E, 0x02C2_B100, 0x03E2_89A4, 0x03E2_89A5, 0x02C2_A500, 0x02C2_B500, 0x03E2_8882, 0x03E2_8891, // B0–B7
        0x03E2_888F, 0x02CF_8000, 0x03E2_88AB, 0x02C2_AA00, 0x02C2_BA00, 0x02CE_A900, 0x02C3_A600, 0x02C3_B800, // B8–BF
        0x02C2_BF00, 0x02C2_A100, 0x02C2_AC00, 0x03E2_889A, 0x02C6_9200, 0x03E2_8988, 0x03E2_8886, 0x02C2_AB00, // C0–C7
        0x02C2_BB00, 0x03E2_80A6, 0x02C2_A000, 0x0341_CC80, 0x0341_CC83, 0x034F_CC83, 0x02C5_9200, 0x02C5_9300, // C8–CF
        0x03E2_8093, 0x03E2_8094, 0x03E2_809C, 0x03E2_809D, 0x03E2_8098, 0x03E2_8099, 0x02C3_B700, 0x03E2_978A, // D0–D7
        0x0379_CC88, 0x0359_CC88, 0x03E2_8184, 0x03E2_82AC, 0x03E2_80B9, 0x03E2_80BA, 0x03EF_AC81, 0x03EF_AC82, // D8–DF
        0x03E2_80A1, 0x02C2_B700, 0x03E2_809A, 0x03E2_809E, 0x03E2_80B0, 0x0341_CC82, 0x0345_CC82, 0x0341_CC81, // E0–E7
        0x0345_CC88, 0x0345_CC80, 0x0349_CC81, 0x0349_CC82, 0x0349_CC88, 0x0349_CC80, 0x034F_CC81, 0x034F_CC82, // E8–EF
        0x03EF_A3BF, 0x034F_CC80, 0x0355_CC81, 0x0355_CC82, 0x0355_CC80, 0x02C4_B100, 0x02CB_8600, 0x02CB_9C00, // F0–F7
        0x02C2_AF00, 0x02CB_9800, 0x02CB_9900, 0x02CB_9A00, 0x02C2_B800, 0x02CB_9D00, 0x02CB_9B00, 0x02CB_8700, // F8–FF
    ]
}
