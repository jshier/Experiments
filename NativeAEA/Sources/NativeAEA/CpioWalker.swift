import Bytes
import BytesCompressionAsync
import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// cpio, in its two ASCII forms (what `.cpio` and `.cpgz` files hold, and an Xcode `.xip`'s `Content` once its pbzx blocks
// are decoded):
//
// - "odc" (POSIX.1 portable, `070707`): a 76-byte header of octal fields, the NUL-terminated name, then the file's bytes
//   (a symbolic link's target, for links), with no padding.
//
//       magic 6 | dev 6 | ino 6 | mode 6 | uid 6 | gid 6 | nlink 6 | rdev 6 | mtime 11 | namesize 6 | filesize 11
//
// - "newc" (SVR4, `070701`) and "crc" (`070702`, the same with a checksum of the data): a 110-byte header of 8-digit hex
//   fields, the NUL-terminated name padded so header and name end on a multiple of 4, then the data padded to 4
//   (offsets from the archive's start).
//
//       magic 6 | ino | mode | uid | gid | nlink | mtime | filesize | devmajor | devminor | rdevmajor | rdevminor
//       | namesize | check (8 each)
//
// A `TRAILER!!!` entry ends the archive. Hard links share `dev` and `ino`; newc writes a hard-linked file's data with its
// last name only (the earlier names have no contents).

public enum Cpio {
    static let headerSize = 76
    static let newcHeaderSize = 110

    /// One entry's header fields.
    public struct Header {
        public var dev = 0
        public var ino = 0
        public var mode = 0
        public var uid = 0
        public var gid = 0
        public var nlink = 0
        public var rdev = 0
        public var mtime = 0
        public var nameSize = 0
        public var fileSize = 0
        /// newc's and crc's: the header's size, and whether its name and data are padded to 4.
        public var isNewc = false
        /// crc's: the sum of the data's bytes.
        public var check: UInt32?
    }

    /// The header's size for an entry starting with `magic` (its first 6 bytes): 76 (odc), 110 (newc, crc), or `nil`.
    static func headerSize(magic bytes: RawSpan) -> Int? {
        guard bytes.byteCount >= 6 else { return nil }
        // "07070" then 7, 1, or 2.
        guard bytes.extracting(0..<5).hasPrefix(Byte5(ascii: "07070")) else { return nil }
        switch bytes.byte(at: 5) {
        case 0x37: return headerSize
        case 0x31, 0x32: return newcHeaderSize
        default: return nil
        }
    }

    /// Parses the 76 header bytes that start `bytes`.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` for another magic or a field that isn't octal.
    public static func parseHeader(_ bytes: RawSpan) throws(AEAError) -> Header {
        // Exactly the header (a constant count lets the reader's checks fold). The magic is one comparison of 6 bytes;
        // each field one or two 8-byte loads, checked and combined a word at a time (`OdcHeader`, `asciiOctalDigits`).
        let record = try rethrowing(as: { AEAError.invalidArchive($0 == .mismatch ? "no cpio (odc) magic" : "a cpio header field isn't octal") }) {
            () throws(BytesError) in
            var reader = AlignedBytesReader(bytes.extracting(0..<headerSize))
            return try reader.read(OdcHeader.self)
        }
        var header = Header()
        header.dev = record.dev
        header.ino = record.ino
        header.mode = record.mode
        header.uid = record.uid
        header.gid = record.gid
        header.nlink = record.nlink
        header.rdev = record.rdev
        header.mtime = record.mtime
        header.nameSize = record.nameSize
        header.fileSize = record.fileSize
        // Six octal digits hold up to 0o777777; a mode has 16 bits (type and permissions). More is a damaged or
        // tampered header (it trapped converting to `mode_t`, found fuzzing: 2026-11-23).
        guard header.mode <= 0o177777 else {
            throw .invalidArchive("a cpio mode wider than 16 bits (\(String(header.mode, radix: 8)))")
        }
        return header
    }

