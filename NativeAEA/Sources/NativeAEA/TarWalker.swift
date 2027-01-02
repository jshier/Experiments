import Bytes
import BytesBase64
import BytesCompressionAsync
import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// tar: 512-byte headers, each entry's data padded to 512, two zero blocks at the end (often missing, or followed by a
// record's padding). The forms read:
//
// - v7: name 100, mode 8, uid 8, gid 8, size 12, mtime 12, checksum 8, type 1, link name 100 (octal ASCII fields).
// - ustar (POSIX, `ustar\0` `00` at 257): adds user and group names, device major and minor, and a 155-byte prefix
//   joined to the name with `/`.
// - GNU (`ustar ` ` \0`): long names and link targets in `L` and `K` entries before the one they name; numbers too large
//   for octal in base 256 (the first byte's high bit set). Its prefix area holds other fields: not a prefix.
// - pax: `x` entries before the one they describe, holding `LENGTH KEY=VALUE\n` records (path, linkpath, size, times
//   with fractions, uid, gid, extended attributes as `SCHILY.xattr.NAME` raw or `LIBARCHIVE.xattr.NAME` Base64); `g`
//   entries' global records (skipped, as most readers do).
// - Sparse files, in GNU's form and pax's three: TarSparse.swift.
//
// macOS `tar` stores a file's extended attributes and resource fork as an AppleDouble entry `._NAME` just before it
// (copyfile's): merged into the entry, as Archive Utility merges them, never written as a file.

public enum Tar {
    static let blockSize = 512

    /// Whether `block` (the first 512 bytes of a stream) is a tar header: `ustar` at 257, or a valid v7 checksum on a
    /// block that isn't all zeros.
    public static func startsAnArchive(_ block: RawSpan) -> Bool {
        guard block.byteCount >= blockSize else { return false }
        let header = block.extracting(0..<blockSize)
        guard header.extracting(257..<262).hasPrefix(Byte5(ascii: "ustar")) || !isZero(header) else { return false }
        // Reading the header checks its checksum.
        return (try? TarHeader(header)) != nil
    }

    /// Whether `header`'s 512 bytes sum to `stored`, its checksum field (bytes 148 through 155) counted as eight spaces:
    /// the unsigned sum (POSIX), or the signed one (what some old tars wrote).
    static func checksumMatches(_ header: RawSpan, stored: Int) -> Bool {
        // Bytes summed eight at a time into 16-bit lanes (64 words of at most 2 × 255 per lane: no overflow).
        var lanes: UInt64 = 0
        var signedAdjustment = 0
        for word in stride(from: 0, to: blockSize, by: 8) {
            let value = UInt64(littleEndian: header.load(fromByteOffset: word, as: UInt64.self))
            lanes &+= (value & 0x00FF_00FF_00FF_00FF) &+ (value &>> 8 & 0x00FF_00FF_00FF_00FF)
            // Bytes with the high bit, for the signed sum: 256 less each.
            signedAdjustment &+= (value & 0x8080_8080_8080_8080).nonzeroBitCount
        }
        lanes = (lanes & 0x0000_FFFF_0000_FFFF) &+ (lanes &>> 16 & 0x0000_FFFF_0000_FFFF)
        var sum = Int((lanes & 0xFFFF_FFFF) &+ (lanes &>> 32))
        // The field itself counts as eight spaces.
        for offset in 148..<156 {
            let byte = Int(header.byte(at: offset))
            sum -= byte
            if byte >= 0x80 { signedAdjustment -= 1 }
        }
        sum += 8 * 0x20
        return stored == sum || stored == sum - 256 * signedAdjustment
    }

    static func isZero(_ block: RawSpan) -> Bool {
        var any: UInt64 = 0
        for word in stride(from: 0, to: blockSize, by: 8) {
            any |= block.load(fromByteOffset: word, as: UInt64.self)
        }
        return any == 0
    }

    /// A numeric field's value: octal ASCII (leading spaces, then digits, ended by a space, a NUL, or the field's end;
    /// Bytes' `read(_:asciiOctalField:)`), or base 256 (GNU's, for values octal can't hold: the first byte's high bit
    /// set, then big-endian bytes; two's complement with 0xFF first for a negative one, which only a time may be: GNU
    /// tar's times before 1970).
    ///
    /// - Parameters:
    ///   - field: The field's bytes: at least one.
    ///   - signed: Whether the field may be negative (a time).
    /// - Throws: ``AEAError/invalidArchive(_:)`` for a field that isn't either, or a value past 63 bits.
    package static func number(_ field: RawSpan, signed: Bool = false) throws(AEAError) -> Int {
        if field.byte(at: 0) & 0x80 != 0 { return try base256(field, signed: signed) }
        var reader = AlignedBytesReader(field)
        return try rethrowing(as: { _ in AEAError.invalidArchive("a tar field that isn't an octal number (or one past 63 bits)") }) {
            () throws(BytesError) in try reader.read(Int.self, asciiOctalField: field.byteCount)
        }
    }

