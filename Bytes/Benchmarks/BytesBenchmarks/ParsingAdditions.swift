import Benchmark
import Bytes
import BytesTestSupport

// The parsing additions of 2026-12-06 (Writeups/Bytes-Parsing-Plan-2026-12-06.md), each next to the loop a parser
// wrote before it, on the same 64 KB: QUIC variable-length integers, fixed-size record tables (`readArray(of:count:)`),
// signed 24-bit samples in bulk, NUL-terminated names, and a substring search with a needle longer than a group.
// Each pair's setup checks that the two agree.

// MARK: QUIC variable-length integers

/// QUIC varints of 1, 2, 4, and 8 bytes (half 1, a quarter 2, then 4 and 8), each value in its length's range.
func makeQUICVarints() -> [UInt8] {
    var output = [UInt8](repeating: 0, count: 64 << 10)
    var span = output.mutableSpan
    var writer = BytesWriter(&span)
    var index = 0
    while writer.remainingByteCount >= 8 {
        // Each value in its length's range ([64, 16383] for 2 bytes), so the shortest encoding has that length.
        let size = [1, 1, 1, 1, 2, 2, 4, 8][Int(hashed(index) >> 29)]
        let lowest: UInt64 = size == 1 ? 0 : 1 << (8 * (size / 2) - 2)
        let highest: UInt64 = size == 8 ? (1 << 62) - 1 : (1 << (8 * size - 2)) - 1
        try! writer.write(lowest + hashedWide(index &+ 1) % (highest - lowest + 1), as: .quic)
        index &+= 1
    }
    let written = writer.byteCount
    _ = consume writer
    _ = consume span
    return Array(output[..<written])
}

@inline(never)
func sumQUICVarints(_ bytes: RawSpan) -> UInt64 {
    var reader = BytesReader(bytes)
    var sum: UInt64 = 0
    while !reader.isAtEnd {
        sum &+= try! reader.read(.quic)
    }
    return sum
}

/// HTTPBytes' form before: the length from the first byte's top two bits, then one load per length.
@inline(never)
func sumQUICVarintsByHand(_ bytes: RawSpan) -> UInt64 {
    var reader = BytesReader(bytes)
    var sum: UInt64 = 0
    while !reader.isAtEnd {
        let first = try! reader.peek(Byte.self).rawValue
        switch first >> 6 {
        case 0: sum &+= UInt64(try! reader.read(Byte.self).rawValue)
        case 1: sum &+= UInt64(try! reader.read(Byte2.self, .bigEndian) & 0x3FFF)
        case 2: sum &+= UInt64(try! reader.read(Byte4.self, .bigEndian) & 0x3FFF_FFFF)
        default: sum &+= try! reader.read(Byte8.self, .bigEndian) & 0x3FFF_FFFF_FFFF_FFFF
        }
    }
    return sum
}

// MARK: Record tables

/// A 12-byte little-endian table entry: offset, size, and a kind with flags (an ELF-like section table's shape).
struct TableEntry: BinaryParsable, FixedSizeBinary, Equatable {
    static var byteCount: Int { 12 }
    var offset: UInt32
    var size: UInt32
    var kind: UInt16
    var flags: UInt16

    @inline(__always)
    init<Mode: BytesCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
        offset = try reader.read(Byte4.self, .littleEndian)
        size = try reader.read(Byte4.self, .littleEndian)
        kind = try reader.read(Byte2.self, .littleEndian)
        flags = try reader.read(Byte2.self, .littleEndian)
    }
}

let tableEntryCount = (64 << 10) / TableEntry.byteCount

@inline(never)
func sumTable(_ bytes: RawSpan) -> UInt64 {
    var reader = BytesReader(bytes)
    let entries = try! reader.readArray(of: TableEntry.self, count: tableEntryCount)
    return entries.reduce(0) { $0 &+ UInt64($1.offset) &+ UInt64($1.size) &+ UInt64($1.kind ^ $1.flags) }
}