    /// Parses the 110 header bytes of a newc or crc entry that start `bytes`.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` for another magic or a field that isn't hex.
    public static func parseNewcHeader(_ bytes: RawSpan) throws(AEAError) -> Header {
        let header = bytes.extracting(0..<newcHeaderSize)
        guard header.extracting(0..<5).hasPrefix(Byte5(ascii: "07070")) else { throw .invalidArchive("no cpio (newc) magic") }
        let kind = header.byte(at: 5)
        guard kind == 0x31 || kind == 0x32 else { throw .invalidArchive("no cpio (newc) magic") }
        // The 13 fields after the magic, 8 hex digits each: one 8-byte load per field (`asciiHexDigits`). The reader's
        // initializer and a few span getters stay calls (once a header: this function outgrows the inliner's limit with
        // 13 forced-inline reads), so each field keeps its "8 bytes left" check. Taking the 104 bytes as generated
        // records do (`read(byteCount:)`) measured 3% more instructions, its calls the same (2026-11-28).
        var reader = AlignedBytesReader(header.extracting(6..<newcHeaderSize))
        var parsed = Header()
        parsed.isNewc = true
        do throws(BytesError) {
            parsed.ino = try reader.read(Int.self, asciiHexDigits: 8)
            parsed.mode = try reader.read(Int.self, asciiHexDigits: 8)
            parsed.uid = try reader.read(Int.self, asciiHexDigits: 8)
            parsed.gid = try reader.read(Int.self, asciiHexDigits: 8)
            parsed.nlink = try reader.read(Int.self, asciiHexDigits: 8)
            parsed.mtime = try reader.read(Int.self, asciiHexDigits: 8)
            parsed.fileSize = try reader.read(Int.self, asciiHexDigits: 8)
            // A device as major and minor: `makedev`'s packing, for `rdev`; `dev` only identifies hard links.
            let devMajor = try reader.read(Int.self, asciiHexDigits: 8)
            parsed.dev = try devMajor &<< 32 | reader.read(Int.self, asciiHexDigits: 8)
            let rdevMajor = try reader.read(Int.self, asciiHexDigits: 8)
            parsed.rdev = try (rdevMajor & 0xFF) &<< 24 | (reader.read(Int.self, asciiHexDigits: 8) & 0xFF_FFFF)
            parsed.nameSize = try reader.read(Int.self, asciiHexDigits: 8)
            // newc's check field isn't read (anything is accepted there, as before); crc's is the data's sum.
            if kind == 0x32 { parsed.check = try reader.read(UInt32.self, asciiHexDigits: 8) }
        } catch {
            throw .invalidArchive("a cpio header field isn't hex")
        }
        guard parsed.mode <= 0o177777 else {
            throw .invalidArchive("a cpio mode wider than 16 bits (\(String(parsed.mode, radix: 8)))")
        }
        return parsed
    }

    /// The entry type for `mode`'s file type bits.
    public static func type(_ mode: Int) -> AAEntryType? {
        // Truncating: a mode is 16 bits (the header parser rejects wider ones), and no input may trap here.
        switch mode_t(truncatingIfNeeded: mode) & S_IFMT {
        case S_IFREG: .regularFile
        case S_IFDIR: .directory
        case S_IFLNK: .symbolicLink
        case S_IFIFO: .fifo
        case S_IFCHR: .characterDevice
        case S_IFBLK: .blockDevice
        case S_IFSOCK: .socket
        default: nil
        }
    }
}

/// Whose rules a cpio stream is extracted by.
enum CpioPolicy {
    /// An Xcode `.xip`'s content, as `xip --expand` writes it: files over 16 KiB LZVN-compressed on disk, symbolic links
    /// with the extraction's time.
    case xip
    /// A `.cpio` or `.cpgz`, as `cpio -i` and Archive Utility write it: files plain, every entry's time.
    case archive
    /// As ``archive``, with files cut into members of `memberSize` bytes, one after another under one name, the last shorter:
    /// `pkgbuild --large-payload`'s, whose cpio can't say a size over 8 GB. (Its members of a file have inodes of their own, or a
    /// hard-linked file's one.)
    case segmented(memberSize: Int)

    var isXIP: Bool { if case .xip = self { true } else { false } }
}

/// Walks a cpio stream (odc, newc, or crc, entry by entry) across decoded chunks, routing its entries to an
/// ``ArchiveSink`` as Apple Archive entries: the same extraction and listing.
///
/// Each entry's header and name (and a link's target) are made contiguous, as ``ArchiveWalker`` makes Apple Archive
/// headers, by copying a partial one into the next buffer's carry region; file contents are never copied. Names of a
/// hard-linked file that come before its data (newc's) are held, copied, until the name with the data arrives, then
/// given to the sink after it: so the file is written once and the others linked to it. A `.xip`'s walk returns at an
/// entry's end once the sink wants nothing more (``ArchiveSink/isWalkComplete``), without the trailer.
struct CpioWalker: StreamWalker {
    let policy: CpioPolicy

