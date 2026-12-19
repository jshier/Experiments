// The principles slides' examples, 1 to 5. Each pair is shown on a slide as written here and measured by
// Benchmarks/ExampleBenchmarks/PrinciplesA.swift; the tests check that both versions answer alike.

// MARK: Principle 1, work on bytes: find the Content-Length of a request head

/// What people write: decode to a String, split it into lines, split at the colon, lowercase each name.
@inline(never)
public func contentLengthString(_ head: [UInt8]) -> Int? {
    let text = String(decoding: head, as: UTF8.self)
    for line in text.split(separator: "\r\n") {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let name = line[..<colon].lowercased()
        if name == "content-length" {
            return Int(line[line.index(after: colon)...].drop(while: { $0 == " " }))
        }
    }
    return nil
}

/// The same question asked of the bytes: fold ASCII case in the comparison, parse the digits in place.
@inline(never)
public func contentLengthBytes(_ head: Span<UInt8>) -> Int? {
    var line = 0
    while line < head.count {
        let end = lineEnd(head, line)
        if startsWithFolded(head, line, "content-length:") { return digits(head, line + 15, end) }
        line = end + 2
    }
    return nil
}

/// The index of the CR that ends the line starting at `line` (or the end of the head).
@inline(__always)
func lineEnd(_ head: Span<UInt8>, _ line: Int) -> Int {
    var end = line
    while end < head.count, head[end] != 0x0D { end += 1 }
    return end
}

/// The number in `head[from..<end]`, after spaces, if that is all there is.
@inline(__always)
func digits(_ head: Span<UInt8>, _ from: Int, _ end: Int) -> Int? {
    var at = from
    while at < end, head[at] == 0x20 { at += 1 }
    let first = at
    var value = 0
    while at < end, head[at] &- 0x30 < 10 {
        value = value &* 10 &+ Int(head[at] &- 0x30)
        at += 1
    }
    return at == first || at != end ? nil : value
}

/// Whether the bytes at `at` spell `name` (lowercase ASCII) in any case.
@inline(__always)
func startsWithFolded(_ head: Span<UInt8>, _ at: Int, _ name: String) -> Bool {
    guard at + name.utf8.count <= head.count else { return false }
    var index = at
    for letter in name.utf8 {
        let byte = head[index]
        if byte != letter, !(letter >= 0x61 && byte == letter &- 0x20) { return false }
        index += 1
    }
    return true
}

// MARK: Principle 2, copy less: the entries of a ZIP central directory

/// An entry that owns its parts: what a parser that copies each field out of the input builds.
public struct CopiedEntry {
    public var name: String
    public var extra: [UInt8]
    public var comment: [UInt8]
    public var size: Int
    public var offset: Int
}

/// An entry that points into the input: ranges, and nothing is copied until something needs to be shown.
public struct EntryRanges {
    public var name: Range<Int>
    public var extra: Range<Int>
    public var comment: Range<Int>
    public var size: Int
    public var offset: Int
}

@inline(__always)
private func little16(_ bytes: Span<UInt8>, _ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }

@inline(__always)
private func little32(_ bytes: Span<UInt8>, _ at: Int) -> Int { little16(bytes, at) | little16(bytes, at + 2) << 16 }

/// Parse every entry, copying each name, extra field and comment out of the directory.
@inline(never)
public func entriesCopied(_ directory: [UInt8], count: Int) -> [CopiedEntry] {
    let bytes = directory.span
    var entries: [CopiedEntry] = []
    entries.reserveCapacity(count)
    var at = 0
    while at + 46 <= bytes.count, entries.count < count {
        let nameLength = little16(bytes, at + 28)
        let extraLength = little16(bytes, at + 30)
        let commentLength = little16(bytes, at + 32)
        let name = at + 46
        let extra = name + nameLength
        let comment = extra + extraLength
        let end = comment + commentLength
        guard end <= bytes.count else { break }
        entries.append(CopiedEntry(
            name: String(decoding: directory[name..<extra], as: UTF8.self),
            extra: Array(directory[extra..<comment]),
            comment: Array(directory[comment..<end]),
            size: little32(bytes, at + 24), offset: little32(bytes, at + 42)
        ))
        at = end
    }
    return entries
}

