internal import Bytes
internal import BytesCrypto
internal import Disk

// RAR 1.5–4.x's container (unrar 7.3.2's `arcread.cpp` `ReadHeader15`, `headers.hpp`, `encname.cpp`, `arccmt.cpp`):
// the signature `Rar!\x1A\x07\x00`, then blocks, each a CRC16 (CRC-32's low 16 bits over the block from its type),
// its type, 16-bit flags, and 16-bit size; a block with `LONG_BLOCK` (and every file block) has data after it. Every
// number is little-endian and fixed-width. RAR 1.4 (`RE~^`, `ReadHeader14`) has a 7-byte main header and 21-byte file
// headers with no header checksum. The unRAR licence paragraph quoted in `Headers.swift` covers this file too.

/// An old-style archive comment (RAR 1.4's, or a RAR 1.5–2.x comment block inside the main header): where its bytes are
/// and how they're stored.
struct OldComment: Sendable {
    /// The comment's bytes (packed or stored) in the first volume.
    var data: Range<Int>
    /// Stored: the bytes are the text.
    var isStored: Bool
    /// The unpacked size and unpack version (packed comments), and its CRC16 (RAR 1.5–2.x's: CRC-32's low 16 bits).
    var unpackedSize: Int
    var version: UInt8
    var crc: UInt16?
}

/// The RAR 1.5–4.x fields a ``FileHeader`` carries beside RAR5's.
struct RAR4Fields: Sendable {
    /// The unpack version (13 RAR 1.4's 1.3, 10 RAR 1.4's stored, 15, 20, 26, 29, 36).
    var version: UInt8
    /// The method byte minus 0x30 (RAR 1.4's as stored): 0 stored, 1–5 compressed.
    var method: UInt8
    /// The dictionary bits (`LHD_WINDOWMASK >> 5`): 64 KiB << bits; 7 is a directory.
    var windowBits: UInt8
    /// The file's checksum is RAR 1.4's 16-bit add-and-rotate (`HASH_RAR14`), not a CRC-32.
    var rar14Checksum = false
    /// The header's CRC16 didn't match: unrar warns and still extracts the file, its own checksum deciding.
    var headerDamaged = false
    /// The Unicode name encoding (`LHD_UNICODE`).
    var unicodeName = false
    /// The 8-byte salt (`LHD_SALT`).
    var salt: InlineArray<8, UInt8>?
    /// The listed name's bytes as far as the header shows them (a Unicode name's narrow part: its encoded part isn't
    /// listed), for the catalog's reservation.
    var nameEstimate = 0
    /// A service header's optional fields between its name and its salt (unrar's `SubData`), in the volume.
    var serviceData: Range<Int>?
}

/// A RAR 1.5–4.x block's flags common to every block type (`headers.hpp`).
enum RAR4BlockFlags {
    /// `LONG_BLOCK`: a 32-bit data size follows the 7 common bytes, and that much data follows the block.
    static var longBlock: BitFlag { BitFlag(bit: 15) }
}

/// The main header's flags (`MHD_…`). RAR 1.4's main header has the low five (`MHD_PACK_COMMENT` its own).
enum RAR4MainFlags {
    /// `MHD_VOLUME`: the archive is a volume of a set.
    static var volume: BitFlag { BitFlag(bit: 0) }
    /// `MHD_COMMENT`: an old-style comment is inside the main header (RAR 1.4: after it).
    static var comment: BitFlag { BitFlag(bit: 1) }
    /// `MHD_LOCK`: the archive is locked.
    static var lock: BitFlag { BitFlag(bit: 2) }
    /// `MHD_SOLID`: the archive is solid.
    static var solid: BitFlag { BitFlag(bit: 3) }
    /// RAR 1.4's `MHD_PACK_COMMENT`: the comment is packed (and enciphered).
    static var packedComment14: BitFlag { BitFlag(bit: 4) }
    /// `MHD_PROTECT`: the archive has a recovery record.
    static var protect: BitFlag { BitFlag(bit: 6) }
    /// `MHD_PASSWORD`: every block after the main header is encrypted.
    static var password: BitFlag { BitFlag(bit: 7) }
    /// `MHD_FIRSTVOLUME`: the set's first volume (RAR 3.0 and later).
    static var firstVolume: BitFlag { BitFlag(bit: 8) }
}