/// The loop before: reserve, then append each entry.
@inline(never)
func sumTableByHand(_ bytes: RawSpan) -> UInt64 {
    var reader = BytesReader(bytes)
    var entries: [TableEntry] = []
    entries.reserveCapacity(tableEntryCount)
    for _ in 0..<tableEntryCount {
        try! entries.append(TableEntry(parsing: &reader))
    }
    return entries.reduce(0) { $0 &+ UInt64($1.offset) &+ UInt64($1.size) &+ UInt64($1.kind ^ $1.flags) }
}

// MARK: Signed 24-bit samples

let sampleCount = (64 << 10) / 3

@inline(never)
func sumSamplesInBulk(_ bytes: RawSpan) -> Int {
    var reader = BytesReader(bytes)
    let samples = try! reader.read(Int32.self, asSigned: Byte3.self, .littleEndian, count: sampleCount)
    return samples.reduce(0) { $0 &+ Int($1) }
}

/// One signed read per sample into an array: the loop before the bulk form.
@inline(never)
func sumSamplesEach(_ bytes: RawSpan) -> Int {
    var reader = BytesReader(bytes)
    var samples: [Int32] = []
    samples.reserveCapacity(sampleCount)
    for _ in 0..<sampleCount {
        samples.append(try! reader.read(Int32.self, asSigned: Byte3.self, .littleEndian))
    }
    return samples.reduce(0) { $0 &+ Int($1) }
}

// MARK: Terminated names

/// NUL-terminated names of 3 to 40 bytes, as in tar's long names, ELF string tables, or bplist keys; `nonASCII`
/// puts a two-byte UTF-8 character in every fourth name.
func makeTerminatedNames(nonASCII: Bool) -> [UInt8] {
    var output: [UInt8] = []
    output.reserveCapacity(64 << 10)
    var index = 0
    while output.count < (64 << 10) - 48 {
        let length = 3 + Int(hashed(index) % 38)
        for position in 0..<length {
            output.append(0x61 &+ UInt8(truncatingIfNeeded: (index &+ position) % 26))
        }
        if nonASCII, index % 4 == 0 { output += [0xC3, 0xA9] } // é
        output.append(0)
        index &+= 1
    }
    return output
}

@inline(never)
func sumNames(_ bytes: RawSpan) -> Int {
    var reader = BytesReader(bytes)
    var sum = 0
    while !reader.isAtEnd {
        let name = try! reader.read(utf8TerminatedBy: 0)
        sum &+= name.count
    }
    return sum
}

/// The form before: find the terminator, validate the bytes before it, skip it.
@inline(never)
func sumNamesByHand(_ bytes: RawSpan) -> Int {
    var reader = BytesReader(bytes)
    var sum = 0
    while !reader.isAtEnd {
        let rest = reader.remainingBytes
        guard let end = rest.firstByteOffset(where: { $0.matching(0) }) else { break }
        let name = try! UTF8Span(validating: Span(viewing: rest.extracting(0..<end)))
        sum &+= name.count
        try! reader.skip(byteCount: end &+ 1)
    }
    return sum
}

// MARK: Substring search

/// A 64 KB haystack whose only match of `searchNeedle` is at its end, with its first 4 bytes at every 16th offset
/// before that (partial matches, so the search compares past the first group).
let substringHaystack = Lazy {
    var bytes = (0..<(64 << 10)).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 5) | 0x80 }
    for offset in stride(from: 0, to: bytes.count - 64, by: 16) {
        bytes.replaceSubrange(offset..<(offset + 4), with: searchNeedle.prefix(4))
    }
    bytes.replaceSubrange((bytes.count - searchNeedle.count)..., with: searchNeedle)
    return bytes
}

let searchNeedle: [UInt8] = Array("--boundary-7f3a".utf8)

@inline(never)
func findNeedle(_ haystack: RawSpan, _ needle: RawSpan) -> Int? {
    haystack.firstByteOffset(of: needle)
}

/// The search before: the first byte's offsets, then a compare at each.
@inline(never)
func findNeedleByFirstByte(_ haystack: RawSpan, _ needle: RawSpan, first: UInt8) -> Int? {
    var start = 0
    while let offset = haystack.firstByteOffset(where: { $0.matching(first) }, from: start) {
        guard offset &+ needle.byteCount <= haystack.byteCount else { return nil }
        if haystack.extracting(offset..<(offset &+ needle.byteCount)).bytesEqual(needle) { return offset }
        start = offset &+ 1
    }
    return nil
}

