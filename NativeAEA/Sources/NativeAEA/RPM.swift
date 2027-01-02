import Bytes
import BytesBase64
import BytesCompressionAsync
import BytesCrypto
import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// An RPM package (https://rpm.org/docs/6.0.x/manual/format_v4.html, format_v6.html, format_header.html): a 96-byte lead
// (only its magic means anything), a signature header padded to 8 bytes, the main header, and the payload to the end of
// the file, one compressed stream of a cpio archive. v4 writes "newc" cpio (`CpioWalker`). v6 writes, and v4 does for
// files over 4 GiB, a stripped form: each entry `07070X` and the file's index in the main header in 8 hex digits, padded
// to 4 bytes, then its data padded to 4, and a newc `TRAILER!!!`; everything else about a file is in the header.

/// One header structure: a 16-byte introduction, 16-byte index entries (tag, type, offset, count; big-endian), and the
/// data they point into. Every value is checked against the data as it's read.
struct RPMHeader: Sendable {
    /// The whole structure.
    let bytes: [UInt8]
    private let entryCount: Int

    static let introSize = 16
    /// The most entries and data a header may have (rpm's own limits are smaller or the same).
    static let maximumEntries = 1 << 20
    static let maximumData = 256 << 20

    enum Tag {
        // Signature header.
        static let sha1 = 269, sha256 = 273, sha3 = 279, md5 = 1004
        // Main header.
        static let size = 1009, payloadFormat = 1124, fileSizes = 1028, fileModes = 1030, fileRDevs = 1033, fileTimes = 1034, fileLinkTargets = 1036
        static let fileFlags = 1037, fileDevices = 1095, fileINodes = 1096, directoryIndexes = 1116, baseNames = 1117
        static let directoryNames = 1118, payloadCompressor = 1125, longFileSizes = 5008, longSize = 5009, payloadSHA256 = 5092
    }

    /// The header's size from its introduction, `bytes`.
    static func byteCount(intro bytes: RawSpan) throws(AEAError) -> Int {
        guard bytes.byteCount >= introSize, bytes.extracting(0..<4).hasPrefix([0x8E, 0xAD, 0xE8, 0x01] as Byte4) else {
            throw .invalidArchive("an RPM header without its magic")
        }
        let entries = Int(bytes.load(fromByteOffset: 8, as: UInt32.self).bigEndian)
        let data = Int(bytes.load(fromByteOffset: 12, as: UInt32.self).bigEndian)
        guard entries <= maximumEntries, data <= maximumData else { throw .invalidArchive("an RPM header of \(entries) entries and \(data) bytes") }
        return introSize + 16 * entries + data
    }

    /// Reads the header at `offset` of `file`.
    static func read(_ file: InputFile, at offset: Int) throws(AEAError) -> RPMHeader {
        guard file.count - offset >= introSize else { throw .truncated }
        let intro = try AEAArchive.read(file, at: offset, count: introSize)
        let count = try byteCount(intro: intro.span.bytes)
        guard count <= file.count - offset else { throw .truncated }
        let bytes = try AEAArchive.read(file, at: offset, count: count)
        return RPMHeader(bytes: bytes, entryCount: Int(intro.span.bytes.load(fromByteOffset: 8, as: UInt32.self).bigEndian))
    }

    private init(bytes: [UInt8], entryCount: Int) {
        self.bytes = bytes
        self.entryCount = entryCount
    }

    /// An entry's data: its type, where it starts in ``bytes``, and its count of items.
    struct Entry {
        var type: Int
        var offset: Int
        var count: Int
    }

    private func word(_ offset: Int) -> Int {
        Int(bytes.span.bytes.load(fromByteOffset: offset, as: UInt32.self).bigEndian)
    }

    /// The entry for `tag`, its offset within the data.
    func entry(_ tag: Int) throws(AEAError) -> Entry? {
        let data = Self.introSize + 16 * entryCount
        for index in 0..<entryCount {
            let at = Self.introSize + 16 * index
            guard word(at) == tag else { continue }
            let offset = word(at + 8), count = word(at + 12)
            guard offset <= bytes.count - data, count <= bytes.count else { throw .invalidArchive("RPM tag \(tag) outside its header") }
            return Entry(type: word(at + 4), offset: data + offset, count: count)
        }
        return nil
    }