    /// Whether pax `records` hold a `SCHILY.xattr.` key (after a record's length and its space).
    package static func containsRawAttribute(_ records: RawSpan) -> Bool {
        records.firstByteOffset(of: (" SCHILY.xattr." as StaticString).bytes) != nil
    }

    /// A base-256 field's value (``number(_:signed:)``): rare, out of line.
    @inline(never)
    static func base256(_ field: RawSpan, signed: Bool) throws(AEAError) -> Int {
        let first = field.byte(at: 0)
        // Values past 63 bits are refused, and negative ones (0xFF first) but for times.
        guard first == 0x80 || (signed && first == 0xFF) else { throw .invalidArchive("a tar number in base 256 that's negative") }
        var value = first == 0xFF ? -1 : 0
        for index in 1..<field.byteCount {
            guard value < 1 << 55, value >= -(1 << 55) else { throw .invalidArchive("a tar number past 63 bits") }
            value = value &<< 8 | Int(field.byte(at: index))
        }
        return value
    }
}

/// A tar header's fields, read in order from its 512 bytes, its checksum checked: names as spans of the header (up to
/// their NUL), numeric fields as their bytes, decoded by ``Tar/number(_:signed:)`` where they're used (pax records or
/// GNU long names can make a field unused, and a field that's never used is never refused).
///
///     name 100 | mode 8 | uid 8 | gid 8 | size 12 | mtime 12 | checksum 8 | type 1 | link name 100
///     | magic 6, version 2 (ustar) | user name 32 | group name 32 | device major 8 | minor 8 | prefix 155 | 12
package struct TarHeader: ~Escapable {
    package var name: RawSpan
    package var mode: RawSpan
    package var uid: RawSpan
    package var gid: RawSpan
    package var size: RawSpan
    package var modificationTime: RawSpan
    /// The entry's type, an ASCII letter or digit (or 0, v7's regular file).
    package var type: Byte
    package var linkName: RawSpan
    package var deviceMajor: RawSpan
    package var deviceMinor: RawSpan
    /// The prefix joined to the name, in a POSIX header (``isPOSIX``); GNU's other fields otherwise.
    package var prefix: RawSpan
    /// The header is POSIX ustar's (`ustar\0`), whose prefix is part of the path; GNU's `ustar ` isn't.
    package var isPOSIX: Bool

    /// Reads a header.
    ///
    /// - Parameter header: The header's 512 bytes.
    /// - Throws: ``AEAError/invalidArchive(_:)`` if its checksum doesn't match (or it's shorter).
    @_lifetime(copy header)
    package init(_ header: RawSpan) throws(AEAError) {
        var reader = AlignedBytesReader(header)
        let start = reader.position
        let checksum: RawSpan
        do throws(BytesError) {
            name = try reader.read(bytesPaddedTo: 100)
            mode = try reader.read(byteCount: 8)
            uid = try reader.read(byteCount: 8)
            gid = try reader.read(byteCount: 8)
            size = try reader.read(byteCount: 12)
            modificationTime = try reader.read(byteCount: 12)
            checksum = try reader.read(byteCount: 8)
            type = try reader.read(Byte.self)
            linkName = try reader.read(bytesPaddedTo: 100)
            isPOSIX = try reader.read(byteCount: 8).hasPrefix(Byte6(ascii: "ustar\0")) // The magic, then the version.
            try reader.skip(byteCount: 64) // The user and group names (the ids decide).
            deviceMajor = try reader.read(byteCount: 8)
            deviceMinor = try reader.read(byteCount: 8)
            prefix = try reader.read(bytesPaddedTo: 155)
            try reader.skip(byteCount: 12)
        } catch {
            throw .invalidArchive("a tar header of \(header.byteCount) bytes")
        }
        // The sum covers the header with its checksum field as spaces (its own compare: `expectChecksum` can't count it
        // so, or take a signed sum).
        guard let stored = try? Tar.number(checksum), Tar.checksumMatches(reader.bytes(since: start), stored: stored) else {
            throw .invalidArchive("a tar header's checksum doesn't match")
        }
    }
}

/// A tar stream's ``StreamWalker``: a ``TarWalker``, whose buffers and limits are one walk's.
struct TarStreamWalker: StreamWalker {
    /// Whether a stream that ends between entries, without a zero block, is cut short, and one that goes on after it is
    /// wrong: a split file's, whose parts may be missing or out of order.
    var requiresEnd = false

    nonisolated(nonsending) func walk<Sink: ArchiveSink & ~Copyable>(_ source: any ChunkSource, into sink: inout Sink) async throws(AEAError) {
        var walker = TarWalker(maximumMetadataByteCount: sink.maximumMetadataByteCount, maximumAppleDoubleByteCount: sink.maximumAppleDoubleByteCount)
        try await walker.walk(source, into: &sink, requiresEnd: requiresEnd)
    }
}

