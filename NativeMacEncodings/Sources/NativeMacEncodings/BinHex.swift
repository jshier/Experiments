import Bytes
import BytesMacros
import Disk

/// BinHex 4.0 (`.hqx`): a banner line, `(This file must be converted with BinHex 4.0)`, then text between two colons in
/// a 64-character alphabet (line breaks and spaces anywhere), 6 bits a character. The bytes are run-length encoded
/// (`0x90 n`: the byte before repeated to `n` in all; `0x90 0x00`: 0x90 itself), and hold, one after another:
///
///     name length (1–63) | name (Mac Roman) | version (0) | type | creator | Finder flags (16 bits)
///     | data fork length | resource fork length (32 bits each, big-endian) | CRC-16 of all that
///     | data fork | its CRC-16 | resource fork | its CRC-16
///
/// The run-length encoding runs over the whole sequence: a run can cross from one part into the next.
enum BinHex {
    /// The banner, as Apple's `binhex` and unar look for it (case and spacing exact; anywhere in the file: both found
    /// it after 100 KB of mail headers).
    static let banner: StaticString = "(This file must be converted with BinHex"

    /// Where the encoded text starts: after the `:` that follows the banner.
    ///
    /// - Returns: The offset of the first character after that colon, or `nil` if there's no banner or no colon.
    static func textStart(in input: RawSpan) -> Int? {
        guard let found = input.firstByteOffset(of: banner.bytes) else { return nil }
        // The banner's line ends; the text starts at the next line beginning with ":" (after blank lines, if any).
        return input.firstByteOffset(where: { $0.matching(0x3A) }, from: found &+ banner.utf8CodeUnitCount).map { $0 &+ 1 }
    }

    /// A decoded header.
    struct Header {
        /// The name's bytes, the first `nameCount` of these (held inline: decoding a header allocates nothing).
        var nameStorage: InlineArray<63, UInt8>
        var nameCount: Int
        var finderInfo: FinderInfo

        /// A copy of the name's bytes.
        var name: [UInt8] {
            [UInt8](copying: nameStorage.span.bytes.extracting(first: nameCount))
        }

        var dataLength: Int
        var resourceLength: Int
    }

    /// The header's fields after the name, before its CRC-16 (which covers them, the name, and its length).
    @BinaryRecord(.bigEndian)
    struct Fields {
        /// The format's version, 0; not checked.
        @Field(Byte.self) var version: UInt8
        @Field(Byte4.self) var type: FourCharacterCode
        @Field(Byte4.self) var creator: FourCharacterCode
        @Field(Byte2.self) var flags: UInt16
        @Field(Byte4.self) var dataLength: Int
        @Field(Byte4.self) var resourceLength: Int
    }
}

/// The run-length-decoded bytes of a BinHex file's text, read a part at a time: characters gathered (line breaks and
/// spaces dropped) into a staging buffer, decoded 64 at a time by ``SixBit``'s kernel, then expanded.
///
/// No allocation: the staging and decoded buffers are the caller's (``init(text:staging:)``).
///
/// `@safe`: it holds buffers over the caller's mapping and staging memory, read and written only through spans made inside
/// each call; the caller keeps both alive while the stream is used (``init(text:staging:)``'s contract).
@safe
struct BinHexStream: ~Copyable {
    /// The encoded text, from after the opening colon to the end of the input: a mapping the caller keeps alive.
    private let text: UnsafeRawBufferPointer
    /// The next character to gather.
    private(set) var position = 0
    /// Keeps the text asked for ahead of `position`, for a decoder that reads to its end (``BinHexDecoder/readAhead(of:from:)``),
    /// and where the text starts in its file.
    private var readAhead: MappedFile.ReadAhead?
    private var textStart = 0
    /// The closing colon was reached (or the input's end: then the text is cut short).
    private var gatheredAll = false
    private var sawClosingColon = false

    /// Characters gathered: up to `charactersCapacity`, the last 0–3 of a pass carried to the front for the next.
    private let characters: UnsafeMutableRawPointer
    private let charactersCapacity: Int
    private var characterCount = 0
    /// Decoded bytes, before the run-length expansion: `decoded[decodedStart..<decodedEnd]` not yet expanded.
    private let decoded: UnsafeMutableRawPointer
    private let decodedCapacity: Int
    private var decodedStart = 0
    private var decodedEnd = 0

    // The run-length state.
    /// The last byte produced (the one a run repeats), or -1 before any.
    private var previous = -1
    /// Repetitions of `previous` still to produce.
    private var pendingRepeats = 0
    /// A 0x90 was the last decoded byte: its count is the next.
    private var markerPending = false

