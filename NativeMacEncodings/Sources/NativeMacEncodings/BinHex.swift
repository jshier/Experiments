import Bytes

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
    static let banner = "(This file must be converted with BinHex"

    /// Where the encoded text starts: after the `:` that follows the banner.
    ///
    /// - Returns: The offset of the first character after that colon, or `nil` if there's no banner or no colon.
    static func textStart(in input: RawSpan) -> Int? {
        guard let banner = firstOffset(of: banner, in: input) else { return nil }
        // The banner's line ends; the text starts at the next line beginning with ":" (after blank lines, if any).
        var offset = banner &+ Self.banner.utf8.count
        while offset < input.byteCount {
            let byte = input.load(fromByteOffset: offset, as: UInt8.self)
            if byte == 0x3A { return offset &+ 1 }
            offset &+= 1
        }
        return nil
    }

    /// The offset of `text`'s first occurrence in `input`.
    static func firstOffset(of text: String, in input: RawSpan) -> Int? {
        let pattern = Array(text.utf8)
        let first = pattern[0]
        var start = 0
        while start &+ pattern.count <= input.byteCount {
            guard let found = input.extracting(droppingFirst: start).firstByteOffset(where: { $0.matching(first) }) else { return nil }
            let candidate = start &+ found
            guard candidate &+ pattern.count <= input.byteCount else { return nil }
            if input.extracting(candidate..<(candidate &+ pattern.count)).bytesEqual(pattern.span.bytes) { return candidate }
            start = candidate &+ 1
        }
        return nil
    }

    /// A decoded header.
    struct Header {
        var name: [UInt8]
        var finderInfo: FinderInfo
        var dataLength: Int
        var resourceLength: Int
    }
}

/// The run-length-decoded bytes of a BinHex file's text, read a part at a time: characters gathered (line breaks and
/// spaces dropped) into a staging buffer, decoded 64 at a time by ``SixBit``'s kernel, then expanded.
///
/// No allocation after `init`: the staging and decoded buffers are made once.
///
/// `@safe`: it holds a buffer over the caller's mapping, read only through spans made inside each call; the caller keeps
/// the mapping alive while the stream is used (``init(text:)``'s contract).
@safe
struct BinHexStream: ~Copyable {
    /// The encoded text, from after the opening colon to the end of the input: a mapping the caller keeps alive.
    private let text: UnsafeRawBufferPointer
    /// The next character to gather.
    private(set) var position = 0
    /// The closing colon was reached (or the input's end: then the text is cut short).
    private var gatheredAll = false
    private var sawClosingColon = false

    /// Characters gathered: up to `stagingCapacity`, the last 0–3 of a pass carried to the front for the next.
    private let characters: RawStorage
    private var characterCount = 0
    /// Decoded bytes, before the run-length expansion: `decoded[decodedStart..<decodedEnd]` not yet expanded.
    private let decoded: RawStorage
    private var decodedStart = 0
    private var decodedEnd = 0

    // The run-length state.
    /// The last byte produced (the one a run repeats), or -1 before any.
    private var previous = -1
    /// Repetitions of `previous` still to produce.
    private var pendingRepeats = 0
    /// A 0x90 was the last decoded byte: its count is the next.
    private var markerPending = false

    static let stagingCapacity = 64 << 10