/// Walks a tar stream across decoded chunks, routing its entries to an ``ArchiveSink`` as Apple Archive entries: the
/// same extraction and listing as `.aar` and cpio.
///
/// Headers are 512-byte blocks at multiples of 512: one cut by a chunk's end is copied into the next buffer's carry
/// region. File contents go to the sink as spans of the buffers, never copied. Long names, pax records, and AppleDouble
/// entries are gathered into the walker's own buffers (reused: no allocation per entry once they've grown), bounded by
/// the sink's `maximumMetadataByteCount`.
struct TarWalker: ~Copyable {
    /// What the bytes after a header are, until the next header.
    enum Body {
        /// A file's contents, to the sink.
        case contents
        /// A sparse file's: its map, in the forms that have it there, then its pieces' bytes, to the sink.
        case sparse
        /// Gathered into `gathered`, then used: a pax record set (local or global), a GNU long name or link target, or
        /// an AppleDouble entry for the next entry.
        case paxLocal, paxGlobal, longName, longLink, appleDouble
        /// Read past.
        case skipped
    }

    /// The next entry's overrides, from pax records or GNU long-name entries before it.
    struct Pending {
        var path: [UInt8]?
        var linkPath: [UInt8]?
        var size: Int?
        var modificationTime: Timestamp?
        var creationTime: Timestamp?
        var uid: Int?
        var gid: Int?
        // (Its extended attributes are the walker's `pendingAttributes`: a buffer kept from entry to entry.)
    }

    /// The most a GNU long name or link target may be (a path is at most `PATH_MAX`; padding and a NUL more).
    static let maximumLongName = 64 << 10
    /// The largest entry (`2^60`: positions in the stream never overflow).
    static let maximumEntrySize = 1 << 60
    /// The most a gathered body (pax records, an AppleDouble entry) may be, whatever the sink allows.
    static let maximumGathered = 256 << 20
    /// What's reserved for a gathered body before its bytes come (more as they do).
    static let gatherReservation = 1 << 20

    var pending = Pending()
    /// The next entry's extended attributes from pax records, in Disk's blob form (Apple Archive's `XAT`, as
    /// `ExtendedAttributeBlob` encodes it), written in place (no String per name, no copy per value). Reused: emptied,
    /// capacity kept, with `pending`.
    var pendingAttributes = ExtendedAttributeBlob()
    /// The attributes of the entry last made (`emitted`'s): swapped with `pendingAttributes` (no copy), so both
    /// buffers keep their capacity.
    var entryAttributes = ExtendedAttributeBlob()
    /// An AppleDouble entry's attributes and ACL, and the path of the entry they belong to (its `._` removed).
    var appleDouble: (target: [UInt8], attributes: [UInt8], accessControlList: [UInt8])?
    /// The bytes a gathered body is read into.
    var gathered: [UInt8] = []
    /// An AppleDouble entry's target path, built here (reused).
    var targetBuffer: [UInt8] = []
    /// The pax records being read have `SCHILY.xattr.` attributes (so libarchive's Base64 copies are skipped).
    var hasRawAttributes = false
    /// The entry's path and link target, as the sink gets them (the header range's bytes).
    var entryBytes: [UInt8] = []
    /// The sparse entry being read, or what pax records say of the next one.
    var sparse = TarSparse()
    /// A sparse entry whose map is still being read: the sink gets it once its data's place is known.
    var held: Made?
    /// Where the records before the next entry start (pax's, GNU's long names), or -1.
    var recordsStart = -1
    let maximumMetadataByteCount: Int
    /// The largest `._NAME` entry merged (the sink's ``ArchiveSink/maximumAppleDoubleByteCount``, within the metadata's).
    let maximumAppleDoubleByteCount: Int

    init(maximumMetadataByteCount: Int, maximumAppleDoubleByteCount: Int) {
        self.maximumMetadataByteCount = min(maximumMetadataByteCount, Self.maximumGathered)
        self.maximumAppleDoubleByteCount = min(maximumAppleDoubleByteCount, self.maximumMetadataByteCount)
        entryBytes.reserveCapacity(2 * Int(PATH_MAX) + 2)
    }