    /// The NUL-terminated string at `offset`, and where the next starts.
    func string(at offset: Int) throws(AEAError) -> Range<Int> {
        var end = offset
        while end < bytes.count, bytes[end] != 0 {
            end += 1
        }
        guard end < bytes.count else { throw .invalidArchive("an RPM header string without its end") }
        return offset..<end
    }

    /// `tag`'s string (or an array's first).
    func string(_ tag: Int) throws(AEAError) -> [UInt8]? {
        guard let entry = try entry(tag), entry.count > 0 else { return nil }
        guard entry.type == 6 || entry.type == 8 || entry.type == 9 else { throw .invalidArchive("RPM tag \(tag) isn't a string") }
        return try Array(bytes[string(at: entry.offset)])
    }

    /// Where each of `tag`'s strings starts: `count` of them, the tag required.
    func stringOffsets(_ tag: Int, count: Int? = nil) throws(AEAError) -> [Int32] {
        guard let entry = try entry(tag), entry.type == 8, count == nil || entry.count == count else {
            throw .invalidArchive("RPM tag \(tag) isn't \(count.map { "\($0) " } ?? "")strings")
        }
        var offsets: [Int32] = []
        offsets.reserveCapacity(min(entry.count, bytes.count))
        var offset = entry.offset
        for _ in 0..<entry.count {
            offsets.append(Int32(offset))
            offset = try string(at: offset).upperBound + 1
        }
        return offsets
    }

    /// An integer array of `count` items of `tag`, whose type says their width.
    func integers(_ tag: Int, count: Int) throws(AEAError) -> Integers {
        guard let entry = try entry(tag), (3...5).contains(entry.type), entry.count == count else {
            throw .invalidArchive("RPM tag \(tag) isn't \(count) numbers")
        }
        let width = 1 << (entry.type - 2)
        guard count <= (bytes.count - entry.offset) / width else { throw .invalidArchive("RPM tag \(tag) outside its header") }
        return Integers(offset: entry.offset, width: width)
    }

    struct Integers {
        var offset: Int
        var width: Int
    }

    /// Item `index` of `integers` (``integers(_:count:)`` checked its bounds).
    func value(_ integers: Integers, _ index: Int) -> UInt64 {
        let at = integers.offset + index * integers.width
        let span = bytes.span.bytes
        return switch integers.width {
        case 2: UInt64(span.load(fromByteOffset: at, as: UInt16.self).bigEndian)
        case 4: UInt64(span.load(fromByteOffset: at, as: UInt32.self).bigEndian)
        default: span.load(fromByteOffset: at, as: UInt64.self).bigEndian
        }
    }

    /// `tag`'s number (one), if present.
    func number(_ tag: Int) throws(AEAError) -> UInt64? {
        guard try entry(tag) != nil else { return nil }
        return try value(integers(tag, count: 1), 0)
    }
}

/// What opening an RPM package reads of it.
struct RPMPackageInfo: Sendable {
    static let magic: Byte4 = [0xED, 0xAB, 0xEE, 0xDB]
    static let leadSize = 96

    let header: RPMHeader
    let headerStart: Int
    /// The payload's bytes in the file.
    let payload: Range<Int>
    /// Whether the payload is the stripped form (a package with 64-bit file sizes).
    let isStripped: Bool
    /// The files' bytes as the header states them, for progress.
    let installedSize: Int?
    let payloadCompressor: [UInt8]?
    // Digests, as the package states them.
    let headerSHA256: [UInt8]?
    let headerSHA3: [UInt8]?
    let headerSHA1: [UInt8]?
    let payloadSHA256: [UInt8]?
    let md5: [UInt8]?
    /// A digest the package states that isn't one (not hex of its length): verification fails.
    let malformedDigest: String?