    /// The staging bytes extraction gives a stream: 64 KiB of characters and the 48 KiB they decode to.
    static let stagingByteCount = (64 << 10) / 4 * 7

    /// - Parameters:
    ///   - text: The encoded text: a mapping the caller keeps alive.
    ///   - staging: Memory for the characters gathered (four sevenths of it, in whole groups) and the bytes they decode
    ///     to (the rest): at least 7 bytes, the caller's alone, alive while the stream is used.
    init(text: UnsafeRawBufferPointer, staging: UnsafeMutableRawBufferPointer) {
        // Unsafe: stores the caller's buffers. Safe: a mapping and staging memory the caller keeps alive while this
        // uses them (this initializer's contract); the two staging parts don't overlap.
        unsafe self.text = text
        let groups = staging.count / 7
        precondition(groups > 0, "BinHex staging under 7 bytes")
        charactersCapacity = groups &* 4
        decodedCapacity = groups &* 3
        unsafe characters = staging.baseAddress!
        unsafe decoded = staging.baseAddress! + groups &* 4
    }

    /// The most bytes what's left can expand to: a run (`x 0x90 0xFF`) turns 3 bytes (4 characters) into 255, so at
    /// most 64 a character not yet decoded and 85 a byte decoded and not yet expanded, and the repetitions pending.
    var mostRemaining: Int {
        // Unsafe: the buffer's count. Safe: a stored integer, no memory read.
        let characters = unsafe text.count &- position &+ characterCount
        let decodedBytes = decodedEnd &- decodedStart
        guard characters < Int.max / 128, decodedBytes < Int.max / 128 else { return Int.max }
        return characters &* 64 &+ decodedBytes &* 85 &+ pendingRepeats
    }

    /// Asks for the text, which starts at `start` in `file`, from here on ahead of each read.
    mutating func readAhead(of file: MappedFile, from start: Int) {
        textStart = start
        readAhead = MappedFile.ReadAhead(file, (start &+ position)..<file.count, readsWhole: true)
    }

    /// Whether the text ended at its closing colon (rather than at the end of the input).
    var endedAtColon: Bool { sawClosingColon }

    /// Expands up to `count` bytes into `output`.
    ///
    /// - Returns: The bytes produced: `count`, or fewer only at the end of the text.
    /// - Throws: ``MacEncodingError/invalid(_:)`` for a character outside the alphabet or a run with no byte before it.
    mutating func read(into output: inout OutputRawSpan, count: Int) throws(MacEncodingError) -> Int {
        precondition(output.freeCapacity >= count, "no room for the bytes asked for")
        if readAhead != nil { readAhead!.advance(to: textStart &+ position) }
        var produced = 0
        while produced < count {
            if pendingRepeats > 0 {
                let run = min(pendingRepeats, count &- produced)
                output.append(repeating: UInt8(truncatingIfNeeded: previous), count: run, as: UInt8.self)
                pendingRepeats &-= run
                produced &+= run
                continue
            }
            if decodedStart == decodedEnd {
                guard try refill() else { break }
                continue
            }
            // Unsafe: a span over the decoded bytes not yet expanded. Safe: within the storage (`decodedEnd` is at
            // most its size), written by `refill`; the storage lives as long as `self`, and nothing writes it while
            // the span is used (it ends with this iteration).
            let pending = unsafe RawSpan(_unsafeStart: decoded + decodedStart, byteCount: decodedEnd &- decodedStart)
            if markerPending {
                markerPending = false
                try marker(count: pending.byte(at: 0), output: &output, produced: &produced)
                decodedStart &+= 1
                continue
            }
            // Literal bytes up to the next marker, as many as fit.
            let window = pending.extracting(first: min(pending.byteCount, count &- produced))
            let literal = window.firstByteOffset(where: { $0.matching(0x90) }) ?? window.byteCount
            if literal > 0 {
                output.append(copying: window.extracting(first: literal))
                previous = Int(window.byte(at: literal &- 1))
                produced &+= literal
                decodedStart &+= literal
                continue
            }
            // A marker: its count is the next byte, which may be in the next pass.
            if pending.byteCount < 2 {
                markerPending = true
                decodedStart &+= 1
                continue
            }
            try marker(count: pending.byte(at: 1), output: &output, produced: &produced)
            decodedStart &+= 2
        }
        return produced
    }

    /// A marker's count: 0 is a literal 0x90 (room for it is there: `produced < count` when a marker is reached);
    /// otherwise the byte before repeats to `count` in all.
    private mutating func marker(count: UInt8, output: inout OutputRawSpan, produced: inout Int) throws(MacEncodingError) {
        if count == 0 {
            output.append(UInt8(0x90), as: UInt8.self)
            previous = 0x90
            produced &+= 1
        } else {
            guard previous >= 0 else { throw .invalid("BinHex data (a run with no byte before it)") }
            pendingRepeats = Int(count) &- 1
        }
    }

