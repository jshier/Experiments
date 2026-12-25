internal import Bytes

/// Builds a value from a text's tokens (`JSONIndexer`): simdjson's second stage.
///
/// It accepts exactly JSON. What it throws for anything else doesn't say what's wrong, except for the limits: the scalar reader is asked then.
@safe struct JSONIndexReader: ~Copyable, ~Escapable {
    /// What's known of the text's bytes.
    enum Encoding {
        case ascii, utf8
        /// Not UTF-8 everywhere: strings are repaired one by one.
        case unknown
    }

    private let text: RawSpan
    private let encoding: Encoding
    private var remainingValueCount: Int
    private var indexer: JSONIndexer
    /// The current chunk's tokens, from where it starts.
    private let entries: UnsafeMutablePointer<UInt16>
    private var chunkStart = 0, position = 0, count = 0
    /// The elements and members read so far of the arrays and objects that aren't closed yet: each moves to an array of its size when its end is found.
    private var elements = JSONStack<JSONValue>()
    private var members = JSONStack<JSONObject.Member>()
    /// A string with escapes, while it's put together.
    private var unescaped: [UInt8] = []

    /// - Precondition: Unsafe: `entries` has room for `JSONIndexer.capacity` tokens for as long as the reader exists.
    @unsafe @_lifetime(copy text)
    init(text: RawSpan, encoding: Encoding, maximumValueCount: Int, entries: UnsafeMutablePointer<UInt16>) {
        self.text = text
        self.encoding = encoding
        remainingValueCount = maximumValueCount
        indexer = JSONIndexer(text)
        unsafe self.entries = entries
    }

    // MARK: Tokens

    /// The next token's offset in the text.
    @inline(__always)
    private mutating func token() throws(BytesError) -> Int {
        if unlikely(position == count) {
            guard try fill() else { throw .insufficientData }
        }
        // Unsafe: a load through the pointer. Safe: `position < count`, and the indexer wrote that many.
        let offset = unsafe chunkStart &+ Int(entries[position])
        position &+= 1
        return offset
    }

    /// Indexes chunks until one has a token; `false` at the text's end.
    @inline(never)
    private mutating func fill() throws(BytesError) -> Bool {
        while !indexer.isAtEnd {
            let start = indexer.offset
            // Unsafe: the pointer. Safe: it has the room (`init`).
            guard let count = unsafe indexer.next(into: entries) else { throw .invalidValue }
            (chunkStart, position, self.count) = (start, 0, count)
            if count > 0 { return true }
        }
        return false
    }

    /// Whether no token is left.
    mutating func isAtEnd() throws(BytesError) -> Bool {
        guard position == count else { return false }
        return try !fill()
    }

    /// - Precondition: `offset` is a token's; not checked.
    @unsafe @inline(__always)
    private func byte(atToken offset: Int) -> UInt8 {
        // Unsafe: an unchecked load. Safe: tokens are the text's bytes (the precondition).
        unsafe text.unsafeLoad(fromUncheckedByteOffset: offset, as: UInt8.self)
    }

    /// The next token's byte: for brackets, commas, and colons.
    @inline(__always)
    private mutating func mark() throws(BytesError) -> UInt8 {
        // Unsafe: a token's offset. Safe: it's one.
        try unsafe byte(atToken: token())
    }

    // MARK: Values

    mutating func value(depth: Int) throws(BytesError) -> JSONValue { try value(at: token(), depth: depth) }

    @inline(__always)
    private mutating func value(at offset: Int, depth: Int) throws(BytesError) -> JSONValue {
        guard remainingValueCount > 0 else { throw .limitExceeded }
        remainingValueCount &-= 1
        // Unsafe: a token's offset. Safe: it's one.
        switch unsafe byte(atToken: offset) {
        case UInt8(ascii: "\""): return try .string(string(at: offset))
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number(at: offset)
        case UInt8(ascii: "{"): return try .object(object(depth: depth))
        case UInt8(ascii: "["): return try .array(array(depth: depth))
        case UInt8(ascii: "t"): return try word("true", .bool(true), at: offset)
        case UInt8(ascii: "f"): return try word("false", .bool(false), at: offset)
        case UInt8(ascii: "n"): return try word("null", .null, at: offset)
        default: throw .invalidValue
        }
    }