    /// The longest header, name, and link target handled (within the carry region, ``AppleArchive/headerCarryCapacity``).
    static let maximumHeaderAndName = 65_535

    /// `xip --expand` compresses only files larger than this (16 KiB: every one of Xcode 27.2's files of 16,384
    /// bytes or fewer is plain, and every larger one is compressed unless it's a PNG or doesn't pay).
    static let xipCompressionThreshold = 16_384

    /// A hard-linked file's names seen before its data, copied: each name's header bytes and entry.
    struct HeldNames {
        var names: [(bytes: [UInt8], entry: AAEntryHeader)] = []
    }

    nonisolated(nonsending) func walk<Sink: ArchiveSink & ~Copyable>(_ source: any ChunkSource, into sink: inout Sink) async throws(AEAError) {
        let pool = source.pool
        var position = 0 // In the stream.
        var inHeader = true
        var ended = false
        var dataStart = 0, dataEnd = 0 // The current file's contents in the stream.
        var padded = false // The current entry's data is padded to 4 (newc).
        // The previous chunk, held until the next one has its partial header (the lease releases its buffer).
        var previous: DecodedBlock?
        var previousStart = 0
        var carry = 0
        var streamEnd = 0
        // Hard-linked files: clusters whose data has been planned, and names held until their data arrives (in the
        // order their clusters were first seen).
        var planned: Set<UInt64> = []
        var held: [UInt64: HeldNames] = [:]
        var heldOrder: [UInt64] = []
        var current: UInt64? // The cluster of the file whose data is being read, if it's hard-linked.
        // An AppleDouble entry being read (`._NAME`: `ditto` writes them after `NAME`, Archive Utility merges them): its
        // bytes, and the path of the entry it belongs to. Never a file of its own. Both buffers are reused from entry to
        // entry (`target` is written by every `._NAME` header's check, read only while `gatheringAppleDouble`).
        var gatheringAppleDouble = false
        var target: [UInt8] = []
        var appleDoubleBytes: [UInt8] = []
        // A header whose name has empty or `.` components, copied without them (reused as well).
        var cleanedHeader: [UInt8] = []
        let appleDoubleLimit = min(sink.maximumMetadataByteCount, sink.maximumAppleDoubleByteCount, TarWalker.maximumGathered)
        // Only a `.xip`'s walk may stop once the sink wants nothing more (``ArchiveSink/isWalkComplete``): its policy
        // never gathers a `._NAME`, so nothing later belongs to an entry already walked. Another cpio's `._NAME` can come
        // anywhere after its file.
        let stopsWhenComplete = policy.isXIP
        // A file of a segmented payload whose last member was a full one, not ended yet: the next member under its name goes on
        // with it. Its name, and its bytes so far.
        let memberSize: Int? = if case let .segmented(size) = policy { size } else { nil }
        var isOpen = false
        var openName: [UInt8] = []
        var openBytes = 0
        while let chunk = try await source.nextBlock() {
            let buffer = chunk.buffer.index, segment = chunk.index
            let start = chunk.rawOffset
            let end = start + chunk.rawSize
            streamEnd = end
            if carry > 0, let from = previous?.buffer.index {
                // The partial header goes just before this chunk's bytes; the previous buffer is still held.
                pool.carry(carry, from: from, at: position - previousStart, to: buffer)
                carry = 0
            }
            previousStart = start
            previous = consume chunk // Releases the one before.
            if ended { continue } // Padding after the trailer.

            // Stream positions from `start - carry` to `end` are at `p - start` in the buffer.
            while true {
                if inHeader {
                    // The rest of this chunk from `position`. newc aligns to offsets in the stream, whose start is at
                    // `-position` in it.
                    var reader = AlignedBytesReader(pool.bytes(buffer, at: position - start, count: end - position))
                    let streamStart = -position
                    // newc's headers start on a multiple of 4 (after its data's padding), odc's anywhere.
                    if padded, (try? reader.skip(toMultipleOf: 4, relativeTo: streamStart)) == nil {
                        // Only padding is left here: carried, with what follows it.
                        carry = end - position
                        break
                    }
                    let headerStart = position + reader.byteOffset
                    let available = end - headerStart
                    if available < 6 {
                        carry = end - position
                        break
                    }
                    let magic = pool.bytes(buffer, at: headerStart - start, count: 6)
                    guard let size = Cpio.headerSize(magic: magic) else { throw .invalidArchive("no cpio magic") }
                    if available < size {
                        carry = end - position
                        break
                    }
                    let fixed = pool.bytes(buffer, at: headerStart - start, count: size)
                    let header = try size == Cpio.headerSize ? Cpio.parseHeader(fixed) : Cpio.parseNewcHeader(fixed)
                    guard header.nameSize >= 1, header.nameSize <= PATH_MAX else { throw .invalidArchive("a cpio name size \(header.nameSize)") }
                    let type = Cpio.type(header.mode)
                    // A link's target is its contents: part of the header here, so that it's contiguous (newc pads the
                    // name first).
                    let isLink = type == .symbolicLink
                    if isLink, header.fileSize > Int(PATH_MAX) { throw .invalidArchive("a cpio link target of \(header.fileSize) bytes") }
                    let nameEnd = size + header.nameSize
                    var dataOffset = nameEnd
                    if header.isNewc {
                        // The name padded so that the data starts on a multiple of 4 in the stream.
                        let headerOffset = reader.byteOffset
                        guard (try? reader.skip(byteCount: nameEnd)) != nil, (try? reader.skip(toMultipleOf: 4, relativeTo: streamStart)) != nil else {
                            // (Under the carry's limit: a name and a link target are at most `PATH_MAX` bytes each.)
                            carry = end - position
                            break
                        }
                        dataOffset = reader.byteOffset - headerOffset
                    }
                    let count = dataOffset + (isLink ? header.fileSize : 0)
                    if available < count {
                        guard count <= Self.maximumHeaderAndName else { throw .invalidArchive("a cpio header of \(count) bytes") }
                        carry = end - position
                        break
                    }
                    let storedHeader = pool.bytes(buffer, at: headerStart - start, count: count)
                    // The name ends with its NUL, which must be its last byte.
                    guard storedHeader.byte(at: nameEnd - 1) == 0 else {
                        throw .invalidArchive("a cpio name without its NUL")
                    }
                    let nameCount = header.nameSize - 1
                    if nameCount == 10, storedHeader.extracting(size..<(size + nameCount)).hasPrefix(Byte10(ascii: "TRAILER!!!")) {
                        position = headerStart + count
                        ended = true
                        if isOpen {
                            isOpen = false
                            try await sink.endEntry()
                        }
                        try await Self.flushHeld(&held, order: heldOrder, into: &sink)
                        break
                    }
                    var entry = try Self.entryHeader(header, type: type, bytes: storedHeader, headerSize: size, linkOffset: dataOffset, policy: policy)
                    // Empty and `.` components inside the name (`find dir/. | cpio -o`). An absolute one is left for Disk to refuse.
                    let isCleaned = if let path = entry.path, storedHeader.byte(at: size) != 0x2F {
                        Self.clean(path, of: &entry, header: storedHeader, into: &cleanedHeader)
                    } else {
                        false
                    }
                    let headerBytes = Self.either(cleanedHeader, storedHeader, isCleaned)
                    let bodyStart = headerStart + count
                    if let memberSize {
                        let name = storedHeader.extracting(size..<(size + nameCount))
                        if isOpen {
                            if type == .regularFile, header.fileSize > 0, header.fileSize <= memberSize, name.bytesEqual(openName.span.bytes) {
                                position = bodyStart
                                padded = header.isNewc
                                inHeader = false
                                dataStart = position - openBytes
                                dataEnd = position + header.fileSize
                                isOpen = header.fileSize == memberSize
                                openBytes += header.fileSize
                                continue
                            }
                            isOpen = false
                            current = nil
                            try await sink.endEntry()
                        }
                        // (Never a `._NAME` gathered below: those are at most `appleDoubleLimit`, under a full member's size.)
                        if type == .regularFile, header.fileSize == memberSize {
                            isOpen = true
                            openName.removeAll(keepingCapacity: true)
                            openName.append(copying: name)
                            openBytes = memberSize
                            entry.mayContinue = true
                        }
                    }
                    // (`ditto` gives them its files' link counts: hard-linked or not, they're attachments. One that
                    // isn't AppleDouble, by its magic, is the file it is.)
                    if !policy.isXIP, type == .regularFile, header.fileSize >= 4, header.fileSize <= appleDoubleLimit,
                       let path = entry.path, TarWalker.appleDoubleTarget(headerBytes.extracting(path.offset..<(path.offset + path.count)), into: &target) {
                        let following = pool.bytes(buffer, at: bodyStart - start, count: min(end - bodyStart, 4))
                        if following.byteCount < 4 {
                            // Its magic is in the next chunk: the header is carried there and read again.
                            carry = end - position
                            break
                        }
                        if AppleDouble.hasMagic(following) {
                            position = bodyStart
                            padded = header.isNewc
                            // Reserved up to a point: the bytes must come before more is. (A buffer grown past that
                            // for a large one isn't kept.)
                            appleDoubleBytes.removeAll(keepingCapacity: appleDoubleBytes.capacity <= TarWalker.gatherReservation)
                            appleDoubleBytes.reserveCapacity(min(header.fileSize, TarWalker.gatherReservation))
                            gatheringAppleDouble = true
                            inHeader = false
                            dataStart = position
                            dataEnd = position + header.fileSize
                            continue
                        }
                    }
                    position = bodyStart
                    padded = header.isNewc
                    if let cluster = entry.hardLinkCluster, !planned.contains(cluster) {
                        if (entry.data?.count ?? 0) == 0 {
                            // A name before the data (newc), or a file that's empty: held until the data, or the
                            // trailer.
                            if held[cluster] == nil { heldOrder.append(cluster) }
                            held[cluster, default: HeldNames()].names.append(([UInt8](copying: headerBytes), entry))
                            continue
                        }
                        planned.insert(cluster)
                    }
                    sink.entryStarts(at: headerStart)
                    try sink.entry(entry, header: headerBytes, buffer: isCleaned ? -1 : buffer)
                    if let data = entry.data, !data.isEmpty {
                        inHeader = false
                        dataStart = position
                        dataEnd = position + data.count
                        current = entry.hardLinkCluster
                    } else {
                        try await sink.endEntry()
                        if stopsWhenComplete, sink.isWalkComplete { return }
                        continue
                    }
                }
                let stop = min(dataEnd, end)
                if position < stop {
                    let bytes = pool.bytes(buffer, at: position - start, count: stop - position)
                    if gatheringAppleDouble {
                        appleDoubleBytes.append(copying: bytes)
                    } else {
                        try await sink.data(bytes, offset: position - start, fileOffset: position - dataStart, buffer: buffer, segment: segment)
                    }
                }
                position = stop
                guard position == dataEnd else { break }
                inHeader = true
                if gatheringAppleDouble {
                    // Its attributes and ACL for the entry it belongs to, wherever that came (before, or after).
                    gatheringAppleDouble = false
                    if let parsed = AppleDouble(appleDoubleBytes.span.bytes, skippingQuarantine: true, keepsResourceFork: true), !parsed.isEmpty {
                        let attributes = parsed.attributes.bytes, accessControlList = parsed.accessControlList
                        try sink.attachments(
                            attributes: attributes.span.bytes, accessControlList: accessControlList.span.bytes, toPath: target.span.bytes
                        )
                    }
                    continue
                }
                if isOpen { continue }
                try await sink.endEntry()
                // Before the names held for it: once complete, none of them can be selected.
                if stopsWhenComplete, sink.isWalkComplete { return }
                // The names held for this file: linked to it now that it's planned.
                if let cluster = current, let names = held.removeValue(forKey: cluster) {
                    try await Self.giveHeld(names, into: &sink)
                    if stopsWhenComplete, sink.isWalkComplete { return }
                }
                current = nil
            }
        }
        // After the trailer only padding may follow (archivers pad to a block); before it, nothing may end.
        guard ended, position <= streamEnd else { throw .invalidArchive(AEAError.cpioHasNoTrailer) }
    }

