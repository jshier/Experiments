import BytesCompression
import BytesReferenceCodecs

/// Makes the checksums of changed inputs right again, so that what's behind them is read. Written for damaged input: what isn't where it should be is left.
enum Repairs {
    /// zlib's, not ours: ours is among what's tested.
    static func crc32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        UInt32(truncatingIfNeeded: bytes.withUnsafeBufferPointer { CZlib.crc32(0, $0.baseAddress, uInt($0.count)) })
    }

    static func little(_ bytes: [UInt8], _ at: Int, _ width: Int) -> Int? {
        guard at >= 0, at <= bytes.count - width else { return nil }
        let value = (0..<width).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) }
        return Int(exactly: value)
    }

    static func put(_ value: Int, _ width: Int, in bytes: inout [UInt8], _ at: Int) {
        guard at >= 0, at <= bytes.count - width else { return }
        for index in 0..<width { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }

    // MARK: Compressed streams

    static func zlib(_ stream: inout [UInt8]) {
        guard stream.count > 6 else { return }
        stream[0] = stream[0] & 0x70 | 8
        stream[1] = stream[1] & 0xC0
        stream[1] |= UInt8((31 - (Int(stream[0]) << 8 | Int(stream[1])) % 31) % 31)
        let answer = References.zlib(Array(stream[2...]), windowBits: -15)
        guard let bytes = answer.bytes, !answer.isTooLong, let consumed = answer.consumed else { return }
        let sum = UInt32(truncatingIfNeeded: bytes.withUnsafeBufferPointer { CZlib.adler32(1, $0.baseAddress, uInt($0.count)) })
        put(Int(sum.byteSwapped), 4, in: &stream, 2 + consumed)
    }

    /// A member without optional fields.
    static func gzip(_ stream: inout [UInt8]) {
        guard stream.count > 18, stream[0] == 0x1F, stream[1] == 0x8B, stream[3] == 0 else { return }
        let answer = References.zlib(Array(stream[10...]), windowBits: -15)
        guard let bytes = answer.bytes, !answer.isTooLong, let consumed = answer.consumed else { return }
        put(Int(crc32(bytes[...])), 4, in: &stream, 10 + consumed)
        put(bytes.count, 4, in: &stream, 14 + consumed)
    }

    /// The headers' checksums. (The data's isn't: some seeds have none.)
    static func xz(_ stream: inout [UInt8]) {
        guard stream.count >= 32 else { return }
        put(Int(crc32(stream[6..<8])), 4, in: &stream, 8)
        let headerEnd = 12 + (Int(stream[12]) + 1) * 4
        if stream[12] != 0, headerEnd <= stream.count { put(Int(crc32(stream[12..<(headerEnd - 4)])), 4, in: &stream, headerEnd - 4) }
        let footer = stream.count - 12
        guard let backward = little(stream, footer + 4, 4) else { return }
        let index = footer - (backward + 1) * 4
        if index >= 12, index < footer - 4 { put(Int(crc32(stream[index..<(footer - 4)])), 4, in: &stream, footer - 4) }
        put(Int(crc32(stream[(footer + 4)..<(footer + 10)])), 4, in: &stream, footer)
    }

    static func lzipMember(_ lzma: [UInt8], of data: [UInt8]) -> [UInt8] {
        var member = Array("LZIP".utf8) + [1, 16] + lzma + [UInt8](repeating: 0, count: 20)
        put(Int(crc32(data[...])), 4, in: &member, member.count - 20)
        put(data.count, 8, in: &member, member.count - 16)
        put(member.count, 8, in: &member, member.count - 8)
        return member
    }

    /// LZ4 frames of one block: without and with the size of their contents.
    static func lz4Frames(of block: [UInt8], size: Int) -> [[UInt8]] {
        [false, true].map { hasSize in
            var frame: [UInt8] = [0x04, 0x22, 0x4D, 0x18, hasSize ? 0x68 : 0x60, 0x40]
            if hasSize { frame += (0..<8).map { UInt8(truncatingIfNeeded: size >> (8 * $0)) } }
            frame.append(0)
            frame += (0..<4).map { UInt8(truncatingIfNeeded: block.count >> (8 * $0)) } + block + [0, 0, 0, 0]
            lz4Frame(&frame)
            return frame
        }
    }

    /// The header's checksum: a byte of its XXH32.
    static func lz4Frame(_ stream: inout [UInt8]) {
        guard stream.count > 7 else { return }
        let count = 2 + (stream[4] & 8 != 0 ? 8 : 0) + (stream[4] & 1 != 0 ? 4 : 0)
        guard stream.count > 4 + count else { return }
        stream[4 + count] = UInt8(truncatingIfNeeded: XXHash32.hash(stream.span.bytes.extracting(4..<(4 + count))) >> 8)
    }

    // MARK: Files

    static func png(_ file: inout [UInt8]) {
        var at = 8
        while at + 12 <= file.count {
            let count = (0..<4).reduce(0) { $0 << 8 | Int(file[at + $1]) }
            guard count <= file.count - at - 12 else { return }
            put(Int(crc32(file[(at + 4)..<(at + 8 + count)]).byteSwapped), 4, in: &file, at + 8 + count)
            at += 12 + count
        }
    }

    /// By what it begins with.
    static func archive(_ file: inout [UInt8]) {
        if file.starts(with: Array("7z\u{BC}\u{AF}\u{27}\u{1C}".unicodeScalars.map { UInt8($0.value) })) {
            sevenZip(&file)
        } else if file.starts(with: Array("Rar!".utf8)) {
            if file.count > 8, file[6] == 1 { rar5(&file) } else { rar4(&file) }
        } else if file.starts(with: Array("PK".utf8)) {
            zip(&file)
        } else if file.starts(with: Array("MSCF".utf8)) {
            cabinet(&file)
        } else if file.starts(with: [0x78, 0x9F, 0x3E, 0x22]) {
            tnef(&file)
        } else if file.starts(with: [0x1F, 0x8B]) {
            gzip(&file)
        } else if file.starts(with: [0xFD, 0x37, 0x7A]) {
            xz(&file)
        } else if file.count > 512, file[257..<262].elementsEqual("ustar".utf8) {
            tar(&file)
        } else if file.count > 24, file[2] == UInt8(ascii: "-"), file[6] == UInt8(ascii: "-") {
            lha(&file)
        }
    }

    private static func sevenZip(_ file: inout [UInt8]) {
        guard file.count > 32, let offset = little(file, 12, 8), let size = little(file, 20, 8) else { return }
        if offset <= file.count - 32, size <= file.count - 32 - offset { put(Int(crc32(file[(32 + offset)..<(32 + offset + size)])), 4, in: &file, 28) }
        put(Int(crc32(file[12..<32])), 4, in: &file, 8)
    }

    private static func rar5(_ file: inout [UInt8]) {
        func number(_ at: inout Int) -> Int? {
            var value = 0
            for shift in stride(from: 0, to: 56, by: 7) {
                guard at < file.count else { return nil }
                let byte = file[at]
                at += 1
                value |= Int(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
            }
            return nil
        }
        var at = 8
        while at + 7 < file.count {
            var place = at + 4
            guard let size = number(&place), size > 0, size <= file.count - place else { return }
            let end = place + size
            put(Int(crc32(file[(at + 4)..<end])), 4, in: &file, at)
            guard number(&place) != nil, let flags = number(&place), flags & 1 == 0 || number(&place) != nil, let data = flags & 2 == 0 ? 0 : number(&place), data <= file.count - end else { return }
            at = end + data
        }
    }

    private static func rar4(_ file: inout [UInt8]) {
        var at = 7
        while at + 7 <= file.count {
            guard let flags = little(file, at + 3, 2), let size = little(file, at + 5, 2), size >= 7, size <= file.count - at else { return }
            put(Int(crc32(file[(at + 2)..<(at + size)]) & 0xFFFF), 2, in: &file, at)
            let isLong = flags & 0x8000 != 0 || file[at + 2] == 0x74
            guard let data = isLong ? little(file, at + 7, 4) : 0, data <= file.count - at - size else { return }
            at += size + data
        }
    }

    /// Not checksums: where the directory and the entries are, which any byte put in or taken out moves.
    private static func zip(_ file: inout [UInt8]) {
        var locals: [Int] = [], centrals: [Int] = [], end: Int?
        var at = 0
        while at + 4 <= file.count {
            if file[at] == 0x50, file[at + 1] == 0x4B {
                switch (file[at + 2], file[at + 3]) {
                case (3, 4): locals.append(at)
                case (1, 2): centrals.append(at)
                case (5, 6): end = at
                default: break
                }
            }
            at += 1
        }
        guard let end, let first = centrals.first, first < end else { return }
        for (central, local) in Swift.zip(centrals, locals) { put(local, 4, in: &file, central + 42) }
        put(centrals.count, 2, in: &file, end + 8)
        put(centrals.count, 2, in: &file, end + 10)
        put(end - first, 4, in: &file, end + 12)
        put(first, 4, in: &file, end + 16)
    }

    /// A block's checksum of 0 is none.
    private static func cabinet(_ file: inout [UInt8]) {
        guard file.count > 44, let folders = little(file, 26, 2), let flags = little(file, 30, 2) else { return }
        var at = 36, folderReserve = 0, dataReserve = 0
        if flags & 4 != 0 {
            guard let header = little(file, 36, 2) else { return }
            (folderReserve, dataReserve) = (Int(file[38]), Int(file[39]))
            at = 40 + header
        }
        for _ in 0..<(flags & 1 != 0 ? 2 : 0) + (flags & 2 != 0 ? 2 : 0) {
            while at < file.count, file[at] != 0 { at += 1 }
            at += 1
        }
        for folder in 0..<min(folders, 64) {
            guard var data = little(file, at + folder * (8 + folderReserve), 4), let count = little(file, at + folder * (8 + folderReserve) + 4, 2) else { return }
            for _ in 0..<count {
                guard let size = little(file, data + 4, 2) else { break }
                put(0, 4, in: &file, data)
                data += 8 + dataReserve + size
            }
        }
    }

    private static func tnef(_ file: inout [UInt8]) {
        var at = 6
        while let size = little(file, at + 5, 4), size <= file.count - at - 11 {
            put(file[(at + 9)..<(at + 9 + size)].reduce(0) { ($0 + Int($1)) & 0xFFFF }, 2, in: &file, at + 9 + size)
            at += 11 + size
        }
    }

    private static func tar(_ file: inout [UInt8]) {
        var at = 0
        while at + 512 <= file.count {
            guard file[(at + 257)..<(at + 262)].elementsEqual("ustar".utf8) else { return }
            let sum = file[at..<(at + 512)].enumerated().reduce(0) { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) }
            let digits = Array(String(sum, radix: 8).utf8)
            file.replaceSubrange((at + 148)..<(at + 156), with: [UInt8](repeating: 0x30, count: 6 - digits.count) + digits + [0, 0x20])
            let size = file[(at + 124)..<(at + 135)].reduce(0) { $0 << 3 | Int($1 & 7) }
            at += 512 + (size + 511) / 512 * 512
        }
    }

    /// Levels 0 and 1, whose headers have a sum.
    private static func lha(_ file: inout [UInt8]) {
        var at = 0
        while at + 22 < file.count, file[at] != 0, file[at + 20] < 2 {
            let size = Int(file[at])
            guard size <= file.count - at - 2, let data = little(file, at + 7, 4) else { return }
            file[at + 1] = file[(at + 2)..<(at + 2 + size)].reduce(0, &+)
            guard data <= file.count - at - 2 - size else { return }
            at += 2 + size + data
        }
    }
}