/// A file or `NEWSUB` service header's flags (`LHD_…`). RAR 1.4's file header has the low three.
enum RAR4FileFlags {
    /// `LHD_SPLIT_BEFORE`: the data continues from the previous volume.
    static var splitBefore: BitFlag { BitFlag(bit: 0) }
    /// `LHD_SPLIT_AFTER`: the data continues in the next volume.
    static var splitAfter: BitFlag { BitFlag(bit: 1) }
    /// `LHD_PASSWORD`: the data is encrypted.
    static var password: BitFlag { BitFlag(bit: 2) }
    /// `LHD_COMMENT`: an old file comment is inside the header.
    static var comment: BitFlag { BitFlag(bit: 3) }
    /// `LHD_SOLID`: the file continues the solid stream.
    static var solid: BitFlag { BitFlag(bit: 4) }
    /// `LHD_WINDOWMASK`: the dictionary bits (64 KiB << bits), or ``directoryWindow``.
    static var window: BitField<Int> { BitField(bits: 5...7) }
    /// `LHD_DIRECTORY`: every window bit set.
    static let directoryWindow = 7
    /// `LHD_LARGE`: high 32 bits of the sizes follow the attributes.
    static var large: BitFlag { BitFlag(bit: 8) }
    /// `LHD_UNICODE`: the name has an encoded Unicode part after a NUL.
    static var unicode: BitFlag { BitFlag(bit: 9) }
    /// `LHD_SALT`: an 8-byte salt follows the name.
    static var salt: BitFlag { BitFlag(bit: 10) }
    /// `LHD_EXTTIME`: extended times follow.
    static var extendedTime: BitFlag { BitFlag(bit: 12) }
}

/// The end-of-archive block's flags (`EARC_…`).
enum RAR4EndFlags {
    /// `EARC_NEXT_VOLUME`: another volume follows.
    static var nextVolume: BitFlag { BitFlag(bit: 0) }
    /// `EARC_DATACRC`: the archive's data CRC follows.
    static var dataCRC: BitFlag { BitFlag(bit: 1) }
    /// `EARC_VOLNUMBER`: the volume's number follows.
    static var volumeNumber: BitFlag { BitFlag(bit: 3) }
}

/// One time's 4 bits of `LHD_EXTTIME`'s flags, shifted down.
enum RAR4ExtendedTime {
    /// The time is present.
    static var present: BitFlag { BitFlag(bit: 3) }
    /// One second more than the DOS time says.
    static var oneSecondMore: BitFlag { BitFlag(bit: 2) }
    /// How many bytes of a 100 ns remainder follow (0–3).
    static var remainderByteCount: BitField<Int> { BitField(bits: 0...1) }
}

/// MS-DOS file attributes (`FILE_ATTRIBUTE_…`).
enum DOSAttributes {
    /// `FILE_ATTRIBUTE_DIRECTORY`.
    static var directory: BitFlag { BitFlag(bit: 4) }
}

extension FileHeader {
    /// The compression field the catalog keeps for a RAR 1.5–4.x entry (``Catalog/rar4Compression(method:windowBits:version:solid:)``).
    var isRAR4: Bool { rar4 != nil }
}

/// Reads RAR 1.5–4.x and RAR 1.4 headers into the same summary and ``FileHeader``s as RAR5's.
enum HeaderParser15 {
    // Block types.
    static let mainType: UInt8 = 0x73
    static let fileType: UInt8 = 0x74
    static let commentType: UInt8 = 0x75
    static let oldServiceType: UInt8 = 0x77
    static let serviceType: UInt8 = 0x7A
    static let endType: UInt8 = 0x7B

    /// unrar's `HOST_UNIX`, `HOST_BEOS`, `HOST_MAX`.
    static let hostUnix: UInt8 = 3
    static let hostBeOS: UInt8 = 5
    static let hostMax: UInt8 = 6

    /// The CRC16 of a block: CRC-32's low 16 bits over `bytes`.
    static func crc16(_ bytes: RawSpan) -> UInt16 {
        UInt16(truncatingIfNeeded: CRC32.checksum(bytes))
    }

    /// A RAR 1.5–4.x host system as RAR5's numbering (0 Windows: DOS, OS/2, Win32, Mac OS's attributes are DOS's; 1
    /// Unix: Unix and BeOS), others kept as stored (6 and up: none defined).
    static func host(_ stored: UInt8) -> UInt64 {
        if stored == hostUnix || stored == hostBeOS { return 1 }
        return stored < hostMax ? 0 : UInt64(stored)
    }

