public import Bytes
import BytesMacros

/// A Windows program (a PE file) as archives hide in them: self-extractors put theirs after the program's last section (the
/// overlay), or in a resource (Microsoft's IExpress keeps a cabinet in one named `CABINET`).
///
/// Everything read is bounds-checked; what doesn't fit is as if it weren't there.
public struct PortableExecutable: ~Escapable {
    private let bytes: RawSpan
    private let sections: Range<Int>
    /// Where the resource directory is in the program's address space (0: none).
    private let resourceAddress: Int

    /// Reads the headers, or `nil` if `bytes` aren't a PE program: `MZ`, `PE\0\0` at the offset at 0x3C, a section table that fits.
    @_lifetime(copy bytes)
    public init?(_ bytes: RawSpan) {
        guard bytes.byteCount >= 0x40, bytes.hasPrefix(Byte2(ascii: "MZ")),
              let start = try? bytes.read(Byte4.self, .littleEndian, at: 0x3C),
              let header = try? bytes.read(FileHeader.self, at: start) else { return nil }
        let optional = Int(start) + FileHeader.byteCount, table = optional + header.optionalHeaderSize
        guard table + header.sectionCount * SectionHeader.byteCount <= bytes.byteCount else { return nil }
        self.bytes = bytes
        sections = table..<(table + header.sectionCount * SectionHeader.byteCount)
        // The data directories follow the optional header's fields, 96 bytes of them (PE32) or 112 (PE32+): the third is the
        // resources'.
        let directories = (try? bytes.read(Byte2.self, .littleEndian, at: optional)) == 0x20B ? 112 : 96
        if directories + 24 <= header.optionalHeaderSize, let address = try? bytes.read(Byte4.self, .littleEndian, at: optional + directories + 16) {
            resourceAddress = Int(address)
        } else {
            resourceAddress = 0
        }
    }

    private func section(_ index: Int) -> SectionHeader? {
        try? bytes.read(SectionHeader.self, at: sections.lowerBound + index * SectionHeader.byteCount)
    }

    private var sectionCount: Int { sections.count / SectionHeader.byteCount }

    /// Where the program's sections end: the largest end of a section's data in the file, or `nil` when nothing follows it.
    public var overlayStart: Int? {
        var end = 0
        for index in 0..<sectionCount {
            guard let section = section(index) else { return nil }
            // 32-bit fields: no overflow in an `Int`.
            end = max(end, section.rawDataOffset + section.rawDataSize)
        }
        return end > 0 && end < bytes.byteCount ? end : nil
    }

    /// Where the raw data (`RT_RCDATA`) resource named `name` is in the file (its first language's), or `nil`.
    ///
    /// - Parameter name: ASCII; resources' names are compared as Windows does, without case.
    public func rawDataResource(named name: String) -> Range<Int>? {
        guard resourceAddress > 0, let root = fileOffset(of: resourceAddress) else { return nil }
        let rawData = 10
        guard let names = entry(in: root, at: 0, where: { $0 == rawData }), names.isDirectory,
              let languages = entry(in: root, at: names.offset, where: { isName(at: root, $0, name) }), languages.isDirectory,
              let data = entry(in: root, at: languages.offset, where: { _ in true }), !data.isDirectory,
              let address = try? bytes.read(Byte4.self, .littleEndian, at: root + data.offset),
              let size = try? bytes.read(Byte4.self, .littleEndian, at: root + data.offset + 4),
              let start = fileOffset(of: Int(address)), start + Int(size) <= bytes.byteCount else { return nil }
        return start..<(start + Int(size))
    }

    /// The first entry of the resource directory at `offset` past `root` whose identifier `matches`: what it leads to.
    private func entry(in root: Int, at offset: Int, where matches: (Int) -> Bool) -> (offset: Int, isDirectory: Bool)? {
        let start = root + offset
        guard let named = try? bytes.read(Byte2.self, .littleEndian, at: start + 12),
              let numbered = try? bytes.read(Byte2.self, .littleEndian, at: start + 14) else { return nil }
        for index in 0..<(Int(named) + Int(numbered)) {
            guard let identifier = try? bytes.read(Byte4.self, .littleEndian, at: start + 16 + 8 * index),
                  let target = try? bytes.read(Byte4.self, .littleEndian, at: start + 20 + 8 * index) else { return nil }
            if matches(Int(identifier)) { return (Int(target & 0x7FFF_FFFF), target & 0x8000_0000 != 0) }
        }
        return nil
    }

    /// Whether `identifier` is a name (its high bit set, the rest where it is: a count, then UTF-16) equal to `name`.
    private func isName(at root: Int, _ identifier: Int, _ name: String) -> Bool {
        guard identifier & 0x8000_0000 != 0 else { return false }
        let start = root + identifier & 0x7FFF_FFFF
        guard let count = try? bytes.read(Byte2.self, .littleEndian, at: start), Int(count) == name.utf8.count else { return false }
        for (index, character) in name.utf8.enumerated() {
            guard let unit = try? bytes.read(Byte2.self, .littleEndian, at: start + 2 + 2 * index) else { return false }
            let isLetter = (0x61...0x7A).contains(character | 0x20)
            guard isLetter ? unit | 0x20 == UInt16(character) | 0x20 : unit == UInt16(character) else { return false }
        }
        return true
    }

    /// Where the program's address `address` is in the file, or `nil` if no section's data holds it.
    private func fileOffset(of address: Int) -> Int? {
        for index in 0..<sectionCount {
            guard let section = section(index) else { return nil }
            let offset = address - section.virtualAddress
            if offset >= 0, offset < section.rawDataSize { return section.rawDataOffset + offset }
        }
        return nil
    }

    /// The PE signature and COFF file header.
    @BinaryRecord(.littleEndian)
    struct FileHeader {
        @Magic(ascii: "PE\0\0") var signature: Magic
        var machine: Padding<2>
        @Field(Byte2.self) var sectionCount: Int
        var timeDateStamp: Padding<4>
        var symbolTable: Padding<4>
        var symbolCount: Padding<4>
        @Field(Byte2.self) var optionalHeaderSize: Int
        var characteristics: Padding<2>
    }

    /// A section table entry.
    @BinaryRecord(.littleEndian)
    struct SectionHeader {
        var name: Padding<8>
        var virtualSize: Padding<4>
        @Field(Byte4.self) var virtualAddress: Int
        @Field(Byte4.self) var rawDataSize: Int
        @Field(Byte4.self) var rawDataOffset: Int
        var rest: Padding<16>
    }
}