    /// - Parameter requiresEnd: ``TarStreamWalker/requiresEnd``.
    nonisolated(nonsending) mutating func walk<Sink: ArchiveSink & ~Copyable>(
        _ source: any ChunkSource, into sink: inout Sink, requiresEnd: Bool
    ) async throws(AEAError) {
        let pool = source.pool
        var position = 0 // In the stream.
        var inHeader = true
        var ended = false
        var body = Body.skipped
        var dataStart = 0, dataEnd = 0 // The current entry's body in the stream.
        var previous: DecodedBlock?
        var previousStart = 0
        var carry = 0
        var streamEnd = 0
        while let chunk = try await source.nextBlock() {
            let buffer = chunk.buffer.index, segment = chunk.index
            let start = chunk.rawOffset
            let end = start + chunk.rawSize
            streamEnd = end
            if carry > 0, let from = previous?.buffer.index {
                // The partial header (and the padding before it) goes just before this chunk's bytes.
                pool.carry(carry, from: from, at: position - previousStart, to: buffer)
                carry = 0
            }
            previousStart = start
            previous = consume chunk // Releases the one before.
            if ended { // Zero blocks and a record's padding after the end.
                if requiresEnd { try Self.checkPadding(pool.bytes(buffer, at: 0, count: end - start)) }
                continue
            }

            while true {
                if inHeader {
                    let headerStart = (position + Tar.blockSize - 1) & ~(Tar.blockSize - 1)
                    if end - headerStart < Tar.blockSize {
                        carry = end - position
                        break
                    }
                    let block = pool.bytes(buffer, at: headerStart - start, count: Tar.blockSize)
                    if Tar.isZero(block) {
                        // The end: what follows is the second zero block and padding.
                        position = headerStart + Tar.blockSize
                        ended = true
                        if requiresEnd { try Self.checkPadding(pool.bytes(buffer, at: position - start, count: end - position)) }
                        break
                    }
                    let header = try TarHeader(block)
                    // The first bytes after the header, as far as this chunk has them (an AppleDouble entry's magic).
                    let bodyStart = headerStart + Tar.blockSize
                    let following = pool.bytes(buffer, at: bodyStart - start, count: min(end - bodyStart, 4))
                    guard let size = try entry(header, block: block, start: headerStart, following: following, buffer: buffer, into: &sink, body: &body) else {
                        // Its first bytes are in the next chunk: the header is carried there and read again.
                        carry = end - position
                        break
                    }
                    position = bodyStart
                    if let made = emitted {
                        emitted = nil
                        sink.entryStarts(at: made.start)
                        try await give(made, into: &sink)
                        entryOpen = true
                    }
                    dataStart = position
                    dataEnd = position + size
                    if size == 0 {
                        try await finishBody(body, into: &sink)
                        continue
                    }
                    inHeader = false
                }
                let stop = min(dataEnd, end)
                if position < stop {
                    let bytes = pool.bytes(buffer, at: position - start, count: stop - position)
                    switch body {
                    case .contents:
                        try await sink.data(bytes, offset: position - start, fileOffset: position - dataStart, buffer: buffer, segment: segment)
                    case .skipped:
                        break
                    case .sparse:
                        dataEnd = try await sparseBody(
                            bytes, offset: position - start, position: position, bodyEnd: dataEnd, buffer: buffer, segment: segment, into: &sink
                        )
                        // After a block of its map, the body goes on in this chunk.
                        position = stop
                        if position < min(dataEnd, end) { continue }
                    default:
                        gathered.append(copying: bytes)
                    }
                }
                position = stop
                guard position == dataEnd else { break }
                try await finishBody(body, into: &sink)
                inHeader = true
            }
        }
        // Ended by its zero block, or by the stream ending between entries (many tars lack the zero blocks): after an
        // entry's data, with no more than its padding (or part of it) left, not inside the next header.
        let nextHeader = (position + Tar.blockSize - 1) & ~(Tar.blockSize - 1)
        guard ended || (inHeader && nextHeader >= streamEnd) else { throw .invalidArchive(AEAError.tarEndsInAnEntry) }
        guard ended || !requiresEnd else { throw .invalidArchive(AEAError.tarHasNoEnd) }
        try attachUnmatched(into: &sink)
    }

    /// Checks that only zeros follow a tar's end.
    private static func checkPadding(_ bytes: RawSpan) throws(AEAError) {
        var reader = AlignedBytesReader(bytes)
        while reader.remainingByteCount >= Tar.blockSize {
            guard let block = try? reader.read(byteCount: Tar.blockSize), Tar.isZero(block) else { throw .invalidArchive(AEAError.tarGoesOn) }
        }
        guard reader.remainingBytes.withUnsafeBytes({ unsafe $0.allSatisfy { $0 == 0 } }) else { throw .invalidArchive(AEAError.tarGoesOn) }
    }

    /// Gives the sink the entry `entry(_:…)` made: its header (the path and link target in `entryBytes`), then its
    /// blobs.
    /// (Inlined in the walk, once an entry, though sparse files give theirs from elsewhere too.)
    @inline(__always)
    nonisolated(nonsending) mutating func give<Sink: ArchiveSink & ~Copyable>(
        _ made: Made, into sink: inout Sink
    ) async throws(AEAError) {
        // A local copy of the array (no bytes copied), so the span doesn't borrow `self`.
        let bytes = entryBytes
        try sink.entry(made.entry, header: bytes.span.bytes, buffer: made.buffer)
        if !made.attributes.isEmpty { try sink.metadata(.extendedAttributes, made.attributes.span.bytes, offset: 0) }
        if !made.accessControlList.isEmpty { try sink.metadata(.accessControlList, made.accessControlList.span.bytes, offset: 0) }
        if made.entry.isSparse { try await sink.sparse(sparse.map) }
    }