    /// Every block of a RAR 1.5–4.x volume (its signature at `start`), as ``HeaderParser/volume(_:index:into:)`` reads
    /// RAR5's: file and service headers go to `visitor` in order.
    static func volume<Visitor: HeaderVisitor>(
        _ bytes: RawSpan, raw: RawSpan, start: Int, index: Int, crypt: inout HeaderCrypt?, into visitor: inout Visitor
    ) throws(RarError) -> VolumeHeaders {
        var headers = VolumeHeaders()
        headers.start = start
        headers.format = .rar15
        var reader = LittleEndianBytesReader(bytes)
        try rethrowing(as: { _ in RarError.truncated("the signature") }) { () throws(BytesError) in try reader.skip(byteCount: start + 7) }
        var times = DOSTimeConverter()
        // Finding volumes reads headers for their summary only: no times converted.
        let convertsTimes = Visitor.self != SummaryOnly.self
        var sawMain = false
        var archiveSolid = false
        var firstVolumeFlag = false
        var statedNumber: Int?
        var files = 0
        // A file header waits here for the old-style subblocks that follow it (a Unix owner).
        var pending: FileHeader?
        func flush(_ visitor: inout Visitor, _ headers: inout VolumeHeaders) throws(RarError) {
            guard let header = pending else { return }
            pending = nil
            headers.note(header)
            try visitor.visit(header)
        }
        loop: while !reader.isAtEnd {
            var position = reader.byteOffset
            // RAR 1.5 archives may end without an end-of-archive block.
            guard reader.remainingByteCount >= 7 else {
                if sawMain { break }
                throw .truncated("the main header")
            }
            // An encrypted block: its salt, then the header padded to 16 bytes, decrypted into `bytes` (the shadow).
            var padded = 0
            if crypt != nil, position >= crypt!.from {
                padded = try crypt!.decryptRAR3(raw, at: position)
                try rethrowing(as: { _ in RarError.truncated("the header at offset \(position)") }) { () throws(BytesError) in
                    try reader.skip(byteCount: 8)
                }
                position += 8
            }
            let (headCRC, type, flags, headSize) = try rethrowing(as: { _ in RarError.truncated("the header at offset \(position)") }) {
                () throws(BytesError) in
                let headCRC = try reader.read(UInt16.self, as: Byte2.self)
                let type = try reader.read(UInt8.self)
                let flags = try reader.read(UInt16.self, as: Byte2.self)
                return try (headCRC, type, flags, reader.read(Int.self, as: Byte2.self))
            }
            guard headSize >= 7 else { throw .invalidHeader("header at offset \(position) (its size)") }
            let base = position + 7
            let headerEnd = position + headSize
            guard headerEnd <= bytes.byteCount else { throw .truncated("the header at offset \(position)") }
            var header = LittleEndianBytesReader(bytes.extracting(base..<headerEnd))
            try rethrowing(as: { _ in RarError.truncated("the header at offset \(position)") }) { () throws(BytesError) in
                try reader.skip(byteCount: headSize - 7)
            }
            // Past an encrypted header's padding: its data follows.
            if padded > headSize {
                try rethrowing(as: { _ in RarError.truncated("the header at offset \(position)") }) { () throws(BytesError) in
                    try reader.skip(byteCount: padded - headSize)
                }
            }
            let blockEnd = max(headerEnd, position + padded)
            if !sawMain, type != mainType { throw .invalidHeader("archive (a block before the main header)") }
            // Old subblocks and `UOW` service headers belong to the file before them: it waits until they're read.
            if type != oldServiceType, type != serviceType { try flush(&visitor, &headers) }

            switch type {
            case mainType:
                // A second main header is read over the first, as unrar reads it.
                sawMain = true
                // An old-style comment inside the main header isn't covered by its CRC (unrar reads 13 bytes then).
                let hasComment = flags[RAR4MainFlags.comment]
                let crcEnd = hasComment ? min(position + 13, headerEnd) : headerEnd
                // unrar reports a damaged main header and reads on.
                if crc16(bytes.extracting((position + 2)..<crcEnd)) != headCRC { headers.damagedBlocks += 1 }
                headers.main.isVolume = flags[RAR4MainFlags.volume]
                headers.main.isLocked = flags[RAR4MainFlags.lock]
                archiveSolid = flags[RAR4MainFlags.solid]
                headers.main.isSolid = archiveSolid
                headers.main.hasRecoveryRecord = flags[RAR4MainFlags.protect]
                firstVolumeFlag = flags[RAR4MainFlags.firstVolume]
                if hasComment, headSize >= 13 + 13 {
                    headers.oldComment = try embeddedComment(bytes, at: position + 13, end: headerEnd)
                }
                if flags[RAR4MainFlags.password] {
                    // Every block after this one is encrypted (AES-128, a salt before each): nothing more can be read
                    // without the key.
                    var parameters = EncryptionParameters(version: 0, roundsLog2: 0, isHeader: true)
                    parameters.isKnown = false
                    headers.headerEncryption = HeaderEncryption(parameters: parameters)
                    headers.encryptedFrom = headerEnd
                    if crypt == nil {
                        headers.main.volumeNumber = firstVolumeFlag || !headers.main.isVolume ? 0 : -1
                        headers.main.volumeNumberStated = firstVolumeFlag
                        return headers
                    }
                }
            case fileType, serviceType:
                var file = try fileHeader(&header, bytes: bytes, position: position, base: base, headSize: headSize, headCRC: headCRC, flags: flags,
                                          isService: type == serviceType, times: &times, convertsTimes: convertsTimes)
                let packed = file.data.count
                let dataStart = blockEnd
                guard packed <= reader.remainingByteCount else { throw .truncated("the data at offset \(dataStart)") }
                try rethrowing(as: { _ in RarError.truncated("the data at offset \(dataStart)") }) { () throws(BytesError) in
                    try reader.skip(byteCount: packed)
                }
                file.data = dataStart..<(dataStart + packed)
                file.volume = index
                if !file.isService, let fields = file.rar4 {
                    // RAR 1.3–1.5 set no solid flag per file: the archive's says every file after the first continues
                    // (unrar's `FileCount > 1 && Arc.Solid`, directories not counted).
                    if fields.version <= 15 {
                        let solid = archiveSolid && !file.isDirectory && (files > 0 || index > 0)
                        file.compression = Catalog.rar4Compression(method: fields.method, windowBits: fields.windowBits, version: fields.version, solid: solid)
                    }
                    if !file.isDirectory { files += 1 }
                }
                if file.isService, !file.splitBefore, !file.splitAfter, bytes.extracting(file.name).bytesEqual(Self.unixOwnerName.span.bytes) {
                    // `UOW`: the Unix owner of the file before it (unrar's `ExtractUnixOwner30`), not an entry.
                    if pending?.isService == false, let owner = file.rar4?.serviceData.flatMap({ Self.unixOwner(bytes.extracting($0)) }) {
                        pending?.owner = owner
                    }
                    headers.skippedOwners += 1
                } else {
                    try flush(&visitor, &headers)
                    pending = file
                }
            case oldServiceType:
                // An old-style subblock: its data follows (`LONG_BLOCK` size). A Unix owner (`UO`) belongs to the file
                // header before it; the rest (Mac info, BeOS and OS/2 attributes, NTFS ACLs and streams) are skipped.
                let (dataSize, subType) = try rethrowing(as: { _ in RarError.invalidHeader("subblock at offset \(position) (a field runs past its end)") }) {
                    () throws(BytesError) in
                    let dataSize = try header.read(Int.self, as: Byte4.self)
                    let subType = try header.read(UInt16.self, as: Byte2.self)
                    _ = try header.read(Byte.self)
                    return (dataSize, subType)
                }
                if subType == 0x101 {
                    // `UO_HEAD`: name sizes, then the names (its CRC isn't checked: old writers didn't count the names
                    // in the block's size, unrar says).
                    if let owner = owner(&header), pending != nil { pending?.owner = owner }
                } else if crc16(bytes.extracting((position + 2)..<headerEnd)) != headCRC {
                    // unrar notes the damage and reads on.
                    headers.damagedBlocks += 1
                }
                guard dataSize <= reader.remainingByteCount else { throw .truncated("the data at offset \(headerEnd)") }
                try rethrowing(as: { _ in RarError.truncated("the data at offset \(headerEnd)") }) { () throws(BytesError) in
                    try reader.skip(byteCount: dataSize)
                }
            case endType:
                if crc16(bytes.extracting((position + 2)..<headerEnd)) != headCRC { headers.damagedBlocks += 1 }
                headers.hasEnd = true
                headers.nextVolume = flags[RAR4EndFlags.nextVolume]
                // The archive's data CRC (`EARC_DATACRC`), then the volume's number (`EARC_VOLNUMBER`).
                if flags[RAR4EndFlags.dataCRC] { _ = try? header.read(Byte4.self) }
                if flags[RAR4EndFlags.volumeNumber], let number = try? header.read(Int.self, as: Byte2.self) { statedNumber = number }
                break loop
            default:
                // Comment, authenticity, protect (recovery), sign, and unknown blocks: skipped, with their data when
                // they have it (`LONG_BLOCK`).
                if crc16(bytes.extracting((position + 2)..<headerEnd)) != headCRC, type != 0x76, type != 0x79 {
                    headers.damagedBlocks += 1
                }
                if flags[RAR4BlockFlags.longBlock] {
                    let dataSize = try rethrowing(as: { _ in RarError.invalidHeader("block at offset \(position) (a field runs past its end)") }) {
                        () throws(BytesError) in try header.read(Int.self, as: Byte4.self)
                    }
                    guard dataSize <= reader.remainingByteCount else { throw .truncated("the data at offset \(headerEnd)") }
                    try rethrowing(as: { _ in RarError.truncated("the data at offset \(headerEnd)") }) { () throws(BytesError) in
                        try reader.skip(byteCount: dataSize)
                    }
                }
            }
        }
        try flush(&visitor, &headers)
        guard sawMain else { throw .truncated("the main header") }
        // The volume's number: the end block's, else 0 for a first volume (RAR 3's flag, or for RAR 2.x a first file
        // that doesn't continue another, as unrar decides), else unknown.
        if let statedNumber {
            headers.main.volumeNumber = statedNumber
            headers.main.volumeNumberStated = true
        } else if firstVolumeFlag || !headers.main.isVolume || !(headers.continuation?.splitBefore ?? false) {
            headers.main.volumeNumber = 0
            headers.main.volumeNumberStated = firstVolumeFlag || !headers.main.isVolume
        } else {
            headers.main.volumeNumber = -1
            headers.main.volumeNumberStated = false
        }
        return headers
    }