/// Parse every entry as ranges of the directory.
@inline(never)
public func entriesRanges(_ directory: Span<UInt8>, count: Int) -> [EntryRanges] {
    var entries: [EntryRanges] = []
    entries.reserveCapacity(count)
    var at = 0
    while at + 46 <= directory.count, entries.count < count {
        let nameLength = little16(directory, at + 28)
        let extraLength = little16(directory, at + 30)
        let commentLength = little16(directory, at + 32)
        let name = at + 46
        let extra = name + nameLength
        let comment = extra + extraLength
        let end = comment + commentLength
        guard end <= directory.count else { break }
        entries.append(EntryRanges(
            name: name..<extra, extra: extra..<comment, comment: comment..<end,
            size: little32(directory, at + 24), offset: little32(directory, at + 42)
        ))
        at = end
    }
    return entries
}

/// The total size of the entries named `*.swift`, from the copied entries (a String suffix check).
@inline(never)
public func swiftSizeCopied(_ entries: [CopiedEntry]) -> Int {
    var total = 0
    for entry in entries where entry.name.hasSuffix(".swift") { total &+= entry.size }
    return total
}

/// The same total from ranges: the suffix is compared in the directory's bytes.
@inline(never)
public func swiftSizeRanges(_ entries: [EntryRanges], in directory: Span<UInt8>) -> Int {
    var total = 0
    for entry in entries where entry.name.count >= 6 {
        let end = entry.name.upperBound
        if directory[end - 6] == 0x2E, directory[end - 5] == 0x73, directory[end - 4] == 0x77,
           directory[end - 3] == 0x69, directory[end - 2] == 0x66, directory[end - 1] == 0x74 {
            total &+= entry.size
        }
    }
    return total
}

/// A central directory of `count` entries named like `Sources/Module3/File17.swift` (every fifth `.md`), each with a
/// 24-byte extra field and no comment.
public func makeCentralDirectory(count: Int) -> [UInt8] {
    var bytes: [UInt8] = []
    func put(_ value: Int, _ width: Int) { for shift in 0..<width { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * shift))) } }
    for index in 0..<count {
        let name = Array("Sources/Module\(index % 17)/File\(index).\(index % 5 == 0 ? "md" : "swift")".utf8)
        put(0x0201_4B50, 4); put(0x031E, 2); put(20, 2); put(0, 2); put(8, 2); put(0, 2); put(0, 2)
        put(index &* 2_654_435_761, 4); put(index * 3, 4); put(index * 7 + 1, 4)
        put(name.count, 2); put(24, 2); put(0, 2); put(0, 2); put(0, 2); put(0, 4); put(index * 100, 4)
        bytes += name
        for extra in 0..<24 { bytes.append(UInt8(truncatingIfNeeded: extra &+ index)) }
    }
    return bytes
}

// MARK: Principle 3, allocate once: the lookup table of a Huffman block

/// Fill `table` (512 entries, 9 bits) from code lengths: entry = symbol << 4 | length, for LSB-first bit order.
@inline(__always)
func fillTable(_ lengths: Span<UInt8>, _ counts: inout [Int], _ next: inout [Int], _ table: inout [UInt16]) {
    for index in 0..<lengths.count { counts[Int(lengths[index])] += 1 }
    counts[0] = 0
    var code = 0
    for length in 1...9 {
        code = (code + counts[length - 1]) << 1
        next[length] = code
    }
    for symbol in 0..<lengths.count {
        let length = Int(lengths[symbol])
        if length == 0 || length > 9 { continue }
        let code = next[length]
        next[length] += 1
        var reversed = 0
        for bit in 0..<length { reversed |= ((code >> bit) & 1) << (length - 1 - bit) }
        var slot = reversed
        while slot < 512 {
            table[slot] = UInt16(truncatingIfNeeded: symbol << 4 | length)
            slot += 1 << length
        }
    }
}