    /// Gathers the next characters and decodes them.
    ///
    /// - Returns: `false` at the end of the text (nothing more to decode).
    private mutating func refill() throws(MacEncodingError) -> Bool {
        decodedStart = 0
        decodedEnd = 0
        if !gatheredAll { gather() }
        // Whole groups, unless this is the last pass: then everything (a last group of 2 or 3 characters).
        let usable = gatheredAll ? characterCount : characterCount & ~3
        guard usable > 0 else {
            characterCount = 0
            return false
        }
        // Unsafe: spans over the staging buffers. Safe: within each (`usable` characters gathered; their bytes are at
        // most three quarters of that, the decoded buffer's size); both live as long as `self`, and nothing else
        // touches them during this call.
        let gathered = unsafe RawSpan(_unsafeStart: characters, byteCount: usable)
        var writer = AlignedBytesWriter(unsafe MutableRawSpan(_unsafeStart: decoded, byteCount: decodedCapacity))
        guard SixBit.decode(gathered, .binHex, into: &writer) else {
            throw .invalid("BinHex data (a character outside BinHex's alphabet)")
        }
        decodedEnd = writer.byteCount
        // The 0–3 characters of a group cut by the pass, to the front.
        let rest = characterCount &- usable
        // Unsafe: moves up to 3 bytes within the staging buffer. Safe: both ranges are within its gathered bytes.
        if rest > 0 { unsafe characters.copyMemory(from: characters + usable, byteCount: rest) }
        characterCount = rest
        return decodedEnd > 0 || !gatheredAll
    }

    /// Copies characters from the text into the staging buffer, dropping line breaks, spaces, and tabs, until it's
    /// full or the closing colon.
    private mutating func gather() {
        // Unsafe: spans over the mapping and the staging buffer. Safe: the mapping is the caller's, alive while this
        // reads it; the staging buffer is `self`'s; both spans end with this call.
        let input = unsafe RawSpan(_unsafeBytes: text)
        // The pointer bound first: a span made from a stored `RawStorage`'s `base` directly crashed Swift 6.4.4's
        // optimizer (CopyPropagation's ownership check); kept now that the staging is the caller's.
        let base = unsafe characters
        var staging = unsafe MutableRawSpan(_unsafeStart: base, byteCount: charactersCapacity)
        let count = input.byteCount
        var offset = position
        while offset < count, characterCount < charactersCapacity {
            // A run of characters up to the next space, line break, or colon.
            let room = charactersCapacity &- characterCount
            let window = input.extracting(offset..<min(count, offset &+ room))
            let run = window.firstByteOffset(where: { Self.isBreak($0) }) ?? window.byteCount
            if run > 0 {
                staging.copyBytes(from: window.extracting(first: run), toByteOffset: characterCount)
                characterCount &+= run
                offset &+= run
                continue
            }
            let byte = input.byte(at: offset)
            offset &+= 1
            if byte == 0x3A {
                sawClosingColon = true
                gatheredAll = true
                break
            }
        }
        if offset >= count { gatheredAll = true }
        position = offset
    }

    /// Bytes that end a run of characters: line feed, carriage return, space, tab, and the closing colon.
    @inline(__always)
    static func isBreak(_ lanes: ByteLanes) -> ByteMatches {
        (lanes.matching(0x0A) | lanes.matching(0x0D)) | (lanes.matching(0x20) | lanes.matching(0x09)) | lanes.matching(0x3A)
    }
}

/// A BinHex file's parts, read in order from its ``BinHexStream``: the header (checked at `init`), the data fork a
/// piece at a time (its CRC kept as it goes), its CRC, the resource fork, its CRC.
struct BinHexDecoder: ~Copyable {
    private var stream: BinHexStream
    let header: BinHex.Header
    /// Data fork bytes not yet read.
    private(set) var dataRemaining: Int
    private var dataCRC = CRC16()
    /// Resource fork bytes not yet read through ``readResource(into:count:)``.
    private(set) var resourceRemaining: Int
    private var resourceCRC = CRC16()

    /// For a decoder about to read its forks: the text, which starts at `start` in `file`, is asked for ahead of it.
    mutating func readAhead(of file: MappedFile, from start: Int) {
        stream.readAhead(of: file, from: start)
    }