    /// The comment block inside a RAR 1.5–2.x main header (unrar's `HEAD3_CMT`): 13 bytes, then the comment's data.
    private static func embeddedComment(_ bytes: RawSpan, at offset: Int, end: Int) throws(RarError) -> OldComment? {
        var reader = LittleEndianBytesReader(bytes.extracting(offset..<end))
        do throws(BytesError) {
            _ = try reader.read(UInt16.self)
            guard try reader.read(UInt8.self) == commentType else { return nil }
            _ = try reader.read(UInt16.self)
            let size = try Int(reader.read(UInt16.self))
            let unpacked = try Int(reader.read(UInt16.self))
            let version = try reader.read(UInt8.self)
            let method = try reader.read(UInt8.self)
            let crc = try reader.read(UInt16.self)
            guard size >= 13, offset + size <= end else { return nil }
            return OldComment(data: (offset + 13)..<(offset + size), isStored: method == 0x30, unpackedSize: unpacked, version: version, crc: crc)
        } catch {
            return nil
        }
    }

    /// A file or `NEWSUB` service header's fields after the 7 common bytes.
    private static func fileHeader(
        _ header: inout LittleEndianBytesReader, bytes: RawSpan, position: Int, base: Int, headSize: Int, headCRC: UInt16, flags: UInt16,
        isService: Bool, times converter: inout DOSTimeConverter, convertsTimes: Bool
    ) throws(RarError) -> FileHeader {
        let packLow = try header.field(UInt32.self)
        let unpackLow = try header.field(UInt32.self)
        let hostOS = try header.field(UInt8.self)
        let crc = try header.field(UInt32.self)
        let fileTime = try header.field(UInt32.self)
        let version = try header.field(UInt8.self)
        let methodByte = try header.field(UInt8.self)
        let nameSize = try Int(header.field(UInt16.self))
        let attributes = try header.field(UInt32.self)
        var packHigh: UInt32 = 0, unpackHigh: UInt32 = 0
        let large = flags[RAR4FileFlags.large]
        if large {
            packHigh = try header.field(UInt32.self)
            unpackHigh = try header.field(UInt32.self)
        }
        // A size of 0xFFFFFFFF (both halves with `LHD_LARGE`) is unknown: the data ends at its end code.
        let unknownSize = unpackLow == .max && (!large || unpackHigh == .max)
        let packSize = UInt64(packHigh) << 32 | UInt64(packLow)
        guard packSize <= UInt64(Int.max) else { throw .invalidHeader("file header at offset \(position) (its packed size)") }
        // unrar reads at most `MAXPATHSIZE` bytes of a name.
        let name = try header.range(min(nameSize, header.remainingByteCount, HeaderParser.maximumNameSize), base: base)
        var serviceData: Range<Int>?
        if isService {
            // Optional fields between the name and the salt (unrar's `SubData`: its size ignores `LHD_LARGE`'s 8 bytes).
            let subData = headSize - nameSize - 32 - (flags[RAR4FileFlags.salt] ? 8 : 0)
            if subData > 0 { serviceData = try header.range(min(subData, header.remainingByteCount), base: base) }
        }
        var fields = RAR4Fields(version: version, method: methodByte &- 0x30, windowBits: UInt8(flags[RAR4FileFlags.window]))
        fields.unicodeName = flags[RAR4FileFlags.unicode]
        fields.serviceData = serviceData
        let nameBytes = bytes.extracting(name)
        fields.nameEstimate = fields.unicodeName ? nameBytes.firstByteOffset { $0.matching(0) } ?? name.count : name.count
        if flags[RAR4FileFlags.salt] { fields.salt = try header.inlineBytes() }
        var entryTimes = EntryTimes()
        let modification = convertsTimes ? dosTime(fileTime, &converter) : nil
        entryTimes.modification = modification.map { Timestamp(seconds: $0) }
        if flags[RAR4FileFlags.extendedTime] {
            // A damaged extended-time field leaves the DOS time (unrar reads missing bytes as 0).
            try? extendedTimes(&header, base: modification, into: &entryTimes, converter: &converter, convertsTimes: convertsTimes)
        }
        // The CRC covers the whole header, or with an old file comment inside it (`LHD_COMMENT`) only the fields read.
        let crcEnd = flags[RAR4FileFlags.comment] ? base + header.byteOffset : base + header.byteOffset + header.remainingByteCount
        fields.headerDamaged = crc16(bytes.extracting((position + 2)..<crcEnd)) != headCRC

        let isDirectory = !isService && (flags[RAR4FileFlags.window] == RAR4FileFlags.directoryWindow || version < 20 && attributes[DOSAttributes.directory])
        let host = host(hostOS)
        let solid = !isService && flags[RAR4FileFlags.solid]
        var file = FileHeader(
            isService: isService, blockFlags: BlockFlags.split(before: flags[RAR4FileFlags.splitBefore], after: flags[RAR4FileFlags.splitAfter]),
            fileFlags: isDirectory ? 0x01 : 0, unpackedSize: unknownSize ? nil : UInt64(unpackHigh) << 32 | UInt64(unpackLow),
            attributes: UInt64(attributes), crc: crc,
            compression: Catalog.rar4Compression(method: fields.method, windowBits: fields.windowBits, version: version, solid: solid),
            hostOS: host, name: name, data: 0..<Int(packSize), volume: 0
        )
        file.times = entryTimes
        file.rar4 = fields
        if flags[RAR4FileFlags.password] {
            var parameters = EncryptionParameters(version: 0, roundsLog2: 0, isHeader: false)
            if let salt = fields.salt {
                parameters.hasSalt = true
                for byte in 0..<8 {
                    parameters.salt[byte] = salt[byte]
                }
            }
            file.encryption = parameters
        }
        // A RAR 4.x Unix symbolic link: its target is its data.
        if !isService, hostOS == hostUnix, attributes & 0xF000 == 0xA000 {
            file.redirection = Redirection(type: Redirection.Kind.unixSymbolicLink.rawValue, target: 0..<0, isDirectory: false)
        }
        return file
    }