    init(_ file: InputFile) throws(AEAError) {
        guard file.count >= Self.leadSize else { throw .truncated }
        let lead = try AEAArchive.read(file, at: 0, count: 5)
        guard lead.span.bytes.hasPrefix(Self.magic) else { throw .invalidArchive("not an RPM package") }
        guard lead[4] == 3 || lead[4] == 4 else { throw .unsupportedArchive("an RPM package of format \(lead[4])") }
        let signature = try RPMHeader.read(file, at: Self.leadSize)
        headerStart = Self.leadSize + (signature.bytes.count + 7) & ~7
        guard headerStart <= file.count else { throw .truncated }
        let header = try RPMHeader.read(file, at: headerStart)
        self.header = header
        payload = (headerStart + header.bytes.count)..<file.count
        var malformed: String?
        func hex(_ header: RPMHeader, _ tag: Int, count: Int, _ what: String) throws(AEAError) -> [UInt8]? {
            guard try header.entry(tag) != nil else { return nil }
            let digest = try header.string(tag).flatMap { try? [UInt8](hexadecimal: String(decoding: $0, as: UTF8.self)) }
            guard let digest, digest.count == count else {
                malformed = what
                return nil
            }
            return digest
        }
        headerSHA256 = try hex(signature, RPMHeader.Tag.sha256, count: 32, "the RPM header's SHA-256")
        headerSHA3 = try hex(signature, RPMHeader.Tag.sha3, count: 32, "the RPM header's SHA3-256")
        headerSHA1 = try hex(signature, RPMHeader.Tag.sha1, count: 20, "the RPM header's SHA-1")
        if let entry = try signature.entry(RPMHeader.Tag.md5) {
            if entry.count == 16, signature.bytes.count - entry.offset >= 16 {
                md5 = Array(signature.bytes[entry.offset..<(entry.offset + 16)])
            } else {
                md5 = nil
                malformed = "the RPM's MD5"
            }
        } else {
            md5 = nil
        }
        payloadSHA256 = try hex(header, RPMHeader.Tag.payloadSHA256, count: 32, "the RPM payload's SHA-256")
        malformedDigest = malformed
        // A delta package (`drpm`) holds no cpio archive.
        if let format = try header.string(RPMHeader.Tag.payloadFormat), format != Array("cpio".utf8) {
            throw .unsupportedArchive("an RPM package with a \(String(decoding: format.prefix(16), as: UTF8.self)) payload")
        }
        payloadCompressor = try header.string(RPMHeader.Tag.payloadCompressor)
        isStripped = try header.entry(RPMHeader.Tag.longFileSizes) != nil
        var size = try header.number(RPMHeader.Tag.longSize)
        if size == nil { size = try header.number(RPMHeader.Tag.size) }
        installedSize = size.flatMap { Int(exactly: $0) }
    }

    /// Throws for a digest that's stated and can't be one.
    func checkDigestsAreWellFormed() throws(AEAError) {
        if let malformedDigest { throw .authenticationFailed(malformedDigest) }
    }

    /// Checks the header against each digest of it that's stated (SHA-256, a v6 package's SHA3-256, SHA-1), as `rpm -K` does.
    func checkHeader() throws(AEAError) {
        try check(headerSHA256, SHA256.self, "the RPM header's SHA-256")
        try check(headerSHA3, SHA3_256.self, "the RPM header's SHA3-256")
        try check(headerSHA1, SHA1.self, "the RPM header's SHA-1")
    }

    private func check<Hash: HashFunction>(_ expected: [UInt8]?, _: Hash.Type, _ what: String) throws(AEAError) {
        guard let expected else { return }
        var hash = Hash()
        hash.update(header.bytes.span.bytes)
        var digest = [UInt8](repeating: 0, count: Hash.digestByteCount)
        var span = digest.mutableSpan
        var room = span.mutableBytes
        hash.finalize(into: &room)
        guard digest.span.bytes.bytesEqual(expected.span.bytes) else { throw .authenticationFailed(what) }
    }

    /// Whether any digest covers the header (the MD5 covers it and the payload).
    var vouchesForHeader: Bool { headerSHA256 != nil || headerSHA3 != nil || headerSHA1 != nil || md5 != nil }

    /// Whether any digest covers the payload.
    var vouchesForPayload: Bool { payloadSHA256 != nil || md5 != nil }

    /// Checks the payload against its digest (SHA-256 of the payload as stored), and the header and payload against the
    /// MD5 where there is one, at once.
    @concurrent
    func checkPayload(_ file: InputFile) async -> AEAError? {
        async let sha = payloadSHA256.map {
            RangeDigestCheck(algorithm: .sha256, file: file, range: payload, expected: $0, what: "the RPM payload's SHA-256")
        }?.run()
        async let whole = md5.map {
            RangeDigestCheck(algorithm: .md5, file: file, range: headerStart..<payload.upperBound, expected: $0, what: "the RPM's MD5")
        }?.run()
        let (first, second) = await (sha, whole)
        return first ?? second ?? nil
    }
}