    /// After an entry's body: the entry ended for the sink (whatever its body: contents, or data read past), or a
    /// gathered body used.
    nonisolated(nonsending) mutating func finishBody<Sink: ArchiveSink & ~Copyable>(_ body: Body, into sink: inout Sink) async throws(AEAError) {
        if entryOpen {
            entryOpen = false
            try await sink.endEntry()
            if case .sparse = body { sparse.reset() }
            return
        }
        switch body {
        case .contents, .skipped:
            break
        case .sparse:
            try await endHeld(into: &sink)
        case .paxLocal:
            try parsePax(local: true)
        case .paxGlobal:
            try parsePax(local: false)
        case .longName:
            pending.path = Self.withoutNUL(gathered)
        case .longLink:
            pending.linkPath = Self.withoutNUL(gathered)
        case .appleDouble:
            let parsed = AppleDouble(gathered.span.bytes, skippingQuarantine: true, keepsResourceFork: true)
            if let target = appleDouble?.target {
                appleDouble = (target, parsed?.attributes.bytes ?? [], parsed?.accessControlList ?? [])
            }
        }
    }

    /// An AppleDouble entry whose next entry wasn't its own: its attachments given by path (applied after the files).
    mutating func attachUnmatched<Sink: ArchiveSink & ~Copyable>(into sink: inout Sink) throws(AEAError) {
        guard let held = appleDouble else { return }
        appleDouble = nil
        guard !held.attributes.isEmpty || !held.accessControlList.isEmpty else { return }
        try sink.attachments(attributes: held.attributes.span.bytes, accessControlList: held.accessControlList.span.bytes, toPath: held.target.span.bytes)
    }

    /// A GNU long name's bytes up to its NUL.
    static func withoutNUL(_ bytes: [UInt8]) -> [UInt8] {
        guard let end = bytes.firstIndex(of: 0) else { return bytes }
        return Array(bytes[..<end])
    }

