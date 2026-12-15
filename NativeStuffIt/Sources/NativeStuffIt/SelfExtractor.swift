import Bytes
import BytesMacros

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
        guard bytes.byteCount >= 0x40, bytes.hasPrefix(Byte2(ascii: "MZ")),
              let pe = try? bytes.read(Byte4.self, .littleEndian, at: 0x3C),
              let header = try? bytes.read(FileHeader.self, at: pe) else { return nil }
        let table = Int(pe) + FileHeader.byteCount + header.optionalHeaderSize
        guard table + header.sectionCount * SectionHeader.byteCount <= bytes.byteCount else { return nil }
        var end = 0
        for index in 0..<header.sectionCount {
            guard let section = try? bytes.read(SectionHeader.self, at: table + index * SectionHeader.byteCount) else { return nil }
            // 32-bit fields: no overflow in an `Int`.
            end = max(end, section.rawDataOffset + section.rawDataSize)
        }
        return end > 0 && end < bytes.byteCount ? end : nil
    }

    /// The PE signature and COFF file header.
    @BinaryRecord(.littleEndian)
    struct FileHeader {
        @Magic(ascii: "PE\0\0") var signature: Magic
        var machine: Padding<Byte2>
        @Field(Byte2.self) var sectionCount: Int
        var timeDateStamp: Padding<Byte4>
        var symbolTable: Padding<Byte4>
        var symbolCount: Padding<Byte4>
        @Field(Byte2.self) var optionalHeaderSize: Int
        var characteristics: Padding<Byte2>
    }

    /// A section table entry.
    @BinaryRecord(.littleEndian)
    struct SectionHeader {
        var name: Padding<Byte8>
        var virtualSize: Padding<Byte4>
        var virtualAddress: Padding<Byte4>
        @Field(Byte4.self) var rawDataSize: Int
        @Field(Byte4.self) var rawDataOffset: Int
        var rest: Padding<Byte16>
    }
}