/// Walks a stripped RPM payload, routing its entries to an ``ArchiveSink`` as Apple Archive entries made from the main
/// header's file table. A hard-linked file's data comes with the last of its names in the payload: the earlier ones are
/// held as indices and given after it, as ``CpioWalker`` gives newc's.
struct RPMStrippedWalker: StreamWalker {
    let header: RPMHeader

    private static let entrySize = 16
    private static let trailerSize = 121
    private static let ghostFlag: UInt64 = 1 << 6

    /// The header's per-file arrays.
    private struct Files {
        let header: RPMHeader
        let baseNames: [Int32]
        let directoryNames: [Int32]
        let linkTargets: [Int32]
        let directoryIndexes, modes, times, flags, devices, inodes, rdevs, sizes: RPMHeader.Integers

        var count: Int { baseNames.count }

        init(_ header: RPMHeader) throws(AEAError) {
            self.header = header
            // A package without files has none of the tags.
            let count = try header.entry(RPMHeader.Tag.baseNames)?.count ?? 0
            guard count > 0 else {
                (baseNames, directoryNames, linkTargets) = ([], [], [])
                let none = RPMHeader.Integers(offset: 0, width: 4)
                (directoryIndexes, modes, times, flags, devices, inodes, rdevs, sizes) = (none, none, none, none, none, none, none, none)
                return
            }
            // Tags can share their data, so a count costs a hostile header a few bytes a file and the walk many times
            // that: a real file has 30 bytes of its own at least (its name, and its numbers in ten arrays).
            guard count <= header.bytes.count / 30 else { throw .invalidArchive("an RPM header of more files (\(count)) than it holds") }
            baseNames = try header.stringOffsets(RPMHeader.Tag.baseNames, count: count)
            directoryNames = try header.stringOffsets(RPMHeader.Tag.directoryNames)
            linkTargets = try header.stringOffsets(RPMHeader.Tag.fileLinkTargets, count: count)
            directoryIndexes = try header.integers(RPMHeader.Tag.directoryIndexes, count: count)
            modes = try header.integers(RPMHeader.Tag.fileModes, count: count)
            times = try header.integers(RPMHeader.Tag.fileTimes, count: count)
            flags = try header.integers(RPMHeader.Tag.fileFlags, count: count)
            devices = try header.integers(RPMHeader.Tag.fileDevices, count: count)
            inodes = try header.integers(RPMHeader.Tag.fileINodes, count: count)
            rdevs = try header.integers(RPMHeader.Tag.fileRDevs, count: count)
            let isLong = try header.entry(RPMHeader.Tag.longFileSizes) != nil
            sizes = try header.integers(isLong ? RPMHeader.Tag.longFileSizes : RPMHeader.Tag.fileSizes, count: count)
        }

        func mode(_ index: Int) -> Int { Int(header.value(modes, index)) }
        func size(_ index: Int) throws(AEAError) -> Int {
            guard let size = Int(exactly: header.value(sizes, index)), size <= 1 << 62 else { throw .invalidArchive("an RPM file size past any file") }
            return size
        }

