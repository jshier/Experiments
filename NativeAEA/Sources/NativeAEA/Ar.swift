import Bytes
import BytesCompressionAsync
import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// `ar` (the common format, as `.a` libraries and `.deb` packages hold it): the 8-byte magic, then for each member a
// 60-byte header of space-padded ASCII fields, its bytes, and a `\n` pad when their count is odd.
//
//     name 16 | mtime 12 | uid 6 | gid 6 | mode 8 (octal) | size 10 | "`\n"
//
// Long names: BSD's `#1/LENGTH`, the name before the data and counted in the size (NUL-padded); GNU's `/OFFSET` into a
// `//` member of names ending `/\n`, before the members that use it (GNU short names end with `/`). Symbol tables (`/`,
// `/SYM64/`, `__.SYMDEF…`) and the name table are not members to extract. A thin archive (`!<thin>`) holds only names
// of files elsewhere: unsupported.

enum Ar {
    static let magic = Byte8(ascii: "!<arch>\n")
    static let thinMagic = Byte8(ascii: "!<thin>\n")
    static let magicSize = 8
    static let headerSize = 60
    /// The largest GNU name table held.
    static let maximumNameTable = 16 << 20
    /// The longest member name.
    static let maximumName = Int(PATH_MAX)

    /// What a header's name field says.
    enum Name: Equatable {
        /// The name itself: `count` bytes of the field (a GNU `/` terminator dropped).
        case short(count: Int)
        /// BSD: the name is the first `length` bytes of the member's data.
        case bsd(length: Int)
        /// GNU: the name starts at `offset` in the `//` table.
        case gnu(offset: Int)
        /// The `//` table.
        case nameTable
        case symbolTable
    }

    struct Header {
        var name: Name
        var modificationTime = 0
        var mode = 0
        var size = 0
    }

    /// Parses the 60 header bytes that start `bytes`. Blank numbers (GNU's special members) are 0.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)``.
    static func parseHeader(_ bytes: RawSpan) throws(AEAError) -> Header {
        guard bytes.byte(at: 58) == 0x60, bytes.byte(at: 59) == 0x0A else { throw .invalidArchive("an ar header without its terminator") }
        // The number in the `width` bytes at `start`: digits, then spaces.
        func number(_ start: Int, _ width: Int, radix: Int) throws(AEAError) -> Int {
            var value = 0, index = start
            while index < start + width {
                let digit = Int(bytes.byte(at: index)) - 0x30
                guard digit >= 0, digit < radix else { break }
                // At most 15 decimal digits (a `/N` name's offset): no overflow.
                value = value * radix + digit
                index += 1
            }
            while index < start + width {
                guard bytes.byte(at: index) == 0x20 else { throw .invalidArchive("an ar header field that isn't a number") }
                index += 1
            }
            return value
        }
        var count = 16
        while count > 0, bytes.byte(at: count - 1) == 0x20 {
            count -= 1
        }
        guard count > 0 else { throw .invalidArchive("an ar member without a name") }
        let name: Name
        if bytes.byte(at: 0) == 0x2F {
            // `/<ECSYMBOLS>/`, `/<HYBRIDMAP>/`: an ARM64EC import library's further tables (`llvm-lib`, `lib.exe`).
            if count == 1 || bytes.extracting(0..<count).hasPrefix(Byte7(ascii: "/SYM64/"))
                || (count > 3 && bytes.byte(at: 1) == 0x3C && bytes.byte(at: count - 1) == 0x2F) {
                name = .symbolTable
            } else if count == 2, bytes.byte(at: 1) == 0x2F {
                name = .nameTable
            } else {
                name = try .gnu(offset: number(1, 15, radix: 10))
            }
        } else if count > 3, bytes.extracting(0..<3).hasPrefix(Byte3(ascii: "#1/")) {
            name = try .bsd(length: number(3, 13, radix: 10))
        } else {
            if bytes.byte(at: count - 1) == 0x2F { count -= 1 }
            guard count > 0 else { throw .invalidArchive("an ar member without a name") }
            name = .short(count: count)
        }
        var header = Header(name: name)
        header.modificationTime = try number(16, 12, radix: 10)
        header.mode = try number(40, 8, radix: 8)
        header.size = try number(48, 10, radix: 10)
        return header
    }

