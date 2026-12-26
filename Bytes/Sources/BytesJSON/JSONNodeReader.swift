internal import Bytes

/// Builds values from a text's nodes (`JSONIndexer`). The text's grammar has been checked, so nothing here can fail.
///
/// Each array and object is allocated once, with room for just what's in it: how many that is, the nodes tell without reading their contents. Strings of up to 15 bytes are put
/// together in registers, and longer names are allocated once however often they come.
@safe struct JSONNodeReader: ~Copyable, ~Escapable {
    private let text: RawSpan
    /// Whether all of the text is ASCII.
    private let isASCII: Bool
    private let nodes: UnsafePointer<JSONNode>
    private var names: JSONNameTable

    /// - Precondition: Unsafe: `text` is UTF-8 (strings are made without another look), and `nodes` are the ones `JSONIndexer` found in this text, and stay as long as the reader.
    @unsafe @_lifetime(copy text)
    init(text: RawSpan, isASCII: Bool, nodes: UnsafePointer<JSONNode>) {
        self.text = text
        self.isASCII = isASCII
        unsafe self.nodes = nodes
        names = JSONNameTable()
    }

    @inline(__always)
    private func node(_ index: Int) -> JSONNode {
        // Unsafe: a load through the pointer. Safe: `index` is 0, or comes from the nodes themselves: after a node that has another after it, or an array's or object's own.
        unsafe nodes[index]
    }

    /// The node after a value and all that's in it.
    @inline(__always)
    private func next(after index: Int) -> Int {
        let node = node(index)
        return node.isContainer ? Int(node.end) : index &+ 1
    }

    @inline(__always)
    private func byte(at offset: Int) -> UInt8 {
        // Unsafe: an unchecked load. Safe: a node's offset, below the text's count.
        unsafe text.unsafeLoad(fromUncheckedByteOffset: offset, as: UInt8.self)
    }

    // MARK: Values

    @inline(__always)
    mutating func value(at index: Int) -> JSONValue {
        let node = node(index), first = byte(at: node.offset)
        if first == UInt8(ascii: "\"") { return .string(string(node)) }
        if first <= UInt8(ascii: "9") { return number(node) }
        if node.isContainer { return first == UInt8(ascii: "[") ? .array(array(at: index)) : .object(object(at: index)) }
        return first == UInt8(ascii: "n") ? .null : .bool(first == UInt8(ascii: "t"))
    }

    @inline(never)
    private mutating func array(at index: Int) -> [JSONValue] {
        let end = Int(node(index).end)
        var count = 0, child = index &+ 1
        while child < end {
            child = next(after: child)
            count &+= 1
        }
        guard count > 0 else { return [] }
        child = index &+ 1
        return [JSONValue](exactCount: count) { _ in
            let value = value(at: child)
            child = next(after: child)
            return value
        }
    }

    @inline(never)
    private mutating func object(at index: Int) -> JSONObject {
        let end = Int(node(index).end)
        var count = 0, child = index &+ 1
        while child < end {
            child = next(after: child &+ 1)
            count &+= 1
        }
        guard count > 0 else { return JSONObject() }
        var object = JSONObject()
        child = index &+ 1
        object.members = [JSONObject.Member](exactCount: count) { _ in
            let member = JSONObject.Member(name: name(node(child)), value: value(at: child &+ 1))
            child = next(after: child &+ 1)
            return member
        }
        return object
    }

    /// How many of the nodes are values, and not members' names.
    func valueCount(nodeCount: Int) -> Int {
        // A name is what's followed by a colon, and only a string can be one.
        var count = nodeCount
        for index in 0..<nodeCount {
            let node = node(index)
            guard byte(at: node.offset) == UInt8(ascii: "\"") else { continue }
            var offset = node.stringEnd &+ 1
            while byte(at: offset).isJSONBlank { offset &+= 1 }
            if byte(at: offset) == UInt8(ascii: ":") { count &-= 1 }
        }
        return count
    }

    // MARK: Strings

    @inline(__always)
    func string(_ node: JSONNode) -> String {
        let start = node.offset &+ 1, count = node.stringEnd &- start
        if !node.hasEscapes, let string = text.smallString(at: start, count: count) { return string }
        return longString(node)
    }

    @inline(__always)
    private mutating func name(_ node: JSONNode) -> String {
        let start = node.offset &+ 1, count = node.stringEnd &- start
        if !node.hasEscapes, let string = text.smallString(at: start, count: count) { return string }
        guard !node.hasEscapes else { return longString(node) }
        return names.string(in: text, from: start, count: count, isASCII: isASCII)
    }

    @inline(never)
    private func longString(_ node: JSONNode) -> String {
        node.hasEscapes ? unescaped(from: node.offset &+ 1, to: node.stringEnd) : text.extracting(node.offset &+ 1..<node.stringEnd).string(isASCII: isASCII)
    }