    /// Gives the sink a file's held names: each a later name of the file (its data planned with the first given).
    private nonisolated(nonsending) static func giveHeld<Sink: ArchiveSink & ~Copyable>(_ held: HeldNames, into sink: inout Sink) async throws(AEAError) {
        for name in held.names {
            try sink.entry(name.entry, header: name.bytes.span.bytes, buffer: -1)
            try await sink.endEntry()
        }
    }

    /// At the trailer: the hard-linked files whose data never came are empty; the first name of each is the file, the
    /// others linked to it.
    private nonisolated(nonsending) static func flushHeld<Sink: ArchiveSink & ~Copyable>(
        _ held: inout [UInt64: HeldNames], order: [UInt64], into sink: inout Sink
    ) async throws(AEAError) {
        for cluster in order {
            guard let names = held.removeValue(forKey: cluster) else { continue }
            try await giveHeld(names, into: &sink)
        }
    }

    /// The bytes of `cleaned`, or `stored`: a span of one or the other needs a function to have both's lifetimes.
    @inline(__always)
    @_lifetime(borrow cleaned, copy stored)
    private static func either(_ cleaned: [UInt8], _ stored: RawSpan, _ isCleaned: Bool) -> RawSpan {
        if isCleaned { return cleaned.span.bytes }
        return stored
    }