    @inline(never)
    private mutating func object(depth: Int) throws(BytesError) -> JSONObject {
        guard depth > 0 else { throw .limitExceeded }
        var object = JSONObject(), offset = try token()
        // Unsafe, here and below: a token's offset. Safe: it's one.
        if unsafe byte(atToken: offset) == UInt8(ascii: "}") { return object }
        let start = members.count
        while true {
            guard unsafe byte(atToken: offset) == UInt8(ascii: "\"") else { throw .invalidValue }
            let name = try string(at: offset)
            guard try mark() == UInt8(ascii: ":") else { throw .invalidValue }
            let value = try value(at: token(), depth: depth &- 1)
            members.append(JSONObject.Member(name: name, value: value))
            let mark = try mark()
            guard mark == UInt8(ascii: ",") else {
                guard mark == UInt8(ascii: "}") else { throw .invalidValue }
                object.members = members.removeAll(from: start)
                return object
            }
            offset = try token()
        }
    }

    @inline(never)
    private mutating func array(depth: Int) throws(BytesError) -> [JSONValue] {
        guard depth > 0 else { throw .limitExceeded }
        var offset = try token()
        // Unsafe: a token's offset. Safe: it's one.
        if unsafe byte(atToken: offset) == UInt8(ascii: "]") { return [] }
        let start = elements.count
        while true {
            let value = try value(at: offset, depth: depth &- 1)
            elements.append(value)
            let mark = try mark()
            guard mark == UInt8(ascii: ",") else {
                guard mark == UInt8(ascii: "]") else { throw .invalidValue }
                return elements.removeAll(from: start)
            }
            offset = try token()
        }
    }

    // MARK: Words and numbers

    /// Whether a number or a word may end at `offset`. Quotes and opening brackets needn't be told apart: they're tokens, and wrong ones there.
    @inline(__always)
    private func isBoundary(_ offset: Int) -> Bool {
        guard offset < text.byteCount else { return true }
        // Unsafe: an unchecked load. Safe: within the text (just checked; offsets aren't negative).
        return switch unsafe text.unsafeLoad(fromUncheckedByteOffset: offset, as: UInt8.self) {
        case UInt8(ascii: ","), UInt8(ascii: "]"), UInt8(ascii: "}"), 0x20, 0x09, 0x0A, 0x0D: true
        default: false
        }
    }

    @inline(__always)
    private func word(_ word: StaticString, _ value: JSONValue, at offset: Int) throws(BytesError) -> JSONValue {
        let end = offset &+ word.utf8CodeUnitCount
        guard end <= text.byteCount, text.extracting(offset..<end).bytesEqual(word.bytes), isBoundary(end) else { throw .invalidValue }
        return value
    }

    @inline(__always)
    private func isByte(_ byte: UInt8, at offset: Int) -> Bool {
        // Unsafe: an unchecked load. Safe: within the text (checked first; offsets aren't negative).
        unsafe offset < text.byteCount && text.unsafeLoad(fromUncheckedByteOffset: offset, as: UInt8.self) == byte
    }