    init(text: UnsafeRawBufferPointer) {
        // Unsafe: stores the caller's buffer. Safe: a mapping the caller keeps alive while this reads it.
        unsafe self.text = text
        characters = RawStorage(byteCount: Self.stagingCapacity)
        decoded = RawStorage(byteCount: Self.stagingCapacity / 4 * 3)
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

    /// Whether the text ended at its closing colon (rather than at the end of the input).
    var endedAtColon: Bool { sawClosingColon }

    /// Expands up to `count` bytes into `output`.
    ///
    /// - Returns: The bytes produced: `count`, or fewer only at the end of the text.
    /// - Throws: ``MacEncodingError/invalid(_:)`` for a character outside the alphabet or a run with no byte before it.
    mutating func read(into output: inout OutputRawSpan, count: Int) throws(MacEncodingError) -> Int {
        precondition(output.freeCapacity >= count, "no room for the bytes asked for")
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
            let pending = unsafe RawSpan(_unsafeStart: decoded.base + decodedStart, byteCount: decodedEnd &- decodedStart)
            if markerPending {
                markerPending = false
                try marker(count: pending.load(fromByteOffset: 0, as: UInt8.self), output: &output, produced: &produced)
                decodedStart &+= 1
                continue
            }
            // Literal bytes up to the next marker, as many as fit.
            let window = pending.extracting(first: min(pending.byteCount, count &- produced))
            let literal = window.firstByteOffset(where: { $0.matching(0x90) }) ?? window.byteCount
            if literal > 0 {
                output.append(copying: window.extracting(first: literal))
                previous = Int(window.load(fromByteOffset: literal &- 1, as: UInt8.self))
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
            try marker(count: pending.load(fromByteOffset: 1, as: UInt8.self), output: &output, produced: &produced)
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
        let gathered = unsafe RawSpan(_unsafeStart: characters.base, byteCount: usable)
        var writer = AlignedBytesWriter(unsafe MutableRawSpan(_unsafeStart: decoded.base, byteCount: decoded.byteCount))
        guard SixBit.decode(gathered, .binHex, into: &writer) else {
            throw .invalid("BinHex data (a character outside BinHex's alphabet)")
        }
        decodedEnd = writer.byteCount
        // The 0–3 characters of a group cut by the pass, to the front.
        let rest = characterCount &- usable
        // Unsafe: moves up to 3 bytes within the staging buffer. Safe: both ranges are within its gathered bytes.
        if rest > 0 { unsafe characters.base.copyMemory(from: characters.base + usable, byteCount: rest) }
        characterCount = rest
        return decodedEnd > 0 || !gatheredAll
    }

    /// Copies characters from the text into the staging buffer, dropping line breaks, spaces, and tabs, until it's
    /// full or the closing colon.
    private mutating func gather() {
        // Unsafe: spans over the mapping and the staging buffer. Safe: the mapping is the caller's, alive while this
        // reads it; the staging buffer is `self`'s; both spans end with this call.
        let input = unsafe RawSpan(_unsafeBytes: text)
        // The pointer bound first: a span made from `characters.base` directly crashed Swift 6.4.4's optimizer
        // (CopyPropagation's ownership check: the span's dependence outlived the borrow of `characters`).
        let base = unsafe characters.base
        var staging = unsafe MutableRawSpan(_unsafeStart: base, byteCount: Self.stagingCapacity)
        let count = input.byteCount
        var offset = position
        while offset < count, characterCount < Self.stagingCapacity {
            // A run of characters up to the next space, line break, or colon.
            let room = Self.stagingCapacity &- characterCount
            let window = input.extracting(offset..<min(count, offset &+ room))
            let run = window.firstByteOffset(where: { Self.isBreak($0) }) ?? window.byteCount
            if run > 0 {
                staging.copyBytes(from: window.extracting(first: run), toByteOffset: characterCount)
                characterCount &+= run
                offset &+= run
                continue
            }
            let byte = input.load(fromByteOffset: offset, as: UInt8.self)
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
    private let crc = CRC16()
    let header: BinHex.Header
    /// Data fork bytes not yet read.
    private(set) var dataRemaining: Int
    private var dataCRC: UInt16 = 0

    /// Reads and checks the header.
    ///
    /// - Parameter text: The encoded text, from after the opening colon (``BinHex/textStart(in:)``) to the input's end:
    ///   a mapping the caller keeps alive.
    /// - Throws: ``MacEncodingError/truncated(_:)``, ``MacEncodingError/invalid(_:)``, or
    ///   ``MacEncodingError/checksumMismatch(_:expected:actual:)`` for the header.
    init(text: UnsafeRawBufferPointer) throws(MacEncodingError) {
        // Unsafe: passes the caller's buffer on. Safe: the caller keeps the mapping alive (this initializer's
        // contract).
        var stream = unsafe BinHexStream(text: text)
        // Name length, name (1–63 bytes), then 19 bytes of fields (version 1, type 4, creator 4, flags 2, lengths 8) and
        // the CRC.
        var bytes = [UInt8](repeating: 0, count: 1 + 63 + 19 + 2)
        let nameLength = try bytes.withOutputRawSpan { output throws(MacEncodingError) -> Int in
            guard try stream.read(into: &output, count: 1) == 1 else { throw .truncated("BinHex header") }
            return Int(output.bytes.load(fromByteOffset: 0, as: UInt8.self))
        }
        guard nameLength >= 1, nameLength <= 63 else { throw .invalid("BinHex header (a name of \(nameLength) bytes)") }
        let rest = nameLength + 19 + 2
        try bytes.withOutputRawSpan(overwritingFrom: 1) { output throws(MacEncodingError) in
            guard try stream.read(into: &output, count: rest) == rest else { throw .truncated("BinHex header") }
        }
        let span = bytes.span.bytes
        let checked = 1 + nameLength + 19
        let expected = UInt16(span.load(fromByteOffset: checked, as: UInt8.self)) << 8 | UInt16(span.load(fromByteOffset: checked + 1, as: UInt8.self))
        let actual = CRC16.checksum(span.extracting(0..<checked))
        guard expected == actual else { throw .checksumMismatch("BinHex header", expected: expected, actual: actual) }
        // After the name: version, type, creator, flags, data and resource lengths.
        var fields = AlignedBytesReader(span.extracting((1 + nameLength + 1)..<checked))
        var finderInfo = FinderInfo()
        let dataLength: UInt32, resourceLength: UInt32
        do throws(BytesError) {
            for index in 0..<8 {
                finderInfo.bytes[index] = try fields.read(UInt8.self)
            }
            finderInfo.flags = try fields.read(Byte2.self, .bigEndian) & FinderInfo.keptFlags
            dataLength = try fields.read(Byte4.self, .bigEndian)
            resourceLength = try fields.read(Byte4.self, .bigEndian)
        } catch {
            // 18 bytes read from 18: can't happen.
            throw .invalid("BinHex header")
        }
        // A claim is believed only as far as the text can expand: a 0x90 run turns 3 bytes (4 characters) into 255.
        guard Int(dataLength) + Int(resourceLength) <= stream.mostRemaining else { throw .truncated("BinHex data (the forks it claims can't fit in what's left)") }
        header = BinHex.Header(
            name: Array(bytes[1..<(1 + nameLength)]), finderInfo: finderInfo, dataLength: Int(dataLength), resourceLength: Int(resourceLength)
        )
        dataRemaining = Int(dataLength)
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
        dataCRC = crc.update(dataCRC, output.bytes.extracting(start..<(start + read)))
        dataRemaining -= read
        return read
    }

    /// After the whole data fork: reads its CRC and checks it.
    mutating func finishData() throws(MacEncodingError) {
        precondition(dataRemaining == 0, "the data fork isn't read")
        let expected = try readCRC("data fork")
        guard expected == dataCRC else { throw .checksumMismatch("BinHex data fork", expected: expected, actual: dataCRC) }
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
        var resourceCRC: UInt16 = 0
        while remaining > 0 {
            let piece = min(remaining, 1 << 20)
            let start = fork.count
            let read = try fork.append(writingUpTo: piece) { output throws(MacEncodingError) -> Int in
                try stream.read(into: &output, count: piece)
            }
            guard read == piece else { throw .truncated("BinHex resource fork") }
            resourceCRC = crc.update(resourceCRC, fork.span.bytes.extracting(start..<fork.count))
            remaining -= read
        }
        let expected = try readCRC("resource fork")
        guard expected == resourceCRC else { throw .checksumMismatch("BinHex resource fork", expected: expected, actual: resourceCRC) }
        return fork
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