    @inline(never)
    private func unescaped(from start: Int, to end: Int) -> String {
        let capacity = end &- start &+ JSONEscapes.slack
        // (Not `withUnescaped`, whose closure isn't specialized here: a quarter of the time of a text with many. And a temporary allocation of more than 1,024 bytes is the heap's,
        // so a long string is written in its own.)
        guard capacity <= 1024 else {
            // Unsafe: writes through a pointer. Safe: into the room that `unescape` asks for, and it says how much it wrote.
            return String(unsafeUninitializedCapacity: capacity) { room in
                unsafe JSONEscapes.unescape(text, from: start, to: end, into: UnsafeMutableRawPointer(room.baseAddress.unsafelyUnwrapped))
            }
        }
        return withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 16) { room in
            // Unsafe: as above, and a span over what was written. Safe: it has the room, and nothing keeps the span. (Whole characters of a valid text, and scalars' own.)
            let place = unsafe room.baseAddress.unsafelyUnwrapped, count = unsafe JSONEscapes.unescape(text, from: start, to: end, into: place)
            return unsafe RawSpan(_unsafeStart: UnsafeRawPointer(place), byteCount: count).string(isASCII: false)
        }
    }

    // MARK: Numbers

    @inline(__always)
    private func number(_ node: JSONNode) -> JSONValue { JSONNumber.value(in: text, from: node.offset, to: Int(node.end)) }
}

extension JSONNode {
    @inlinable @inline(__always)
    var offset: Int { Int(start & ~Self.containerFlag) }

    /// Whether it's an array or an object.
    @inlinable @inline(__always)
    var isContainer: Bool { start & Self.containerFlag != 0 }

    /// A string's closing quote.
    @inlinable @inline(__always)
    var stringEnd: Int { Int(end & ~Self.hasEscapes) }

    /// Whether it, a string, has escapes.
    @inlinable @inline(__always)
    var hasEscapes: Bool { end & Self.hasEscapes != 0 }
}

// MARK: - Names

/// Names longer than a `String` holds in itself, so that one that comes again is a reference to the first and not another allocation: a table by a hash of their length and ends,
/// with one place for each, taken by the last. (However names collide, each costs one comparison.)
struct JSONNameTable: ~Copyable {
    private struct Entry {
        var offset = 0, count = 0, string = ""
    }

    private var entries: [Entry] = []
    private static var size: Int { 256 }

    /// The `count` bytes at `offset`, at least 16, as a string.
    @inline(__always)
    mutating func string(in text: RawSpan, from offset: Int, count: Int, isASCII: Bool) -> String {
        let bytes = text.extracting(offset..<offset &+ count)
        // (Small texts have few names that repeat.)
        guard count >= 16, text.byteCount >= 2048 else { return bytes.string(isASCII: isASCII) }
        if entries.isEmpty { entries = [Entry](repeating: Entry(), count: Self.size) }
        // Unsafe: unaligned loads. Safe: there are 16 bytes at least.
        let first = unsafe bytes.unsafeLoadUnaligned(as: UInt64.self), last = unsafe bytes.unsafeLoadUnaligned(fromByteOffset: count &- 8, as: UInt64.self)
        let hash = (first ^ (last &<< 23 | last &>> 41) &+ UInt64(count)) &* 0x9E37_79B9_7F4A_7C15
        let place = Int(hash &>> 56)
        if entries[place].count == count, text.extracting(entries[place].offset..<entries[place].offset &+ count).bytesEqual(bytes) { return entries[place].string }
        let string = bytes.string(isASCII: isASCII)
        entries[place] = Entry(offset: offset, count: count, string: string)
        return string
    }
}

// MARK: - Small strings

extension RawSpan {
    /// The bytes as a string, which they have to be: a part of a text that has been validated, between two of its characters.
    @inline(__always)
    func string(isASCII: Bool) -> String {
        // Unsafe: skips validation. Safe: the callers' text has been validated, and the bytes on both sides of these are ASCII.
        unsafe String(copying: UTF8Span(unchecked: Span<UInt8>(viewing: self), isKnownASCII: isASCII))
    }

    /// The `count` bytes at `offset` as a string that needs no memory of its own; `nil` if there are more than 15, or fewer than 16 bytes left in the span.
    ///
    /// The bytes have to be UTF-8: they aren't checked.
    @inline(__always)
    func smallString(at offset: Int, count: Int) -> String? {
        #if _pointerBitWidth(_64) && _endian(little)
            guard count <= 15, offset &+ 16 <= byteCount else { return nil }
            // Unsafe: unchecked loads. Safe: 16 bytes are there.
            let first = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self)
            let second = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 8, as: UInt64.self)
            let bits = UInt64(truncatingIfNeeded: count &* 8)
            // (A shift by 64 and more gives 0 with `<<`, and the compiler has an instruction or two for it.)
            let low = first & ~(~0 << bits), high = second & (count <= 8 ? 0 : ~(~0 &<< (bits &- 64)))
            // A small string's representation: its bytes, then in the last one the count, and whether they're ASCII. It's frozen, in every client's machine code (`_StringObject` in the
            // standard library), and a test compares each length with the library's own.
            let isASCII = (low | high) & 0x8080_8080_8080_8080 == 0
            let flags: UInt64 = (isASCII ? 0xE0 : 0xA0) &<< 56 | bits &<< 53
            // Unsafe: makes a `String` from its bits. Safe: they're those of a small string (above), and the bytes are UTF-8 (the caller's word).
            return unsafe unsafeBitCast((low, high | flags), to: String.self)
        #else
            return nil
        #endif
    }
}

extension UInt8 {
    @inline(__always)
    var isJSONBlank: Bool { self == 0x20 || self == 0x09 || self == 0x0A || self == 0x0D }
}