/// Sum the symbols the first bits of each word decode to (six lookups a word).
@inline(__always)
func lookUp(_ table: [UInt16], _ words: Span<UInt64>) -> Int {
    var sum = 0
    for index in 0..<words.count {
        var bits = words[index]
        for _ in 0..<6 {
            let entry = table[Int(bits & 511)]
            sum &+= Int(entry >> 4)
            bits >>= UInt64(entry & 15)
        }
    }
    return sum
}

/// What people write: every block makes its working arrays.
@inline(never)
public func decodeBlocksAllocating(_ blocks: [HuffmanBlock]) -> Int {
    var sum = 0
    for block in blocks {
        var counts = [Int](repeating: 0, count: 16)
        var next = [Int](repeating: 0, count: 16)
        var table = [UInt16](repeating: 0, count: 512)
        fillTable(block.lengths.span, &counts, &next, &table)
        sum &+= lookUp(table, block.words.span)
    }
    return sum
}

/// A decoder that owns its tables, made once.
public struct BlockDecoder {
    var counts = [Int](repeating: 0, count: 16)
    var next = [Int](repeating: 0, count: 16)
    var table = [UInt16](repeating: 0, count: 512)
    public init() {}

    /// Reset the tables and decode one block with them.
    public mutating func decode(_ block: HuffmanBlock) -> Int {
        for index in 0..<16 { counts[index] = 0 }
        for index in 0..<512 { table[index] = 0 }
        fillTable(block.lengths.span, &counts, &next, &table)
        return lookUp(table, block.words.span)
    }
}

@inline(never)
public func decodeBlocksReusing(_ blocks: [HuffmanBlock]) -> Int {
    var decoder = BlockDecoder()
    var sum = 0
    for block in blocks { sum &+= decoder.decode(block) }
    return sum
}

/// One block: the code lengths of a 40-symbol alphabet (lengths 2 to 8, a complete code) and 8 words of input.
public struct HuffmanBlock {
    public var lengths: [UInt8]
    public var words: [UInt64]
}

public func makeHuffmanBlocks(count: Int) -> [HuffmanBlock] {
    var state: UInt64 = 99
    func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 20
    }
    return (0..<count).map { _ in
        // Kraft sum 1: 4 symbols of length 2 would be 1.0, so start from a fixed shape and split by the seed.
        var lengths = [UInt8](repeating: 0, count: 40)
        lengths[0] = 2; lengths[1] = 2; lengths[2] = 2 // 3/4
        let spread = 3 + Int(next() % 3) // the last quarter: 2^spread symbols... of length spread + 2
        for symbol in 0..<(1 << spread) { lengths[3 + symbol] = UInt8(spread + 2) }
        return HuffmanBlock(lengths: lengths, words: (0..<8).map { _ in next() })
    }
}

// MARK: Principle 4, inline and specialize: a layered reader

/// Where a reader's bytes come from.
public protocol ByteSource {
    var count: Int { get }
    func loadUInt32(at offset: Int) -> UInt32
}

public struct ArraySource: ByteSource {
    @export(implementation) var bytes: [UInt8]
    @inlinable public init(_ bytes: [UInt8]) { self.bytes = bytes }
    @inlinable public var count: Int { bytes.count }
    @inlinable public func loadUInt32(at offset: Int) -> UInt32 {
        bytes.withUnsafeBytes { unsafe $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) } // Bounds checked by the reader.
    }
}

/// A reader as a library writes it: public generic code with no annotations, so a client can only call it.
public struct PlainReader<Source: ByteSource> {
    var source: Source
    var offset = 0
    public init(_ source: Source) { self.source = source }

    public mutating func readUInt32() -> UInt32? {
        guard let start = advance(by: 4) else { return nil }
        return UInt32(bigEndian: source.loadUInt32(at: start))
    }

    public mutating func readField() -> Range<Int>? {
        guard let length = readUInt32(), let start = advance(by: Int(length)) else { return nil }
        return start..<start + Int(length)
    }

    mutating func advance(by count: Int) -> Int? {
        guard count >= 0, count <= source.count - offset else { return nil }
        defer { offset += count }
        return offset
    }
}