    /// A DOS date and time (date in the high half) as seconds in local time, or `nil`.
    static func dosTime(_ value: UInt32, _ converter: inout DOSTimeConverter) -> Int64? {
        let seconds = converter.time(dosDate: UInt16(truncatingIfNeeded: value >> 16), dosTime: UInt16(truncatingIfNeeded: value))
        guard seconds.isFinite, abs(seconds) < 1e15 else { return nil }
        return Int64(seconds)
    }

    /// `LHD_EXTTIME` (unrar's): 16 flag bits, 4 per time (modification, creation, access, archive): present (8), one
    /// second more (4), and 0–3 bytes of a 100 ns remainder (the high bytes of 24 bits); each time but the modification
    /// starts with its own DOS time.
    private static func extendedTimes(_ header: inout LittleEndianBytesReader, base: Int64?, into times: inout EntryTimes, converter: inout DOSTimeConverter, convertsTimes: Bool) throws(RarError) {
        let flags = try header.field(UInt16.self)
        for time in 0..<3 {
            let mode = UInt32(flags) >> UInt32((3 - time) * 4)
            guard mode[RAR4ExtendedTime.present] else { continue }
            var seconds = base
            if time != 0 {
                let stored = try header.field(UInt32.self)
                seconds = convertsTimes ? dosTime(stored, &converter) : nil
            }
            if mode[RAR4ExtendedTime.oneSecondMore] { seconds = seconds.map { $0 + 1 } }
            let count = mode[RAR4ExtendedTime.remainderByteCount]
            var remainder: UInt32 = 0
            for byte in 0..<count {
                remainder |= try UInt32(header.field(UInt8.self)) << UInt32((byte + 3 - count) * 8)
            }
            guard let seconds else { continue }
            // 100 ns units: up to 1.68 s.
            let nanoseconds = Int64(remainder) * 100
            let stamp = Timestamp(seconds: seconds + nanoseconds / 1_000_000_000, nanoseconds: UInt32(nanoseconds % 1_000_000_000))
            switch time {
            case 0: times.modification = stamp
            case 1: times.creation = stamp
            default: times.access = stamp
            }
        }
    }