    /// One header: an entry given to the sink, or a body to gather or skip. Sets `body`.
    ///
    /// - Parameters:
    ///   - block: The header's 512 bytes, at `start` in the stream.
    ///   - following: The body's first bytes, as many of its first 4 as the chunk has.
    /// - Returns: The size of the body that follows, or `nil` (nothing done) if a `._NAME` entry's first 4 bytes are
    ///   needed and `following` doesn't have them: whether it's AppleDouble.
    mutating func entry<Sink: ArchiveSink & ~Copyable>(
        _ header: TarHeader, block: RawSpan, start: Int, following: RawSpan, buffer: Int, into sink: inout Sink, body: inout Body
    ) throws(AEAError) -> Int? {
        let type = header.type
        let headerSize = try Tar.number(header.size)
        guard headerSize <= Self.maximumEntrySize else { throw .invalidArchive("a tar entry of \(headerSize) bytes") }
        gathered.removeAll(keepingCapacity: gathered.capacity <= Self.gatherReservation)
        func gather(_ kind: Body, limit: Int) throws(AEAError) -> Int {
            guard headerSize <= limit else { throw .invalidArchive("a tar \(kind) entry of \(headerSize) bytes") }
            // Reserved up to a point: the bytes must come before more is.
            gathered.reserveCapacity(min(headerSize, Self.gatherReservation))
            body = kind
            // What reading the next entry again starts from.
            if kind != .paxGlobal, recordsStart < 0 { recordsStart = start }
            return headerSize
        }
        switch type {
        case "x": return try gather(.paxLocal, limit: maximumMetadataByteCount)
        case "g": return try gather(.paxGlobal, limit: maximumMetadataByteCount)
        case "L": return try gather(.longName, limit: Self.maximumLongName)
        case "K": return try gather(.longLink, limit: Self.maximumLongName)
        case "M": throw .unsupportedArchive("tar archives in several volumes")
        case "V", "N":
            // A volume label, an old GNU long-name record: nothing to make.
            body = .skipped
            return headerSize
        default: break
        }
        let size = pending.size ?? headerSize
        guard size <= Self.maximumEntrySize else { throw .invalidArchive("a tar entry of \(size) bytes") }
        let isSparse = type == "S" || sparse.isPending

        // The path: a long name, a pax `path`, or the prefix and the name.
        entryBytes.removeAll(keepingCapacity: true)
        if isSparse, sparse.hasName {
            entryBytes.append(contentsOf: sparse.name)
        } else if let path = pending.path {
            entryBytes.append(contentsOf: path)
        } else {
            if header.isPOSIX, !header.prefix.isEmpty {
                entryBytes.append(copying: header.prefix)
                entryBytes.append(0x2F)
            }
            entryBytes.append(copying: header.name)
        }
        let isDirectoryName = entryBytes.last == 0x2F
        let (pathOffset, pathCount) = Self.normalized(&entryBytes, 0, entryBytes.count)
        // The link target, after the path.
        let linkOffset = entryBytes.count
        if let link = pending.linkPath {
            entryBytes.append(contentsOf: link)
        } else {
            entryBytes.append(copying: header.linkName)
        }
        let linkCount = entryBytes.count - linkOffset
        // A hard link's is a path too. (Here, where nothing else holds the bytes: later, changing them would copy them.)
        let hardLinkTarget = type == "1" ? Self.normalized(&entryBytes, linkOffset, linkCount) : (offset: linkOffset, count: 0)

        let entryType: AAEntryType = switch type {
        // A v7 directory: a regular file's type with a name ending in `/` (as bsdtar reads it).
        case "0", 0, "7": isDirectoryName && type != "7" ? .directory : .regularFile
        case "1": .regularFile
        case "2": .symbolicLink
        case "3": .characterDevice
        case "4": .blockDevice
        case "5", "D": .directory
        case "6": .fifo
        // Other types are regular files (POSIX's rule for readers).
        default: .regularFile
        }

        // macOS tar's `._NAME` AppleDouble entry: gathered for the entry it precedes. (One that isn't AppleDouble, by its
        // magic, is the file it is.)
        let path = entryBytes[pathOffset..<(pathOffset + pathCount)]
        let pathBytes = entryBytes
        if entryType == .regularFile, type != "1", !isSparse, size >= 4, size <= maximumAppleDoubleByteCount,
           Self.appleDoubleTarget(pathBytes.span.bytes.extracting(pathOffset..<(pathOffset + pathCount)), into: &targetBuffer) {
            guard following.byteCount >= 4 else { return nil }
            if AppleDouble.hasMagic(following) {
                // One before it that matched nothing: by path, wherever its entry was.
                try attachUnmatched(into: &sink)
                appleDouble = (targetBuffer, [], [])
                pending = Pending()
                recordsStart = -1
                pendingAttributes.removeAll(keepingCapacity: true)
                gathered.reserveCapacity(min(size, Self.gatherReservation))
                body = .appleDouble
                return size
            }
        }

        var entry = AAEntryHeader()
        entry.byteCount = Tar.blockSize
        entry.type = entryType
        entry.path = AAHeaderRange(offset: pathOffset, count: pathCount)
        entry.mode = try UInt16(truncatingIfNeeded: Tar.number(header.mode) & 0o7777)
        // (Not `??`: its autoclosure rethrows untyped.)
        let uid = if let uid = pending.uid { uid } else { try Tar.number(header.uid) }
        let gid = if let gid = pending.gid { gid } else { try Tar.number(header.gid) }
        entry.uid = UInt32(truncatingIfNeeded: uid)
        entry.gid = UInt32(truncatingIfNeeded: gid)
        if let time = pending.modificationTime {
            entry.modificationTime = time
        } else {
            entry.modificationTime = try Timestamp(seconds: Int64(Tar.number(header.modificationTime, signed: true)))
        }
        entry.creationTime = pending.creationTime
        switch entryType {
        case .regularFile where type == "1":
            entry.hardLinkTarget = AAHeaderRange(offset: hardLinkTarget.offset, count: hardLinkTarget.count)
        case .regularFile:
            entry.data = AAHeaderRange(offset: 0, count: size)
            entry.blobByteCount = size
        case .symbolicLink:
            entry.linkTarget = AAHeaderRange(offset: linkOffset, count: linkCount)
        case .characterDevice, .blockDevice:
            let major = try Tar.number(header.deviceMajor), minor = try Tar.number(header.deviceMinor)
            entry.device = UInt64(truncatingIfNeeded: (major & 0xFF) << 24 | (minor & 0xFF_FFFF))
        default:
            break
        }
        // The attributes: pax's, then an AppleDouble entry's for this path.
        // (Built in `pendingAttributes`, then swapped into `entryAttributes`: the previous entry's buffer, which no one
        // holds any more, becomes the next one's, emptied with its capacity kept.)
        var accessControlList: [UInt8] = []
        if let appleDouble, appleDouble.target.elementsEqual(path) {
            // Re-encoded attribute by attribute (the blob takes only what it encodes): a well-formed blob of Disk's.
            try rethrowing(as: { _ in AEAError.invalidArchive("an AppleDouble entry's attributes that don't parse") }) { () throws(BytesError) in
                try ExtendedAttributeBlob.forEach(in: appleDouble.attributes.span.bytes) { name, value throws(BytesError) in
                    pendingAttributes.append(name: name, value: value)
                }
            }
            accessControlList = appleDouble.accessControlList
            self.appleDouble = nil
        } else {
            try attachUnmatched(into: &sink)
        }
        swap(&entryAttributes, &pendingAttributes)
        pendingAttributes.removeAll(keepingCapacity: true)
        if !entryAttributes.isEmpty { entry.extendedAttributes = AAHeaderRange(offset: 0, count: entryAttributes.bytes.count) }
        if !accessControlList.isEmpty { entry.accessControlList = AAHeaderRange(offset: 0, count: accessControlList.count) }
        // An entry whose size or map is in the records before it is read again from those.
        let first = (isSparse || pending.size != nil) && recordsStart >= 0 ? recordsStart : start
        entry.byteCount += start - first
        recordsStart = -1
        pending = Pending()

        // The sink's calls are async; this one isn't: the walk gives the entry to the sink (`emit`) right after.
        if isSparse {
            if entryType == .regularFile, entry.hardLinkTarget == nil {
                body = .sparse
                return beginSparse((entry, entryAttributes.bytes, accessControlList, buffer, first), block: block, isGNU: type == "S")
            }
            // Records that say a link or a directory is sparse say nothing.
            sparse.reset()
        }
        emitted = (entry, entryAttributes.bytes, accessControlList, buffer, first)
        body = entryType == .regularFile && entry.hardLinkTarget == nil ? .contents : .skipped
        return size
    }