/// The same reader, with its bodies exported to clients.
public struct InlinableReader<Source: ByteSource> {
    @export(implementation) var source: Source
    @export(implementation) var offset = 0
    @inlinable public init(_ source: Source) { self.source = source }

    @inlinable
    public mutating func readUInt32() -> UInt32? {
        guard let start = advance(by: 4) else { return nil }
        return UInt32(bigEndian: source.loadUInt32(at: start))
    }

    @inlinable
    public mutating func readField() -> Range<Int>? {
        guard let length = readUInt32(), let start = advance(by: Int(length)) else { return nil }
        return start..<start + Int(length)
    }

    @inlinable
    mutating func advance(by count: Int) -> Int? {
        guard count >= 0, count <= source.count - offset else { return nil }
        defer { offset += count }
        return offset
    }
}

/// A stream of records: a big-endian UInt32 id, a big-endian UInt32 length, that many bytes.
public func makeRecords(count: Int) -> [UInt8] {
    var bytes: [UInt8] = []
    for index in 0..<count {
        let length = index % 13
        for value in [UInt32(index), UInt32(length)] { bytes += [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)] }
        bytes += (0..<length).map { UInt8(truncatingIfNeeded: $0 &+ index) }
    }
    return bytes
}

/// The answer both readers must give: the sum of every id and field length.
public func recordsTotal(_ bytes: [UInt8]) -> Int {
    var total = 0
    var at = 0
    while at + 8 <= bytes.count {
        let id = Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
        let length = Int(bytes[at + 4]) << 24 | Int(bytes[at + 5]) << 16 | Int(bytes[at + 6]) << 8 | Int(bytes[at + 7])
        total &+= id &+ length
        at += 8 + length
    }
    return total
}

// MARK: Principle 5, keep hot state in registers: a bit reader

/// A bit reader whose refill is a `mutating` method that is not inlined.
public struct BorrowingBitReader {
    var bits: UInt64 = 0
    var count = 0
    var position = 0
    public init() {}

    @inline(never)
    mutating func refill(_ input: Span<UInt8>) {
        while count <= 56, position < input.count {
            bits |= UInt64(input[position]) << UInt64(count)
            position += 1
            count += 8
        }
        if position >= input.count, count < 8 { count = 8 } // zero padding past the end
    }

    @inline(__always)
    public mutating func take(_ width: Int, _ input: Span<UInt8>) -> UInt64 {
        if count < width { refill(input) }
        let value = bits & ((1 << UInt64(width)) - 1)
        bits >>= UInt64(width)
        count -= width
        return value
    }
}

/// The same reader with the refill a static function: values in, values out.
public struct ValueBitReader {
    var bits: UInt64 = 0
    var count = 0
    var position = 0
    public init() {}

    @inline(never)
    static func refill(_ bits: UInt64, _ count: Int, _ position: Int, _ input: Span<UInt8>) -> (UInt64, Int, Int) {
        var (bits, count, position) = (bits, count, position)
        while count <= 56, position < input.count {
            bits |= UInt64(input[position]) << UInt64(count)
            position += 1
            count += 8
        }
        if position >= input.count, count < 8 { count = 8 }
        return (bits, count, position)
    }

    @inline(__always)
    public mutating func take(_ width: Int, _ input: Span<UInt8>) -> UInt64 {
        if count < width { (bits, count, position) = Self.refill(bits, count, position, input) }
        let value = bits & ((1 << UInt64(width)) - 1)
        bits >>= UInt64(width)
        count -= width
        return value
    }
}

/// Sum every 5-bit field of the input, with the reader whose refill borrows `self`.
@inline(never)
public func sumFieldsBorrowing(_ input: Span<UInt8>) -> Int {
    var reader = BorrowingBitReader()
    var total = 0
    for _ in 0..<input.count * 8 / 5 { total &+= Int(reader.take(5, input)) }
    return total
}

/// The same sum with the refill taking and returning values.
@inline(never)
public func sumFieldsValues(_ input: Span<UInt8>) -> Int {
    var reader = ValueBitReader()
    var total = 0
    for _ in 0..<input.count * 8 / 5 { total &+= Int(reader.take(5, input)) }
    return total
}