        /// File `index`'s path (and `target`, a symbolic link's) in `bytes`, its entry's header.
        func entry(_ index: Int, into bytes: inout [UInt8], size: Int, cluster: UInt64?) throws(AEAError) -> AAEntryHeader {
            let mode = mode(index)
            guard let type = Cpio.type(mode) else { throw .invalidArchive("an RPM file of an unknown type (mode \(String(mode, radix: 8)))") }
            let directory = header.value(directoryIndexes, index)
            guard directory < directoryNames.count else { throw .invalidArchive("an RPM file's directory index past the directories") }
            bytes.removeAll(keepingCapacity: true)
            let span = header.bytes.span.bytes
            let prefix = try header.string(at: Int(directoryNames[Int(directory)]))
            let base = try header.string(at: Int(baseNames[index]))
            guard prefix.count + base.count <= Int(PATH_MAX) else { throw .invalidArchive("an RPM file name longer than a path") }
            bytes.append(copying: span.extracting(prefix))
            bytes.append(copying: span.extracting(base))
            // Stored absolute (a source package's are bare names): the path below the destination.
            var start = 0
            while start < bytes.count, bytes[start] == 0x2F {
                start += 1
            }
            var entry = AAEntryHeader()
            entry.byteCount = RPMStrippedWalker.entrySize
            entry.type = type
            entry.path = AAHeaderRange(offset: start, count: bytes.count - start)
            entry.mode = UInt16(truncatingIfNeeded: mode & 0o7777)
            entry.modificationTime = Timestamp(seconds: Int64(truncatingIfNeeded: header.value(times, index)))
            switch type {
            case .regularFile:
                entry.data = AAHeaderRange(offset: 0, count: size)
                entry.blobByteCount = size
                entry.hardLinkCluster = cluster
            case .symbolicLink:
                let target = try header.string(at: Int(linkTargets[index]))
                guard target.count <= Int(PATH_MAX) else { throw .invalidArchive("an RPM link target longer than a path") }
                entry.linkTarget = AAHeaderRange(offset: bytes.count, count: target.count)
                bytes.append(copying: span.extracting(target))
            case .characterDevice, .blockDevice:
                entry.device = header.value(rdevs, index)
            default:
                break
            }
            return entry
        }
    }

    /// The sets of names of one file (same device and inode): each set's representative, the names still to come, and
    /// the held names as chains of indices. All -1 for a file of one name.
    private struct LinkSets {
        var representative: [Int32]
        var remaining: [Int32]
        var firstHeld: [Int32]
        var lastHeld: [Int32]
        var nextHeld: [Int32]

        init(_ files: Files) {
            let count = files.count
            representative = [Int32](repeating: -1, count: count)
            remaining = [Int32](repeating: 0, count: count)
            firstHeld = [Int32](repeating: -1, count: count)
            lastHeld = [Int32](repeating: -1, count: count)
            nextHeld = [Int32](repeating: -1, count: count)
            var regular: [(device: UInt64, inode: UInt64, index: Int32)] = []
            regular.reserveCapacity(count)
            for index in 0..<count where mode_t(truncatingIfNeeded: files.mode(index)) & S_IFMT == S_IFREG
                && files.header.value(files.flags, index) & RPMStrippedWalker.ghostFlag == 0 {
                regular.append((files.header.value(files.devices, index), files.header.value(files.inodes, index), Int32(index)))
            }
            regular.sort { ($0.device, $0.inode, $0.index) < ($1.device, $1.inode, $1.index) }
            var start = 0
            while start < regular.count {
                var end = start + 1
                while end < regular.count, regular[end].device == regular[start].device, regular[end].inode == regular[start].inode {
                    end += 1
                }
                if end - start > 1 {
                    let first = regular[start].index
                    for member in start..<end {
                        representative[Int(regular[member].index)] = first
                    }
                    remaining[Int(first)] = Int32(end - start)
                }
                start = end
            }
        }
    }

    private enum Phase {
        /// The magic of the next entry.
        case magic
        /// The rest of an entry's header.
        case entry
        case trailer
        case data
        /// A symbolic link's target in the payload (the header's is used), or padding.
        case skip
        case done
    }