    /// An old `UO_HEAD` subblock's owner: two 16-bit name sizes, then the names (cut at a NUL and 255 bytes, as RAR5's).
    private static func owner(_ header: inout LittleEndianBytesReader) -> RarOwner? {
        guard let userSize = try? Int(header.field(UInt16.self)), let groupSize = try? Int(header.field(UInt16.self)),
              let user = try? header.fieldBytes(min(userSize, header.remainingByteCount)),
              let group = try? header.fieldBytes(min(groupSize, header.remainingByteCount))
        else { return nil }
        func name(_ bytes: RawSpan) -> [UInt8]? {
            let end = min(bytes.firstByteOffset { $0.matching(0) } ?? bytes.byteCount, HeaderParser.maximumOwnerNameSize)
            return end == 0 ? nil : [UInt8](copying: bytes.extracting(0..<end))
        }
        return RarOwner(userNameBytes: name(user), groupNameBytes: name(group), userID: nil, groupID: nil)
    }

    /// The `NEWSUB` name of a Unix owner record.
    static let unixOwnerName: [UInt8] = Array("UOW".utf8)

    /// A `UOW` record's owner (unrar's `ExtractUnixOwner30`): the user's name up to a NUL, then the group's, the rest of
    /// the data (cut at a NUL and 255 bytes, as RAR5's names are); no NUL at all is no owner. No numeric IDs.
    static func unixOwner(_ data: RawSpan) -> RarOwner? {
        guard let zero = data.firstByteOffset(where: { $0.matching(0) }) else { return nil }
        func name(_ bytes: RawSpan) -> [UInt8]? {
            let end = min(bytes.firstByteOffset { $0.matching(0) } ?? bytes.byteCount, HeaderParser.maximumOwnerNameSize)
            return end == 0 ? nil : [UInt8](copying: bytes.extracting(0..<end))
        }
        return RarOwner(
            userNameBytes: name(data.extracting(0..<zero)), groupNameBytes: name(data.extracting((zero + 1)..<data.byteCount)), userID: nil,
            groupID: nil
        )
    }

    // MARK: RAR 1.4