    @inline(never)
    private func number(at start: Int) throws(BytesError) -> JSONValue {
        let isNegative = isByte(UInt8(ascii: "-"), at: start), first = isNegative ? start &+ 1 : start
        let whole = text.asciiDigitRun(at: first)
        // A digit, and a zero only by itself.
        guard whole.end > first, whole.end == first &+ 1 || !isByte(UInt8(ascii: "0"), at: first) else { throw .invalidValue }
        var digits = whole.value, digitCount = whole.end &- first, exponent = 0, end = whole.end, isInteger = true
        if isByte(UInt8(ascii: "."), at: end) {
            let fraction = text.asciiDigitRun(at: end &+ 1), count = fraction.end &- end &- 1
            guard count > 0 else { throw .invalidValue }
            digitCount &+= count
            if digitCount <= 19 { digits = digits &* JSONNumber.powers[count] &+ fraction.value }
            (exponent, end, isInteger) = (0 &- count, fraction.end, false)
        }
        if isByte(UInt8(ascii: "e"), at: end) || isByte(UInt8(ascii: "E"), at: end) {
            end &+= 1
            let isBelow = isByte(UInt8(ascii: "-"), at: end)
            if isBelow || isByte(UInt8(ascii: "+"), at: end) { end &+= 1 }
            let power = text.asciiDigitRun(at: end)
            guard power.end > end else { throw .invalidValue }
            // (More digits than that are for the standard library, whatever they are.)
            if power.end &- end > 9 { digitCount = .max }
            exponent &+= isBelow ? 0 &- Int(truncatingIfNeeded: power.value) : Int(truncatingIfNeeded: power.value)
            (end, isInteger) = (power.end, false)
        }
        guard isBoundary(end) else { throw .invalidValue }
        // 19 digits are below 2^64.
        if digitCount <= 19 {
            if isInteger, digits <= UInt64(Int64.max) { return .integer(isNegative ? 0 &- Int64(digits) : Int64(digits)) }
            if !isInteger, let number = JSONNumber.double(digits, exponent: exponent) { return .double(isNegative ? -number : number) }
        }
        guard let value = JSONNumber.value(of: text.extracting(start..<end), isInteger: isInteger) else { throw .invalidValue }
        return value
    }

    // MARK: Strings

    /// The string whose opening quote is at `offset`, the token before.
    @inline(__always)
    private mutating func string(at offset: Int) throws(BytesError) -> String {
        let end = try token()
        // Unsafe: a token's offset. Safe: it's one. (In a string, it's an escape's backslash or the closing quote.)
        guard unsafe byte(atToken: end) == UInt8(ascii: "\"") else { return try string(from: offset &+ 1, firstEscape: end) }
        // Unsafe: an unchecked part of the text. Safe: both are tokens, one after the other.
        return unsafe string(of: text.extracting(unchecked: (offset &+ 1)..<end))
    }

    @inline(__always)
    private func string(of bytes: RawSpan) -> String {
        guard encoding != .unknown else { return repaired(bytes) }
        // Unsafe: skips validation. Safe: the whole text is valid, and these bytes are between two of its characters that are ASCII.
        return unsafe String(copying: UTF8Span(unchecked: Span<UInt8>(viewing: bytes), isKnownASCII: encoding == .ascii))
    }

    /// (Out of line: rare, and its room on the stack would count for every level of nesting.)
    @inline(never)
    private func repaired(_ bytes: RawSpan) -> String { String(decoding: bytes, as: UTF8.self) }