    /// Reads and checks the header.
    ///
    /// - Parameter text: The encoded text, from after the opening colon (``BinHex/textStart(in:)``) to the input's end:
    ///   a mapping the caller keeps alive.
    /// - Throws: ``MacEncodingError/truncated(_:)``, ``MacEncodingError/invalid(_:)``, or
    ///   ``MacEncodingError/checksumMismatch(_:expected:actual:)`` for the header.
    init(text: UnsafeRawBufferPointer, staging: UnsafeMutableRawBufferPointer) throws(MacEncodingError) {
        // Unsafe: passes the caller's buffers on. Safe: the caller keeps the mapping and the staging memory alive (this
        // initializer's contract).
        var stream = unsafe BinHexStream(text: text, staging: staging)
        // Name length, name (1–63 bytes), then 19 bytes of fields (version 1, type 4, creator 4, flags 2, lengths 8) and
        // the CRC.
        var bytes = InlineArray<85, UInt8>(repeating: 0)
        var output = bytes.mutableSpan
        let nameLength = try output.withOutputRawSpan { output throws(MacEncodingError) -> Int in
            guard try stream.read(into: &output, count: 1) == 1 else { throw .truncated("BinHex header") }
            return Int(output.bytes.byte(at: 0))
        }
        guard nameLength >= 1, nameLength <= 63 else { throw .invalid("BinHex header (a name of \(nameLength) bytes)") }
        let rest = nameLength + 19 + 2
        try output.withOutputRawSpan(overwritingFrom: 1) { output throws(MacEncodingError) in
            guard try stream.read(into: &output, count: rest) == rest else { throw .truncated("BinHex header") }
        }
        // The name's length, the name, the fields; the CRC of all three after them.
        var reader = AlignedBytesReader(bytes.span.bytes)
        let start = reader.position
        // 1 + 63 + 19 + 2 bytes, read from as many: can't throw.
        let (fields, expected) = try rethrowing(as: { _ in MacEncodingError.invalid("BinHex header") }) {
            () throws(BytesError) -> (BinHex.Fields, UInt16) in
            try reader.skip(byteCount: 1 + nameLength)
            return try (reader.read(BinHex.Fields.self), reader.peek(Byte2.self, .bigEndian))
        }
        // The CRC follows the bytes it covers: checked where it starts.
        guard (try? reader.expectChecksum(CRC16.self, since: start, equals: expected)) != nil else {
            throw .checksumMismatch("BinHex header", expected: expected, actual: CRC16.checksum(reader.bytes(since: start)))
        }
        var finderInfo = FinderInfo()
        finderInfo.type = fields.type
        finderInfo.creator = fields.creator
        finderInfo.flags = fields.flags & FinderInfo.keptFlags
        // A claim is believed only as far as the text can expand: a 0x90 run turns 3 bytes (4 characters) into 255.
        guard fields.dataLength + fields.resourceLength <= stream.mostRemaining else {
            throw .truncated("BinHex data (the forks it claims can't fit in what's left)")
        }
        var name = InlineArray<63, UInt8>(repeating: 0)
        for index in 0..<nameLength {
            name[index] = bytes[1 + index]
        }
        header = BinHex.Header(
            nameStorage: name, nameCount: nameLength, finderInfo: finderInfo, dataLength: fields.dataLength,
            resourceLength: fields.resourceLength
        )
        dataRemaining = fields.dataLength
        resourceRemaining = fields.resourceLength
        self.stream = stream
    }

    /// Reads up to `count` bytes of the data fork into `output`.
    ///
    /// - Returns: The bytes read: `min(count, dataRemaining)`.
    /// - Throws: ``MacEncodingError/truncated(_:)`` if the text ends first; the stream's errors.
    mutating func readData(into output: inout OutputRawSpan, count: Int) throws(MacEncodingError) -> Int {
        let wanted = min(count, dataRemaining)
        guard wanted > 0 else { return 0 }
        let start = output.byteCount
        let read = try stream.read(into: &output, count: wanted)
        guard read == wanted else { throw .truncated("BinHex data fork") }
        dataCRC.update(output.bytes.extracting(start..<(start + read)))
        dataRemaining -= read
        return read
    }

    /// After the whole data fork: reads its CRC and checks it.
    mutating func finishData() throws(MacEncodingError) {
        precondition(dataRemaining == 0, "the data fork isn't read")
        let expected = try readCRC("data fork")
        guard expected == dataCRC.value else { throw .checksumMismatch("BinHex data fork", expected: expected, actual: dataCRC.value) }
    }