    /// Every block of a RAR 1.4 volume (`RE~^` at `start`): a 7-byte main header (its comment after it), then 21-byte
    /// file headers with their names, each followed by its data. No header checksums.
    static func volume14<Visitor: HeaderVisitor>(_ bytes: RawSpan, start: Int, index: Int, into visitor: inout Visitor) throws(RarError) -> VolumeHeaders {
        var headers = VolumeHeaders()
        headers.start = start
        headers.format = .rar14
        guard start + 7 <= bytes.byteCount else { throw .truncated("the main header") }
        var main = LittleEndianBytesReader(bytes.extracting((start + 4)..<(start + 7)))
        let (headSize, flags) = try rethrowing(as: { _ in RarError.truncated("the main header") }) { () throws(BytesError) in
            let headSize = try main.read(Int.self, as: Byte2.self)
            return try (headSize, main.read(Byte.self))
        }
        guard headSize >= 7, start + headSize <= bytes.byteCount else { throw .invalidHeader("main header (its size)") }
        headers.main.isVolume = flags[RAR4MainFlags.volume]
        headers.main.isLocked = flags[RAR4MainFlags.lock]
        headers.main.isSolid = flags[RAR4MainFlags.solid]
        if flags[RAR4MainFlags.comment], start + 9 <= bytes.byteCount {
            // The comment: a 16-bit length, then its bytes (packed, and under the fixed-key Cmt13 cipher, with
            // `MHD_PACK_COMMENT`).
            let length = Int(bytes.load(fromByteOffset: start + 7, as: UInt8.self)) | Int(bytes.load(fromByteOffset: start + 8, as: UInt8.self)) << 8
            let end = min(start + 9 + length, bytes.byteCount)
            headers.oldComment = OldComment(data: (start + 9)..<end, isStored: !flags[RAR4MainFlags.packedComment14], unpackedSize: length, version: 15, crc: nil)
        }
        var converter = DOSTimeConverter()
        var position = start + headSize
        var files = 0
        while position < bytes.byteCount {
            guard bytes.byteCount - position >= 21 else { break }
            var header = LittleEndianBytesReader(bytes.extracting(position..<(position + 21)))
            let (packSize, unpackSize, checksum, size, fileTime, attributes, fileFlags, versionByte, nameSize, method) = try rethrowing(
                as: { _ in RarError.truncated("the header at offset \(position)") }
            ) { () throws(BytesError) in
                let packSize = try header.read(UInt32.self, as: Byte4.self)
                let unpackSize = try header.read(UInt32.self, as: Byte4.self)
                let checksum = try header.read(UInt16.self, as: Byte2.self)
                let size = try header.read(Int.self, as: Byte2.self)
                let fileTime = try header.read(UInt32.self, as: Byte4.self)
                let attributes = try header.read(Byte.self)
                let fileFlags = try header.read(Byte.self)
                let versionByte = try header.read(UInt8.self)
                let nameSize = try header.read(Int.self, as: Byte.self)
                return try (packSize, unpackSize, checksum, size, fileTime, attributes, fileFlags, versionByte, nameSize, header.read(UInt8.self))
            }
            guard size >= 21 else { throw .invalidHeader("file header at offset \(position) (its size)") }
            guard position + 21 + nameSize <= bytes.byteCount else { throw .truncated("the header at offset \(position)") }
            let name = (position + 21)..<(position + 21 + nameSize)
            let dataStart = position + size
            guard dataStart <= bytes.byteCount, Int(packSize) <= bytes.byteCount - dataStart else {
                throw .truncated("the data at offset \(dataStart)")
            }
            let version: UInt8 = versionByte == 2 ? 13 : 10
            let isDirectory = attributes[DOSAttributes.directory]
            var fields = RAR4Fields(version: version, method: method, windowBits: 0)
            fields.rar14Checksum = true
            fields.nameEstimate = nameSize
            // unrar's `FileCount > 1 && Arc.Solid`: files before it, directories not counted.
            let solid = headers.main.isSolid && !isDirectory && (files > 0 || index > 0)
            var file = FileHeader(
                isService: false, blockFlags: BlockFlags.split(before: fileFlags[RAR4FileFlags.splitBefore], after: fileFlags[RAR4FileFlags.splitAfter]),
                fileFlags: isDirectory ? 0x01 : 0, unpackedSize: UInt64(unpackSize), attributes: UInt64(attributes.rawValue),
                crc: UInt32(checksum), compression: Catalog.rar4Compression(method: method, windowBits: 0, version: version, solid: solid),
                hostOS: 0, name: name, data: dataStart..<(dataStart + Int(packSize)), volume: index
            )
            file.rar4 = fields
            if let seconds = dosTime(fileTime, &converter) { file.times.modification = Timestamp(seconds: seconds) }
            if fileFlags[RAR4FileFlags.password] {
                file.encryption = EncryptionParameters(version: 0, roundsLog2: 0, isHeader: false)
            }
            if !isDirectory { files += 1 }
            headers.note(file)
            try visitor.visit(file)
            position = dataStart + Int(packSize)
        }
        headers.main.volumeNumber = !headers.main.isVolume || !(headers.continuation?.splitBefore ?? false) ? 0 : -1
        headers.main.volumeNumberStated = !headers.main.isVolume
        return headers
    }
}

// MARK: Names