    /// Whether `name` is a BSD symbol table's (`__.SYMDEF`, `__.SYMDEF SORTED`, their `_64` forms).
    static func isSymbolTable(_ name: RawSpan) -> Bool {
        guard name.byteCount >= 9, name.extracting(0..<9).hasPrefix(Byte9(ascii: "__.SYMDEF")) else { return false }
        let rest = name.extracting(9..<name.byteCount)
        return ["", " SORTED", "_64", "_64 SORTED"].contains { suffix in
            rest.byteCount == suffix.utf8.count && zip(0..<rest.byteCount, suffix.utf8).allSatisfy { rest.byte(at: $0) == $1 }
        }
    }

    /// A member found by positioned reads (a `.deb`'s): its short name and its data's range in the file.
    struct Member {
        var name: [UInt8]
        var data: Range<Int>
    }

    /// The members of the archive in `file`, up to and including the first one `isLast` accepts: a header read each.
    /// Names must be short ones (a `.deb`'s are).
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` for another format or a malformed header, ``AEAError/truncated``.
    static func members(of file: InputFile, through isLast: (Member) throws(AEAError) -> Bool) throws(AEAError) -> [Member] {
        let head = try AEAArchive.read(file, at: 0, count: min(file.count, magicSize))
        guard head.count == magicSize, head.span.bytes.hasPrefix(magic) else { throw .invalidArchive("not an ar archive") }
        var members: [Member] = []
        var bytes = [UInt8](repeating: 0, count: headerSize)
        var offset = magicSize
        while offset < file.count {
            guard file.count - offset >= headerSize else { throw .truncated }
            try AEAArchive.read(file, at: offset, into: &bytes)
            let header = try parseHeader(bytes.span.bytes)
            offset += headerSize
            guard case let .short(count) = header.name else { throw .invalidArchive("a package member with a long or special name") }
            guard header.size <= file.count - offset else { throw .truncated }
            let member = Member(name: Array(bytes[0..<count]), data: offset..<(offset + header.size))
            members.append(member)
            if try isLast(member) { break }
            guard members.count < 1 << 10 else { throw .invalidArchive("a package of more than 1,024 members") }
            offset += header.size + (header.size & 1)
        }
        return members
    }
}

/// Walks an `ar` stream, routing its members to an ``ArchiveSink`` as Apple Archive entries (regular files). Headers
/// and names are gathered into one reused buffer, which the sink's header spans are of; contents are never copied.
/// Offsets reported (``ArchiveSink/entryStarts(at:)``) are of each member's header.
struct ArWalker: StreamWalker {
    private enum Phase {
        case magic
        case header
        /// BSD: the name before the data.
        case longName
        /// The `//` table.
        case table
        /// A member's bytes, given to the sink.
        case data
        /// A symbol table, passed over.
        case skip
        /// The byte after a member of odd size.
        case pad
    }

    nonisolated(nonsending) func walk<Sink: ArchiveSink & ~Copyable>(_ source: any ChunkSource, into sink: inout Sink) async throws(AEAError) {
        let pool = source.pool
        var phase = Phase.magic
        // The bytes a gathering phase needs, or those left of a data or skip phase.
        var need = Ar.magicSize
        // The current header, then its name (the sink's `header` span).
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Ar.headerSize + 256)
        var table: [UInt8] = []
        var header = Ar.Header(name: .symbolTable)
        var position = 0 // In the stream.
        var headerStart = 0
        var dataCount = 0
        var pad = false
        while let chunk = try await source.nextBlock() {
            let buffer = chunk.buffer.index, segment = chunk.index
            let size = chunk.rawSize
            var offset = 0
            // A pass with nothing left of the chunk still ends an empty member.
            while offset < size || need == 0 {
                switch phase {
                case .magic, .header, .longName, .table:
                    let take = min(need, size - offset)
                    if take > 0 {
                        let piece = pool.bytes(buffer, at: offset, count: take)
                        if phase == .table { table.append(copying: piece) } else { bytes.append(copying: piece) }
                        offset += take
                        position += take
                        need -= take
                    }
                    guard need == 0 else { continue }
                case .data:
                    let take = min(need, size - offset)
                    if take > 0 {
                        try await sink.data(
                            pool.bytes(buffer, at: offset, count: take), offset: offset, fileOffset: dataCount - need, buffer: buffer,
                            segment: segment
                        )
                        offset += take
                        position += take
                        need -= take
                    }
                    guard need == 0 else { continue }
                    try await sink.endEntry()
                case .skip, .pad:
                    let take = min(need, size - offset)
                    offset += take
                    position += take
                    need -= take
                    guard need == 0 else { continue }
                }
                // The phase is complete: what follows it.
                var name: Range<Int>?
                switch phase {
                case .magic:
                    guard bytes.span.bytes.hasPrefix(Ar.magic) else { throw .invalidArchive("not an ar archive") }
                case .header:
                    header = try Ar.parseHeader(bytes.span.bytes)
                    pad = header.size & 1 != 0
                    switch header.name {
                    case .symbolTable:
                        phase = .skip
                        need = header.size
                        continue
                    case .nameTable:
                        guard header.size <= Ar.maximumNameTable, table.isEmpty else { throw .invalidArchive("an ar name table of \(header.size) bytes") }
                        table.reserveCapacity(header.size)
                        phase = .table
                        need = header.size
                        continue
                    case let .bsd(length):
                        guard length <= header.size, length <= Ar.maximumName else { throw .invalidArchive("an ar name of \(length) bytes") }
                        phase = .longName
                        need = length
                        continue
                    case let .gnu(start):
                        guard start < table.count else { throw .invalidArchive("an ar name outside the name table") }
                        var end = start
                        while end < table.count, table[end] != 0x0A, table[end] != 0 {
                            end += 1
                        }
                        if end > start, table[end - 1] == 0x2F { end -= 1 }
                        guard end - start <= Ar.maximumName else { throw .invalidArchive("an ar name of \(end - start) bytes") }
                        bytes.append(contentsOf: table[start..<end])
                        name = Ar.headerSize..<bytes.count
                        dataCount = header.size
                    case let .short(count):
                        name = 0..<count
                        dataCount = header.size
                    }
                case .longName:
                    var end = bytes.count
                    while end > Ar.headerSize, bytes[end - 1] == 0 {
                        end -= 1
                    }
                    name = Ar.headerSize..<end
                    dataCount = header.size - (bytes.count - Ar.headerSize)
                case .table, .data, .skip, .pad:
                    break
                }
                if let name {
                    // An empty name is the destination itself to a path: refused here.
                    guard !name.isEmpty else { throw .invalidArchive("an ar member without a name") }
                    if Ar.isSymbolTable(bytes.span.bytes.extracting(name)) {
                        phase = .skip
                        need = dataCount
                        continue
                    }
                    var entry = AAEntryHeader()
                    entry.byteCount = position - headerStart
                    entry.type = .regularFile
                    entry.path = AAHeaderRange(offset: name.lowerBound, count: name.count)
                    entry.mode = header.mode == 0 ? 0o644 : UInt16(truncatingIfNeeded: header.mode & 0o7777)
                    entry.modificationTime = Timestamp(seconds: Int64(header.modificationTime))
                    entry.data = AAHeaderRange(offset: 0, count: dataCount)
                    entry.blobByteCount = dataCount
                    sink.entryStarts(at: headerStart)
                    try sink.entry(entry, header: bytes.span.bytes, buffer: buffer)
                    phase = .data
                    need = dataCount
                    if dataCount == 0 {
                        try await sink.endEntry()
                    } else {
                        continue
                    }
                }
                // The next header: after a pad byte, if the member's size was odd (which the archive may end without).
                if pad {
                    pad = false
                    phase = .pad
                    need = 1
                } else {
                    phase = .header
                    need = Ar.headerSize
                    headerStart = position
                    bytes.removeAll(keepingCapacity: true)
                }
            }
        }
        // A header boundary, or a missing last pad byte.
        guard phase == .header && bytes.isEmpty || phase == .pad else {
            throw .invalidArchive(AEAError.arEndsInAMember)
        }
    }
}
