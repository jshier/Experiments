import Bytes

/// StuffIt's Windows self-extractors (`.exe`, StuffIt 6.5 through 2010): a PE program with the archive appended after
/// its last section (the overlay), at its start or after a 32-byte tag (StuffIt 6.5's and StuffIt 7 for Windows'). Mac
/// self-extractors (`.sea`) need nothing of their own: their data fork is the archive.
enum SelfExtractor {
    /// Where the overlay's tag can end: the archive starts at one of these offsets past the last section.
    static let archiveOffsets = [0, 32]

    /// The archive in a Windows self-extractor `bytes`: from where it starts to the file's end, or `nil` if `bytes`
    /// aren't a PE program with a StuffIt archive (one this reads or another) at its overlay.
    static func archiveRange(_ bytes: RawSpan) -> Range<Int>? {
        guard let overlay = overlayStart(bytes) else { return nil }
        for offset in archiveOffsets where overlay + offset < bytes.byteCount {
            let start = overlay + offset
            let head = bytes.extracting(start...)
            if StuffItArchive.hasMagic(head) || StuffItArchive.otherFormat(head) != nil { return start..<bytes.byteCount }
        }
        return nil
    }

    /// Where a PE program's sections end: the largest end of a section's raw data, or `nil` if `bytes` aren't a PE
    /// program (`MZ`, `PE\0\0` at the offset at 0x3C, a section table that fits).
    static func overlayStart(_ bytes: RawSpan) -> Int? {
        guard bytes.byteCount >= 0x40, BigEndian.u16(bytes, 0) == 0x4D5A else { return nil }
        let pe = Int(little32(bytes, 0x3C))
        guard pe <= bytes.byteCount - 24, little32(bytes, pe) == 0x0000_4550 else { return nil }
        let sections = Int(little16(bytes, pe + 6))
        let table = pe + 24 + Int(little16(bytes, pe + 20))
        guard table + sections * 40 <= bytes.byteCount else { return nil }
        var end = 0
        for index in 0..<sections {
            let section = table + index * 40
            // 32-bit fields: no overflow in an `Int`.
            end = max(end, Int(little32(bytes, section + 20)) + Int(little32(bytes, section + 16)))
        }
        return end > 0 && end < bytes.byteCount ? end : nil
    }

    static func little16(_ bytes: RawSpan, _ offset: Int) -> UInt16 {
        UInt16(BigEndian.byte(bytes, offset)) | UInt16(BigEndian.byte(bytes, offset + 1)) << 8
    }

    static func little32(_ bytes: RawSpan, _ offset: Int) -> UInt32 {
        UInt32(little16(bytes, offset)) | UInt32(little16(bytes, offset + 2)) << 16
    }
}