// MARK: Registration

func registerParsingAdditionsBenchmarks() {
    // Under 0.2 ms an operation: the default configuration's 1,000 samples in 200 ms.
    let varints = Lazy { makeQUICVarints() }
    let varintSum = Lazy { varints.value.withUnsafeBytes { sumQUICVarintsByHand(RawSpan(_unsafeBytes: $0)) } }
    let varintFixture = Lazy { (bytes: varints.value, sum: varintSum.value) }
    register("QUIC varints: 1-8 B in 64 KB, read(.quic)", varintFixture, check: { $1 == $0.sum }) { f in
        f.bytes.withUnsafeBytes { sumQUICVarints(RawSpan(_unsafeBytes: $0)) }
    }
    register("QUIC varints: 1-8 B in 64 KB, by hand", varintFixture, check: { $1 == $0.sum }) { f in
        f.bytes.withUnsafeBytes { sumQUICVarintsByHand(RawSpan(_unsafeBytes: $0)) }
    }

    let table = Lazy { randomBuffer(byteCount: 64 << 10) }
    let tableSum = Lazy { (bytes: table.value, sum: table.value.withUnsafeBytes { sumTableByHand(RawSpan(_unsafeBytes: $0)) }) }
    register("Record table: 5,461 × 12 B, readArray(of:count:)", tableSum, check: { $1 == $0.sum }) { f in
        f.bytes.withUnsafeBytes { sumTable(RawSpan(_unsafeBytes: $0)) }
    }
    register("Record table: 5,461 × 12 B, reserve and append", tableSum, check: { $1 == $0.sum }) { f in
        f.bytes.withUnsafeBytes { sumTableByHand(RawSpan(_unsafeBytes: $0)) }
    }

    let samples = Lazy { (bytes: table.value, sum: table.value.withUnsafeBytes { sumSamplesEach(RawSpan(_unsafeBytes: $0)) }) }
    register("Signed samples: 21,845 × Byte3, read(_:asSigned:_:count:)", samples, check: { $1 == $0.sum }) { f in
        f.bytes.withUnsafeBytes { sumSamplesInBulk(RawSpan(_unsafeBytes: $0)) }
    }
    register("Signed samples: 21,845 × Byte3, one read each", samples, check: { $1 == $0.sum }) { f in
        f.bytes.withUnsafeBytes { sumSamplesEach(RawSpan(_unsafeBytes: $0)) }
    }

    for (label, nonASCII) in [("ASCII", false), ("a quarter with é", true)] {
        let names = Lazy {
            let bytes = makeTerminatedNames(nonASCII: nonASCII)
            return (bytes: bytes, sum: bytes.withUnsafeBytes { sumNamesByHand(RawSpan(_unsafeBytes: $0)) })
        }
        register("Terminated names: 3-40 B in 64 KB, \(label), read(utf8TerminatedBy:)", names, check: { $1 == $0.sum }) { f in
            f.bytes.withUnsafeBytes { sumNames(RawSpan(_unsafeBytes: $0)) }
        }
        register("Terminated names: 3-40 B in 64 KB, \(label), scan then validate", names, check: { $1 == $0.sum }) { f in
            f.bytes.withUnsafeBytes { sumNamesByHand(RawSpan(_unsafeBytes: $0)) }
        }
    }

    let needleEnd = (64 << 10) - searchNeedle.count
    let needle = searchNeedle
    register("Scan: 15-byte needle in 64 KB, partial matches every 16 B, firstByteOffset(of: RawSpan)", substringHaystack,
             check: { $1 == needleEnd }) { bytes in
        bytes.withUnsafeBytes { haystack in needle.withUnsafeBytes { findNeedle(RawSpan(_unsafeBytes: haystack), RawSpan(_unsafeBytes: $0)) } }
    }
    register("Scan: 15-byte needle in 64 KB, partial matches every 16 B, first byte then compare", substringHaystack,
             check: { $1 == needleEnd }) { bytes in
        bytes.withUnsafeBytes { haystack in
            needle.withUnsafeBytes { findNeedleByFirstByte(RawSpan(_unsafeBytes: haystack), RawSpan(_unsafeBytes: $0), first: needle[0]) }
        }
    }
}