    /// The entry `entry(_:…)` made, for the walk to give the sink: its header, attributes, and ACL.
    var emitted: Made?
    /// The sink has an entry that hasn't ended: its body's end ends it.
    var entryOpen = false

    /// `bytes[offset..<offset + count]` without leading `/` (bsdtar strips them, saying so) and without empty and `.`
    /// components (`tar cf x.tar dir/.` writes `dir/./a`), a trailing `/` with them: its new offset and count. Disk refuses `..`.
    /// (The leading ones, which many archives have in every name, are only passed over.)
    static func normalized(_ bytes: inout [UInt8], _ offset: Int, _ count: Int) -> (offset: Int, count: Int) {
        var offset = offset, count = count
        while count > 0 {
            if bytes[offset] == 0x2F {
                offset += 1
                count -= 1
            } else if count >= 2, bytes[offset] == 0x2E, bytes[offset + 1] == 0x2F {
                offset += 2
                count -= 2
            } else {
                break
            }
        }
        if count > 0, bytes[offset + count - 1] == 0x2F { count -= 1 }
        return (offset, EntryPath.dropEmptyComponents(of: &bytes, in: offset..<(offset + count)) - offset)
    }

    /// Whether `path` is an AppleDouble entry's (its last component starts with `._`); if so, the path it belongs to (that
    /// component without `._`) replaces `target`'s bytes (a buffer the caller reuses: no allocation once it's grown).
    static func appleDoubleTarget(_ path: RawSpan, into target: inout [UInt8]) -> Bool {
        let count = path.byteCount
        var componentStart = 0
        for index in stride(from: count - 1, through: 0, by: -1) where path.byte(at: index) == 0x2F {
            componentStart = index + 1
            break
        }
        guard count - componentStart > 2, path.byte(at: componentStart) == 0x2E, path.byte(at: componentStart + 1) == 0x5F
        else { return false }
        target.removeAll(keepingCapacity: true)
        if count - componentStart == 3, path.byte(at: componentStart + 2) == 0x2E {
            // `._.`, the directory it's in (macOS `tar -C dir .` writes `._.` for the root, whose path is empty).
            target.append(copying: path.extracting(0..<max(0, componentStart - 1)))
            return true
        }
        target.append(copying: path.extracting(0..<componentStart))
        target.append(copying: path.extracting((componentStart + 2)..<count))
        return true
    }

    /// Reads the gathered pax records (`LENGTH KEY=VALUE\n`) into `pending` (local ones; global ones are read past).
    mutating func parsePax(local: Bool) throws(AEAError) {
        let records = gathered
        // libarchive writes each attribute twice, `LIBARCHIVE.xattr.` (Base64) and `SCHILY.xattr.` (raw): the raw one is
        // read when it's there.
        // (A substring search on the bytes: `firstRange(of:)` allocated as it searched, 200 times an entry.)
        hasRawAttributes = Tar.containsRawAttribute(records.span.bytes)
        var index = 0
        while index < records.count {
            // The length: decimal digits, a space; it counts the whole record, itself and the newline included.
            var length = 0, cursor = index
            while cursor < records.count, records[cursor] != 0x20 {
                guard let digit = records[cursor].asciiDigitValue, length < 1 << 40 else { throw .invalidArchive("a pax record's length isn't a number") }
                length = length * 10 + Int(digit)
                cursor += 1
            }
            guard length > cursor - index + 1, index + length <= records.count, records[index + length - 1] == 0x0A else {
                // Trailing NULs (padding some writers leave) end the records.
                if records[index...].allSatisfy({ $0 == 0 }) { return }
                throw .invalidArchive("a malformed pax record")
            }
            let fieldStart = cursor + 1, recordEnd = index + length - 1
            guard let equals = records[fieldStart..<recordEnd].firstIndex(of: 0x3D) else { throw .invalidArchive("a pax record without =") }
            if local { try apply(key: records[fieldStart..<equals], value: records[(equals + 1)..<recordEnd]) }
            index += length
        }
    }