    /// A string with escapes: the runs between them, copied, and what they stand for.
    @inline(never)
    private mutating func string(from offset: Int, firstEscape: Int) throws(BytesError) -> String {
        var start = offset, escape = firstEscape
        unescaped.removeAll(keepingCapacity: true)
        // Unsafe: a token's offset. Safe: it's one.
        while unsafe byte(atToken: escape) == UInt8(ascii: "\\") {
            unescaped.append(copying: text.extracting(start..<escape))
            // (A string has an end, so there's a byte after every backslash.)
            let byte = text.byte(at: escape &+ 1)
            start = escape &+ 2
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): unescaped.append(byte)
            case UInt8(ascii: "b"): unescaped.append(0x08)
            case UInt8(ascii: "f"): unescaped.append(0x0C)
            case UInt8(ascii: "n"): unescaped.append(0x0A)
            case UInt8(ascii: "r"): unescaped.append(0x0D)
            case UInt8(ascii: "t"): unescaped.append(0x09)
            case UInt8(ascii: "u"):
                var unit = try codeUnit(at: start)
                start &+= 4
                if unit & 0xF800 == 0xD800 {
                    // A high surrogate, and a low one as its own escape, the next token.
                    let next = try token()
                    guard unit < 0xDC00, next == start, isByte(UInt8(ascii: "u"), at: next &+ 1) else { throw .invalidValue }
                    let low = try codeUnit(at: next &+ 2)
                    guard low & 0xFC00 == 0xDC00 else { throw .invalidValue }
                    unit = 0x10000 + (unit - 0xD800) << 10 + (low - 0xDC00)
                    start = next &+ 6
                }
                // Can't be nil: surrogates have been told apart.
                guard let scalar = Unicode.Scalar(unit) else { throw .invalidValue }
                UTF8.encode(scalar) { unescaped.append($0) }
            default: throw .invalidValue
            }
            escape = try token()
        }
        unescaped.append(copying: text.extracting(start..<escape))
        guard encoding != .unknown else { return String(decoding: unescaped, as: UTF8.self) }
        // Unsafe: skips validation. Safe: whole characters of a valid text, and scalars' own.
        return unsafe String(copying: UTF8Span(unchecked: unescaped.span, isKnownASCII: false))
    }

    /// The four hexadecimal digits at `offset`.
    private func codeUnit(at offset: Int) throws(BytesError) -> UInt32 {
        guard offset &+ 4 <= text.byteCount else { throw .insufficientData }
        var unit: UInt32 = 0
        for index in 0..<4 {
            guard let digit = text.byte(at: offset &+ index).asciiHexDigitValue else { throw .invalidValue }
            unit = unit << 4 | UInt32(digit)
        }
        return unit
    }
}

// MARK: -

/// Elements of several arrays being read, one inside the other: the innermost one's are last, and leave together as an array of just their size. (Arrays that
/// grow one element at a time are allocated several times each.)
@safe struct JSONStack<Element>: ~Copyable {
    private var storage: UnsafeMutablePointer<Element>?
    private var capacity = 0
    private(set) var count = 0

    init() { unsafe storage = nil }

    deinit {
        // Unsafe: the storage's own memory. Safe: exactly `count` elements are initialized, and nothing else has the pointer.
        guard let storage = unsafe storage else { return }
        unsafe storage.deinitialize(count: count)
        unsafe storage.deallocate()
    }

    @inline(__always)
    mutating func append(_ element: consuming Element) {
        if unlikely(count == capacity) { grow() }
        // Unsafe: a store past the initialized elements. Safe: `count < capacity`.
        unsafe storage.unsafelyUnwrapped.advanced(by: count).initialize(to: element)
        count &+= 1
    }

    @inline(never)
    private mutating func grow() {
        let capacity = Swift.max(16, capacity * 2)
        // Unsafe: new memory, and the elements moved to it. Safe: it has room for them, and the old memory isn't used again.
        let storage = UnsafeMutablePointer<Element>.allocate(capacity: capacity)
        if let old = unsafe self.storage {
            unsafe storage.moveInitialize(from: old, count: count)
            unsafe old.deallocate()
        }
        unsafe self.storage = storage
        self.capacity = capacity
    }

    /// Takes the elements from `start` on, at least one.
    @inline(__always)
    mutating func removeAll(from start: Int) -> [Element] {
        precondition(start >= 0 && start < count, "No elements to take")
        let taken = count &- start
        // Unsafe: moves elements out of the storage. Safe: `start..<count` are initialized, the array has room for exactly them, and `count` no longer
        // includes them.
        let first = unsafe storage.unsafelyUnwrapped + start
        count = start
        // (`Array(unsafeUninitializedCapacity:)` would move them at once, but allocates through generic code that isn't specialized here: a metadata lookup
        // for each array.)
        var array: [Element] = []
        array.reserveCapacity(taken)
        for index in 0..<taken { unsafe array.append(first.advanced(by: index).move()) }
        return array
    }
}