    nonisolated(nonsending) func walk<Sink: ArchiveSink & ~Copyable>(_ source: any ChunkSource, into sink: inout Sink) async throws(AEAError) {
        let files = try Files(header)
        var sets = LinkSets(files)
        var given = [Bool](repeating: false, count: files.count)
        let pool = source.pool
        var phase = Phase.magic
        var need = 6
        // The payload's header bytes as they're gathered, and the entry's header for the sink.
        var raw: [UInt8] = []
        raw.reserveCapacity(Self.trailerSize)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(PATH_MAX))
        var position = 0
        var headerStart = 0
        var dataCount = 0
        // Bytes after the data to pass: the padding to 4.
        var padding = 0
        // The set whose data is being read: its held names follow.
        var completing = -1
        while let chunk = try await source.nextBlock() {
            let buffer = chunk.buffer.index, segment = chunk.index
            let size = chunk.rawSize
            var offset = 0
            while (offset < size || need == 0) && phase != .done {
                switch phase {
                case .magic, .entry, .trailer:
                    let take = min(need, size - offset)
                    raw.append(copying: pool.bytes(buffer, at: offset, count: take))
                    offset += take
                    position += take
                    need -= take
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
                case .skip:
                    let take = min(need, size - offset)
                    offset += take
                    position += take
                    need -= take
                    guard need == 0 else { continue }
                case .done:
                    continue
                }
                switch phase {
                case .magic:
                    let magic = raw.span.bytes
                    if magic.hasPrefix(Byte6(ascii: "07070X")) {
                        phase = .entry
                        need = Self.entrySize - 6
                    } else if magic.hasPrefix(Byte6(ascii: "070701")) {
                        phase = .trailer
                        need = Self.trailerSize - 6
                    } else {
                        throw .invalidArchive("no entry magic in the RPM payload")
                    }
                    continue
                case .trailer:
                    guard raw.span.bytes.extracting(110..<120).hasPrefix(Byte10(ascii: "TRAILER!!!")) else {
                        throw .invalidArchive("a newc entry in a stripped RPM payload")
                    }
                    phase = .done
                    continue
                case .entry:
                    let number = try rethrowing(as: { _ in AEAError.invalidArchive("an RPM payload index that isn't hex") }) {
                        () throws(BytesError) in
                        var reader = AlignedBytesReader(raw.span.bytes.extracting(6..<14))
                        return try reader.read(Int.self, asciiHexDigits: 8)
                    }
                    guard number >= 0, number < files.count, !given[number],
                          header.value(files.flags, number) & Self.ghostFlag == 0 else {
                        throw .invalidArchive("an RPM payload entry for file \(number) of \(files.count), a ghost, or one given before")
                    }
                    given[number] = true
                    let type = mode_t(truncatingIfNeeded: files.mode(number)) & S_IFMT
                    let fileSize = type == S_IFREG || type == S_IFLNK ? try files.size(number) : 0
                    let set = Int(sets.representative[number])
                    var cluster: UInt64?
                    if set >= 0 {
                        cluster = UInt64(set) &+ 1
                        sets.remaining[set] -= 1
                        if sets.remaining[set] > 0 {
                            // Held: no data here.
                            if sets.lastHeld[set] < 0 { sets.firstHeld[set] = Int32(number) } else { sets.nextHeld[Int(sets.lastHeld[set])] = Int32(number) }
                            sets.lastHeld[set] = Int32(number)
                            phase = .magic
                            need = 6
                            raw.removeAll(keepingCapacity: true)
                            headerStart = position
                            continue
                        }
                        completing = set
                    }
                    let entry = try files.entry(number, into: &bytes, size: fileSize, cluster: cluster)
                    sink.entryStarts(at: headerStart)
                    try sink.entry(entry, header: bytes.span.bytes, buffer: buffer)
                    padding = (4 - fileSize & 3) & 3
                    if type == S_IFREG {
                        dataCount = fileSize
                        phase = .data
                        need = fileSize
                        if fileSize > 0 { continue }
                        try await sink.endEntry()
                    } else {
                        try await sink.endEntry()
                        phase = .skip
                        need = fileSize + padding
                        padding = 0
                        continue
                    }
                case .data, .skip, .done:
                    break
                }
                // After a file's data (the held names of its set, then the padding) or a skip.
                if completing >= 0 {
                    var held = Int(sets.firstHeld[completing])
                    let cluster = UInt64(completing) &+ 1
                    while held >= 0 {
                        let entry = try files.entry(held, into: &bytes, size: 0, cluster: cluster)
                        try sink.entry(entry, header: bytes.span.bytes, buffer: -1)
                        try await sink.endEntry()
                        held = Int(sets.nextHeld[held])
                    }
                    completing = -1
                }
                if phase == .data, padding > 0 {
                    phase = .skip
                    need = padding
                    padding = 0
                } else {
                    phase = .magic
                    need = 6
                    raw.removeAll(keepingCapacity: true)
                    headerStart = position
                }
            }
        }
        guard phase == .done else { throw .invalidArchive(AEAError.rpmHasNoTrailer) }
        for index in 0..<files.count where sets.representative[index] == index && sets.remaining[index] != 0 {
            throw .invalidArchive("a hard-linked file of the RPM is missing names from its payload")
        }
    }
}