    /// One pax record's effect on the next entry.
    mutating func apply(key: ArraySlice<UInt8>, value: ArraySlice<UInt8>) throws(AEAError) {
        func isKey(_ name: String) -> Bool { key.elementsEqual(name.utf8) }
        func integer() throws(AEAError) -> Int {
            // At most 18 digits: no overflow (sizes are then bounded by the entry's maximum).
            guard !value.isEmpty, value.count <= 18, value.allSatisfy(\.isASCIIDigit) else {
                throw .invalidArchive("a pax number that isn't one")
            }
            return value.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        }
        func time() throws(AEAError) -> Timestamp {
            // Seconds, maybe negative, then up to nine digits of fraction.
            var seconds: Int64 = 0, nanoseconds: UInt32 = 0, negative = false, index = value.startIndex
            if index < value.endIndex, value[index] == 0x2D {
                negative = true
                index += 1
            }
            var digits = 0
            while index < value.endIndex, value[index] != 0x2E {
                guard let digit = value[index].asciiDigitValue, digits < 18 else { throw .invalidArchive("a pax time that isn't one") }
                seconds = seconds * 10 + Int64(digit)
                digits += 1
                index += 1
            }
            if index < value.endIndex {
                index += 1
                var scale: UInt32 = 100_000_000
                while index < value.endIndex {
                    guard let digit = value[index].asciiDigitValue else { throw .invalidArchive("a pax time that isn't one") }
                    nanoseconds += UInt32(digit) * scale
                    scale /= 10
                    index += 1
                }
            }
            // A negative time's fraction counts back from its seconds too.
            return negative
                ? Timestamp(seconds: -seconds, plusNanoseconds: -Int64(nanoseconds))
                : Timestamp(seconds: seconds, nanoseconds: nanoseconds)
        }
        if isKey("path") {
            pending.path = Array(value)
        } else if isKey("linkpath") {
            pending.linkPath = Array(value)
        } else if isKey("size") {
            pending.size = try integer()
        } else if isKey("mtime") {
            pending.modificationTime = try time()
        } else if isKey("LIBARCHIVE.creationtime") {
            pending.creationTime = try time()
        } else if isKey("uid") {
            pending.uid = try integer()
        } else if isKey("gid") {
            pending.gid = try integer()
        } else if key.starts(with: "SCHILY.xattr.".utf8) {
            // Provenance is the system's, never restored (macOS `tar` writes it for every item): left out before
            // anything is made of it.
            guard !key.dropFirst(13).elementsEqual("com.apple.provenance".utf8) else { return }
            let name = key.dropFirst(13)
            pendingAttributes.append(name: name.span.bytes, value: value.span.bytes)
        } else if key.starts(with: "LIBARCHIVE.xattr.".utf8) {
            // The name percent-encoded, the value Base64: written beside `SCHILY.xattr.` by libarchive, so only when
            // that one is missing.
            guard !hasRawAttributes, !key.dropFirst(17).elementsEqual("com.apple.provenance".utf8) else { return }
            guard let name = Self.percentDecoded(key.dropFirst(17)) else { throw .invalidArchive("a pax attribute name that isn't encoded") }
            guard !pendingAttributes.contains(name: name) else { return }
            let text = Array(value)
            let decoded = try rethrowing(as: { _ in AEAError.invalidArchive("a pax attribute value that isn't Base64") }) { () throws(LocatedBytesError) in
                try Base64.decodedBytes(text.span.bytes, padding: text.count % 4 == 0)
            }
            pendingAttributes.append(name: name, value: decoded.span.bytes)
        } else if key.starts(with: "GNU.sparse.".utf8) {
            sparse.apply(key: key.dropFirst(11), value: value)
        }
    }

    /// `%XX` sequences decoded, as libarchive encodes attribute names (UTF-8 kept).
    static func percentDecoded(_ bytes: ArraySlice<UInt8>) -> String? {
        var out: [UInt8] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if bytes[index] == 0x25 {
                guard index + 2 < bytes.endIndex, let high = bytes[index + 1].asciiHexDigitValue, let low = bytes[index + 2].asciiHexDigitValue else { return nil }
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(bytes[index])
                index += 1
            }
        }
        return String(validating: out, as: UTF8.self)
    }
}