    /// After the whole data fork: reads its CRC.
    ///
    /// - Returns: The mismatch, if the CRC doesn't match (not thrown: a read of the resource fork alone goes on).
    /// - Throws: ``MacEncodingError/truncated(_:)`` if the text ends first.
    mutating func finishDataReportingMismatch() throws(MacEncodingError) -> MacEncodingError? {
        precondition(dataRemaining == 0, "the data fork isn't read")
        let expected = try readCRC("data fork")
        return expected == dataCRC.value ? nil : .checksumMismatch("BinHex data fork", expected: expected, actual: dataCRC.value)
    }

    /// After the data fork's CRC: reads up to `count` bytes of the resource fork into `output`, its CRC kept as it goes.
    ///
    /// - Returns: The bytes read: `min(count, resourceRemaining)`.
    /// - Throws: ``MacEncodingError/truncated(_:)`` if the text ends first; the stream's errors.
    mutating func readResource(into output: inout OutputRawSpan, count: Int) throws(MacEncodingError) -> Int {
        let wanted = min(count, resourceRemaining)
        guard wanted > 0 else { return 0 }
        let start = output.byteCount
        let read = try stream.read(into: &output, count: wanted)
        guard read == wanted else { throw .truncated("BinHex resource fork") }
        resourceCRC.update(output.bytes.extracting(start..<(start + read)))
        resourceRemaining -= read
        return read
    }

    /// After the whole resource fork has been read through ``readResource(into:count:)``: reads its CRC.
    ///
    /// - Returns: The mismatch, if the CRC doesn't match.
    mutating func finishResourceReportingMismatch() throws(MacEncodingError) -> MacEncodingError? {
        precondition(resourceRemaining == 0, "the resource fork isn't read")
        let expected = try readCRC("resource fork")
        return expected == resourceCRC.value ? nil : .checksumMismatch("BinHex resource fork", expected: expected, actual: resourceCRC.value)
    }

    /// After the data fork's CRC: the resource fork, its CRC checked.
    ///
    /// - Throws: ``MacEncodingError/tooLarge(_:limit:)`` past `limit`; ``MacEncodingError/truncated(_:)``,
    ///   ``MacEncodingError/checksumMismatch(_:expected:actual:)``, the stream's errors.
    mutating func readResourceFork(limit: Int) throws(MacEncodingError) -> [UInt8] {
        let length = header.resourceLength
        guard length <= limit else { throw .tooLarge("resource fork", limit: limit) }
        var fork: [UInt8] = []
        // Grown as it's decoded: the length is a claim (a reserve from it is capped).
        fork.reserveCapacity(min(length, 1 << 20))
        var remaining = length
        while remaining > 0 {
            let piece = min(remaining, 1 << 20)
            let read = try fork.append(writingUpTo: piece) { output throws(MacEncodingError) -> Int in
                try stream.read(into: &output, count: piece)
            }
            guard read == piece else { throw .truncated("BinHex resource fork") }
            remaining -= read
        }
        let expected = try readCRC("resource fork")
        let resourceCRC = CRC16.checksum(fork.span.bytes)
        guard expected == resourceCRC else { throw .checksumMismatch("BinHex resource fork", expected: expected, actual: resourceCRC) }
        return fork
    }

    /// After the data fork's CRC: the resource fork read through `scratch` (any size) and dropped, its CRC kept as it
    /// streams and checked.
    ///
    /// - Throws: ``MacEncodingError/truncated(_:)``, ``MacEncodingError/checksumMismatch(_:expected:actual:)``, the
    ///   stream's errors.
    mutating func checkResourceFork(through scratch: inout MutableRawSpan) throws(MacEncodingError) {
        var crc = CRC16()
        var remaining = header.resourceLength
        while remaining > 0 {
            let piece = min(remaining, scratch.byteCount)
            try scratch.withOutputRawSpan { output throws(MacEncodingError) in
                guard try stream.read(into: &output, count: piece) == piece else { throw .truncated("BinHex resource fork") }
                crc.update(output.bytes)
            }
            remaining -= piece
        }
        let expected = try readCRC("resource fork")
        guard expected == crc.value else { throw .checksumMismatch("BinHex resource fork", expected: expected, actual: crc.value) }
    }

    /// Whether the text ended at its closing colon.
    var endedAtColon: Bool { stream.endedAtColon }

    private mutating func readCRC(_ part: String) throws(MacEncodingError) -> UInt16 {
        var pair = InlineArray<2, UInt8>(repeating: 0)
        var span = pair.mutableSpan
        let read = try span.withOutputRawSpan { output throws(MacEncodingError) -> Int in
            try stream.read(into: &output, count: 2)
        }
        guard read == 2 else { throw .truncated("BinHex \(part)'s CRC") }
        return UInt16(pair[0]) << 8 | UInt16(pair[1])
    }
}