    /// Copies `header` into `copy` with the name at `path` in it as Disk takes names (`EntryPath.dropEmptyComponents`), and puts the
    /// name's new length into `entry`, unless it is one already: whether it did.
    private static func clean(_ path: AAHeaderRange, of entry: inout AAEntryHeader, header: RawSpan, into copy: inout [UInt8]) -> Bool {
        let range = path.offset..<(path.offset + path.count)
        if EntryPath.isValid(header.extracting(range)) { return false }
        copy.removeAll(keepingCapacity: true)
        copy.append(copying: header)
        entry.path = AAHeaderRange(offset: path.offset, count: EntryPath.dropEmptyComponents(of: &copy, in: range) - path.offset)
        return true
    }

    /// The Apple Archive form of a cpio entry whose header (and name, and a link's target) is `bytes`.
    static func entryHeader(
        _ cpio: Cpio.Header, type: AAEntryType?, bytes header: RawSpan, headerSize: Int, linkOffset: Int, policy: CpioPolicy
    ) throws(AEAError) -> AAEntryHeader {
        guard let type else { throw .invalidArchive("a cpio entry of an unknown type (mode \(String(cpio.mode, radix: 8)))") }
        var entry = AAEntryHeader()
        entry.byteCount = header.byteCount
        entry.type = type
        // Names are relative, `./a/b` or `.` for the root (`cpio -o` keeps them as given: `a/b` too): the path without
        // `./`, empty for the root.
        var nameOffset = headerSize, nameCount = cpio.nameSize - 1
        while nameCount >= 2, header.byte(at: nameOffset) == 0x2E, header.byte(at: nameOffset + 1) == 0x2F {
            nameOffset += 2
            nameCount -= 2
        }
        if nameCount == 1, header.byte(at: nameOffset) == 0x2E { nameCount = 0 }
        // A directory's name may end with `/`.
        if nameCount > 1, header.byte(at: nameOffset + nameCount - 1) == 0x2F { nameCount -= 1 }
        entry.path = AAHeaderRange(offset: nameOffset, count: nameCount)
        entry.mode = UInt16(truncatingIfNeeded: cpio.mode & 0o7777)
        entry.uid = UInt32(truncatingIfNeeded: cpio.uid)
        entry.gid = UInt32(truncatingIfNeeded: cpio.gid)
        switch policy {
        case .xip:
            // Files keep their time; links get the extraction's, as `xip --expand` leaves them, and so do directories
            // unless the extraction asks for theirs (``AEAExtractionOptions/restoresXIPDirectoryTimes``; the sink drops
            // them).
            if type == .regularFile || type == .directory { entry.modificationTime = Timestamp(seconds: Int64(cpio.mtime)) }
        case .archive, .segmented:
            entry.modificationTime = Timestamp(seconds: Int64(cpio.mtime))
        }
        switch type {
        case .symbolicLink:
            entry.linkTarget = AAHeaderRange(offset: linkOffset, count: cpio.fileSize)
        case .regularFile:
            entry.data = AAHeaderRange(offset: 0, count: cpio.fileSize)
            // `xip --expand`'s compression: LZVN forks for files over 16 KiB, stored by Disk's `StoragePolicy.lzvnForks`
            // (whether one pays, and PNGs, are decided with the data: the rest of `.xipExpand`'s rules).
            if policy.isXIP, cpio.fileSize > xipCompressionThreshold { entry.diskCompression = 8 }
            entry.blobByteCount = cpio.fileSize
            // A file with other names: the first one written, the others linked to it.
            // (`dev` mixed by a multiplication: newc's is its major and minor, 64 bits together.)
            if cpio.nlink > 1 {
                entry.hardLinkCluster = UInt64(truncatingIfNeeded: cpio.dev) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(truncatingIfNeeded: cpio.ino)
            }
        case .characterDevice, .blockDevice:
            entry.device = UInt64(truncatingIfNeeded: cpio.rdev)
        default:
            guard cpio.fileSize == 0 else { throw .invalidArchive("a cpio \(type) entry with contents") }
        }
        return entry
    }
}