extension Catalog {
    /// A RAR 1.5–4.x compression field as the catalog keeps it (RAR5's bit positions where they mean the same): solid
    /// (bit 6), method (7–9; a method byte past 5 is kept whole in bits 24–31), dictionary bits (10–12), unpack version
    /// (16–23).
    static func rar4Compression(method: UInt8, windowBits: UInt8, version: UInt8, solid: Bool) -> UInt64 {
        var value = UInt64(min(method, 7)) << 7 | UInt64(windowBits & 7) << 10 | UInt64(version) << 16 | UInt64(method) << 24
        if solid { value |= 0x40 }
        return value
    }

    /// A RAR 1.5–4.x name as a path, appended: `LHD_UNICODE`'s encoded name when it decodes to anything (else the
    /// bytes before its NUL), otherwise the bytes up to a NUL as UTF-8 when they're valid, else as code page 437 (a
    /// documented difference: unrar on Unix keeps the raw bytes, which APFS can't take as a name). `\` and `/` are both
    /// separators (`/`).
    static func appendRAR4Path(_ name: RawSpan, unicode: Bool, into names: inout [UInt8]) {
        let start = names.count
        let zero = name.firstByteOffset { $0.matching(0) }
        if unicode, let zero, zero + 1 < name.byteCount {
            decodeUnicodeName(name, encoded: zero + 1, into: &names)
        }
        if names.count == start {
            let narrow = name.extracting(0..<(zero ?? name.byteCount))
            if narrow.utf8ValidPrefixByteCount == narrow.byteCount {
                names.append(copying: narrow)
            } else {
                CodePage437.appendUTF8(of: Span(viewing: narrow), to: &names)
            }
        }
        for index in start..<names.count where names[index] == UInt8(ascii: "\\") {
            names[index] = UInt8(ascii: "/")
        }
    }

    /// unrar's `EncodeFileName::Decode`: the UTF-16 name from `name`'s bytes after its NUL (`encoded`), appended as
    /// UTF-8, ending at a 0 unit or a surrogate that doesn't pair (where unrar's conversion stops). Every read is
    /// bounded by the field: a name whose encoding runs past it ends there.
    static func decodeUnicodeName(_ name: RawSpan, encoded: Int, into names: inout [UInt8]) {
        let size = name.byteCount
        func byte(_ index: Int) -> UInt32 { UInt32(name.load(fromByteOffset: index, as: UInt8.self)) }
        var position = encoded
        var output = 0
        var ended = false
        var high: UInt32?
        /// Appends one UTF-16 unit (unrar's `DecPos` counts units).
        func emit(_ unit: UInt32) {
            output += 1
            guard !ended else { return }
            if let pending = high {
                high = nil
                if unit >= 0xDC00, unit < 0xE000 {
                    let scalar = 0x10000 + ((pending - 0xD800) << 10) + (unit - 0xDC00)
                    UTF8.encode(Unicode.Scalar(scalar)!) { names.append($0) }
                    return
                }
                ended = true
                return
            }
            if unit == 0 || unit >= 0xDC00 && unit < 0xE000 {
                ended = true
            } else if unit >= 0xD800, unit < 0xDC00 {
                high = unit
            } else {
                UTF8.encode(Unicode.Scalar(unit)!) { names.append($0) }
            }
        }
        guard position < size else { return }
        let highByte = byte(position)
        position += 1
        var flags: UInt32 = 0
        var flagBits = 0
        while position < size, !ended {
            if flagBits == 0 {
                flags = byte(position)
                position += 1
                flagBits = 8
            }
            switch flags >> 6 & 3 {
            case 0:
                guard position < size else { break }
                emit(byte(position))
                position += 1
            case 1:
                guard position < size else { break }
                emit(byte(position) + highByte << 8)
                position += 1
            case 2:
                guard position + 1 < size else { break }
                emit(byte(position) + byte(position + 1) << 8)
                position += 2
            default:
                guard position < size else { break }
                var length = Int(byte(position))
                position += 1
                if length & 0x80 != 0 {
                    guard position < size else { break }
                    let correction = byte(position)
                    position += 1
                    length = (length & 0x7F) + 2
                    while length > 0, output < size {
                        emit((byte(output) + correction) & 0xFF + highByte << 8)
                        length -= 1
                    }
                } else {
                    length += 2
                    while length > 0, output < size {
                        emit(byte(output))
                        length -= 1
                    }
                }
            }
            flags = flags << 2 & 0xFF
            flagBits -= 2
        }
    }
}

extension Catalog {
    /// A stored old-style comment's bytes as text, appended: up to a NUL; UTF-8 when valid, else code page 437.
    static func appendCommentText(_ bytes: RawSpan, into text: inout [UInt8]) {
        let end = bytes.firstByteOffset { $0.matching(0) } ?? bytes.byteCount
        let comment = bytes.extracting(0..<end)
        if comment.utf8ValidPrefixByteCount == comment.byteCount {
            text.append(copying: comment)
            return
        }
        CodePage437.appendUTF8(of: Span(viewing: comment), to: &text)
    }
}
