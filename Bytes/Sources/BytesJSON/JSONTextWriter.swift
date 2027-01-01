public import Bytes

/// Writes JSON into memory it keeps, so that writing one value after another allocates nothing once there's room for the longest.
///
/// ```swift
/// var writer = JSONTextWriter()
/// for message in messages {
///     writer.removeAll()
///     writer.write(message)
///     try connection.send(writer.bytes)
/// }
/// ```
///
/// Values are ``JSONWritable``. A type of its own is written by `@JSONRecord` or by hand:
///
/// ```swift
/// extension Point: JSONWritable {
///     func write(to writer: inout JSONTextWriter) {
///         writer.beginObject()
///         writer.write(x, as: "x")
///         writer.write(y, as: "y")
///         writer.endObject()
///     }
/// }
/// ```
///
/// All text is without blanks.
@safe @frozen public struct JSONTextWriter: ~Copyable, @unchecked Sendable {
    // What keeps stores inside the memory: `reserve` makes room before each, for all of the bytes it stores, which can be more than those that count. `start <= place <= limit`.

    /// The memory's first byte. (Before there's any, an address nothing is stored at: `place` and `limit` are the same.)
    @export(implementation) var start: UnsafeMutableRawPointer
    /// Where the next byte goes.
    @export(implementation) var place: UnsafeMutableRawPointer
    /// The memory's end.
    @export(implementation) var limit: UnsafeMutableRawPointer

    /// A writer without memory, or with some for a text of a known length.
    ///
    /// - Parameter capacity: How many bytes there's room for before more memory is needed.
    public init(capacity: Int = 0) {
        // Unsafe: an address without memory. Safe: nothing's stored where there's no room.
        unsafe start = UnsafeMutableRawPointer(bitPattern: 16).unsafelyUnwrapped
        unsafe place = start
        unsafe limit = start
        if capacity > 0 { grow(by: capacity) }
    }

    deinit { release() }

    // MARK: What's been written

    /// How many bytes have been written.
    @export(implementation)
    public var byteCount: Int { @inline(always) get { unsafe place - start } }

    /// How many bytes there's memory for.
    @export(implementation)
    public var capacity: Int { @inline(always) get { unsafe limit - start } }

    /// What's been written.
    @export(implementation)
    public var bytes: RawSpan {
        @_lifetime(borrow self) @inline(always) get {
            // Unsafe: a span of the memory. Safe: its first `byteCount` bytes are written, and it stays as it is while the writer is borrowed.
            unsafe _overrideLifetime(RawSpan(_unsafeStart: UnsafeRawPointer(start), byteCount: byteCount), borrowing: self)
        }
    }

    /// Forgets what's been written, and keeps the memory.
    @export(implementation) @inline(always)
    public mutating func removeAll() { unsafe place = start }

    /// Forgets what's been written, and gives the memory back.
    public mutating func releaseMemory() {
        release()
        // Unsafe: as in the initializer.
        unsafe start = UnsafeMutableRawPointer(bitPattern: 16).unsafelyUnwrapped
        unsafe place = start
        unsafe limit = start
    }

    private func release() {
        // Unsafe: the memory's end. Safe: it's this writer's own, which is about to go or to have none.
        if unsafe limit != start { unsafe start.deallocate() }
    }

    // MARK: Room

    /// Makes room for more bytes.
    @export(implementation) @inline(always)
    mutating func reserve(_ count: Int) {
        if unsafe unlikely(limit - place < count) { grow(by: count) }
    }

    /// More memory: at least twice as much.
    @usableFromInline @inline(never)
    mutating func grow(by count: Int) {
        let used = byteCount, capacity = max(256, unsafe (limit - start) &* 2, used + count)
        // Unsafe: raw memory. Safe: what's been written is copied to the new one, which has room for it, before the old one goes.
        let memory = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        unsafe memory.copyMemory(from: start, byteCount: used)
        release()
        unsafe start = memory
        unsafe place = memory + used
        unsafe limit = memory + capacity
    }

    // MARK: Stores

    // Unsafe, all of these: stores without a check. Safe: their callers have made room.

    @export(implementation) @inline(always)
    mutating func store(_ byte: UInt8) {
        unsafe place.storeBytes(of: byte, as: UInt8.self)
        unsafe place += 1
    }

    /// Stores eight bytes, the lowest first, of which `count` count.
    @export(implementation) @inline(always)
    mutating func store(_ word: UInt64, count: Int) {
        unsafe place.storeBytes(of: word.littleEndian, as: UInt64.self)
        unsafe place += count
    }

    /// Whether the last byte is this one.
    @export(implementation) @inline(always)
    func ends(with byte: UInt8) -> Bool { unsafe place > start && (place - 1).load(as: UInt8.self) == byte }
}

// MARK: - Values

/// A type that writes itself as JSON.
public protocol JSONWritable {
    /// Writes the value: one JSON value, whole.
    func write(to writer: inout JSONTextWriter)

    /// Whether the value isn't written as an object's member at all, nor its name: `true` for `nil`.
    var isOmittedAsMember: Bool { get }
}

public extension JSONWritable {
    @export(implementation)
    var isOmittedAsMember: Bool { @inline(always) get { false } }

    /// The value as JSON text. (For more than one, a ``JSONTextWriter`` keeps its memory.)
    @export(implementation)
    func json() -> [UInt8] {
        var writer = JSONTextWriter(capacity: 256)
        write(to: &writer)
        return [UInt8](copying: writer.bytes)
    }
}

public extension JSONTextWriter {
    /// Writes a value.
    @export(implementation) @inline(always)
    mutating func write(_ value: borrowing some JSONWritable) { value.write(to: &self) }

    /// Writes a value and a line feed: a line of JSON Lines, as ``JSONLines`` reads them.
    @export(implementation) @inline(__always)
    mutating func writeLine(_ value: borrowing some JSONWritable) {
        value.write(to: &self)
        append(0x0A)
    }

    // MARK: Objects and arrays

    /// Starts an object, whose members follow.
    @export(implementation) @inline(always)
    mutating func beginObject() { append(UInt8(ascii: "{")) }

    /// Writes an object's member, unless its value is one that's left out (``JSONWritable/isOmittedAsMember``).
    @export(implementation) @inline(always)
    mutating func write(_ value: borrowing some JSONWritable, as name: String) {
        guard !value.isOmittedAsMember else { return }
        writeName(name)
        value.write(to: &self)
    }

    /// Writes a member's name, for one whose value is written next.
    @export(implementation) @inline(always)
    mutating func writeName(_ name: String) {
        separate(after: UInt8(ascii: "{"))
        write(name)
        append(UInt8(ascii: ":"))
    }

    /// Ends the object.
    @export(implementation) @inline(always)
    mutating func endObject() { append(UInt8(ascii: "}")) }

    /// Starts an array, whose elements follow.
    @export(implementation) @inline(always)
    mutating func beginArray() { append(UInt8(ascii: "[")) }

    /// Writes the comma before an array's element that isn't the first, for one that is written next.
    @export(implementation) @inline(always)
    mutating func beginElement() { separate(after: UInt8(ascii: "[")) }

    /// Writes an array's element.
    @export(implementation) @inline(always)
    mutating func writeElement(_ value: borrowing some JSONWritable) {
        separate(after: UInt8(ascii: "["))
        value.write(to: &self)
    }

    /// Ends the array.
    @export(implementation) @inline(always)
    mutating func endArray() { append(UInt8(ascii: "]")) }

    @export(implementation) @inline(always)
    internal mutating func append(_ byte: UInt8) {
        reserve(1)
        store(byte)
    }

    /// A comma, unless what's before it opens the array or object.
    @export(implementation) @inline(always)
    internal mutating func separate(after opening: UInt8) {
        if !ends(with: opening) { append(UInt8(ascii: ",")) }
    }

    // MARK: For generated code

    /// Text of the code's own, which is JSON already: `,"name":`.
    @export(implementation) @inline(always)
    mutating func _write(literal: StaticString) {
        let count = literal.utf8CodeUnitCount
        reserve(count)
        // Unsafe: a copy without a check. Safe: there's room, and the literal has that many bytes. (Its length is known where this is inlined: it's a store or two.)
        unsafe place.copyMemory(from: literal.utf8Start, byteCount: count)
        unsafe place += count
    }

    /// A comma, if a member has been written.
    @export(implementation) @inline(always)
    mutating func _separateMember() { separate(after: UInt8(ascii: "{")) }

    // MARK: Literals

    /// Writes `null`.
    @export(implementation) @inline(always)
    mutating func writeNull() {
        reserve(8)
        store(0x6C6C_756E, count: 4)
    }
}

extension Bool: JSONWritable {
    @export(implementation) @inline(always)
    public func write(to writer: inout JSONTextWriter) {
        writer.reserve(8)
        writer.store(self ? 0x6575_7274 : 0x65_736C_6166, count: self ? 4 : 5)
    }
}

extension Optional: JSONWritable where Wrapped: JSONWritable {
    /// `nil` as `null`.
    @export(implementation) @inline(always)
    public func write(to writer: inout JSONTextWriter) {
        switch self {
        case let .some(value): value.write(to: &writer)
        case .none: writer.writeNull()
        }
    }

    @export(implementation)
    public var isOmittedAsMember: Bool { @inline(always) get { self == nil } }
}

extension Array: JSONWritable where Element: JSONWritable {
    @export(implementation)
    public func write(to writer: inout JSONTextWriter) {
        writer.append(UInt8(ascii: "["))
        guard !isEmpty else { return writer.append(UInt8(ascii: "]")) }
        // (Decided when it's compiled. Unsafe: another type for the array. Safe: it's the one it has.)
        if Element.self == Double.self { return unsafe writer.writeElements(unsafeBitCast(self, to: [Double].self)) }
        if Element.self == Float.self { return unsafe writer.writeElements(unsafeBitCast(self, to: [Float].self)) }
        for element in self {
            element.write(to: &writer)
            writer.append(UInt8(ascii: ","))
        }
        // The last comma is the bracket's place. Unsafe: a store without a check. Safe: the comma was stored there.
        unsafe (writer.place - 1).storeBytes(of: UInt8(ascii: "]"), as: UInt8.self)
    }
}

extension JSONTextWriter {
    /// The elements of an array of numbers that has some, and its last bracket: one check for each that there's room, and the place in a register.
    @export(implementation) @inline(always)
    mutating func writeElements<Number: BitwiseCopyable>(_ numbers: [Number]) {
        // Unsafe, all of this: stores without checks. Safe: there's room for a number and a comma each time, and the last comma is the bracket's place.
        var place = unsafe place
        for index in numbers.indices {
            if unsafe unlikely(limit - place < 56) {
                unsafe self.place = place
                grow(by: 56)
                unsafe place = self.place
            }
            // (Decided when it's compiled: they're `Double`s or `Float`s. Their bits are loaded as an integer, where that's what is needed.)
            unsafe place = Number.self == Double.self
                ? storeDouble(unsafeBitCast(numbers[index], to: UInt64.self), at: place) : storeFloat(unsafeBitCast(numbers[index], to: UInt32.self), at: place)
            unsafe place.storeBytes(of: UInt8(ascii: ","), as: UInt8.self)
            unsafe place += 1
        }
        unsafe (place - 1).storeBytes(of: UInt8(ascii: "]"), as: UInt8.self)
        unsafe self.place = place
    }
}

/// As an object, its members in the dictionary's own order, which is another each time a program runs.
extension Dictionary: JSONWritable where Key == String, Value: JSONWritable {
    @export(implementation)
    public func write(to writer: inout JSONTextWriter) {
        writer.append(UInt8(ascii: "{"))
        guard !isEmpty else { return writer.append(UInt8(ascii: "}")) }
        for (name, value) in self {
            writer.write(name)
            writer.append(UInt8(ascii: ":"))
            value.write(to: &writer)
            writer.append(UInt8(ascii: ","))
        }
        // Unsafe and safe as an array's.
        unsafe (writer.place - 1).storeBytes(of: UInt8(ascii: "}"), as: UInt8.self)
    }
}

// MARK: - Strings

extension String: JSONWritable {
    @export(implementation) @inline(always)
    public func write(to writer: inout JSONTextWriter) {
        #if _pointerBitWidth(_64) && _endian(little)
        // Up to 15 bytes are in the string itself: eight in its first word, up to seven in its second, whose last byte has the count and the bit that says so. (That's Swift's ABI on Apple's
        // systems, and how it is on others.)
        // Unsafe: a string's words. Safe: there are two, and they're only looked at.
        let words = unsafe unsafeBitCast(self, to: SIMD2<UInt64>.self)
        if words.y & 0x2000_0000_0000_0000 != 0 {
            let count = Int(truncatingIfNeeded: words.y &>> 56 & 0xF)
            return writer.write(bytes: bitCast(SIMD2(words.x, words.y & 0x00FF_FFFF_FFFF_FFFF), to: SIMD16<UInt8>.self), count: count)
        }
        #endif
        writer.writeLong(self)
    }
}

extension JSONTextWriter {
    /// Writes a string that isn't a `String`.
    public mutating func write(_ text: UTF8Span) { unsafe place = write(utf8: text.span.bytes, at: place) }

    /// A string of up to 15 bytes, with zeros after them.
    @export(implementation) @inline(always)
    mutating func write(bytes: SIMD16<UInt8>, count: Int) {
        // A quote, 16 bytes, and a quote.
        reserve(18)
        // The first of the zeros stops the search, as a character that needs an escape does.
        guard bytes.jsonPlainCount == count else { return writeEscaping(bytes, count: count) }
        // Unsafe: stores without a check. Safe: there's room for all 18.
        unsafe place.storeBytes(of: UInt8(ascii: "\""), as: UInt8.self)
        unsafe (place + 1).storeBytes(of: bytes, as: SIMD16<UInt8>.self)
        unsafe (place + 1 + count).storeBytes(of: UInt8(ascii: "\""), as: UInt8.self)
        unsafe place += count &+ 2
    }

    @usableFromInline @inline(never)
    mutating func writeEscaping(_ bytes: SIMD16<UInt8>, count: Int) {
        // Unsafe: a span of the first `count` bytes. Safe: there are 16.
        withUnsafeBytes(of: bytes) { unsafe place = write(utf8: RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: $0[..<count])), at: place) }
    }

    @usableFromInline @inline(never)
    mutating func writeLong(_ text: String) {
        // Unsafe: a span of the buffer. Safe: it's used while the buffer is lent. (Where the bytes are is in the string's words, which this reads here; asking for a span calls the library.)
        let end = text.utf8.withContiguousStorageIfAvailable { unsafe write(utf8: RawSpan(_unsafeElements: $0), at: place) }
        unsafe place = if let end = unsafe end { unsafe end } else { unsafe write(utf8: text.utf8.span.bytes, at: place) }
    }

    /// Writes a string's UTF-8, between quotes, from `place` on, and gives the place after it. (The writer's own is the caller's to set: it stays in a register over many of these.)
    @unsafe @usableFromInline @inline(never)
    mutating func write(utf8 text: RawSpan, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        let bytes = UncheckedRawSpan(text), count = text.byteCount, place = unsafe room(for: count &+ 24, at: place), output = unsafe place + 1
        // Unsafe from here on: loads and stores without checks. Safe: 16 bytes are only loaded where there are as many, and there's room for the text, 16 bytes more, and the quotes.
        unsafe place.storeBytes(of: UInt8(ascii: "\""), as: UInt8.self)
        guard count >= 16 else {
            if count > 0 {
                let lanes = Self.tail(of: bytes, from: 0)
                unsafe output.storeBytes(of: lanes, as: SIMD16<UInt8>.self)
                if unlikely(lanes.jsonPlainCount < count) { return unsafe writeEscapes(text, from: 0, at: output) }
            }
            unsafe (output + count).storeBytes(of: UInt8(ascii: "\""), as: UInt8.self)
            return unsafe output + (count &+ 1)
        }
        var offset = 0
        while count &- offset >= 64 {
            guard unsafe !copy64(bytes, from: offset, to: output + offset) else { return unsafe writeEscapes(text, from: offset, at: output + offset) }
            offset &+= 64
        }
        while true {
            // The last 16 again have some of those before them.
            let next = min(offset, count &- 16), lanes = unsafe bytes.sixteenBytes(at: next)
            unsafe (output + next).storeBytes(of: lanes, as: SIMD16<UInt8>.self)
            if unlikely(ByteMatches(lanes.jsonPlainEnds).any) { return unsafe writeEscapes(text, from: next, at: output + next) }
            offset = next &+ 16
            if offset == count { break }
        }
        unsafe (output + count).storeBytes(of: UInt8(ascii: "\""), as: UInt8.self)
        return unsafe output + (count &+ 1)
    }

    /// Copies 64 bytes, and says whether one of them needs an escape.
    @unsafe @inline(__always)
    private func copy64(_ bytes: borrowing UncheckedRawSpan, from offset: Int, to output: UnsafeMutableRawPointer) -> Bool {
        // Unsafe: loads and stores without checks. Safe: the caller has compared, and made room.
        let first = unsafe bytes.sixteenBytes(at: offset), second = unsafe bytes.sixteenBytes(at: offset &+ 16)
        let third = unsafe bytes.sixteenBytes(at: offset &+ 32), fourth = unsafe bytes.sixteenBytes(at: offset &+ 48)
        unsafe output.storeBytes(of: first, as: SIMD16<UInt8>.self)
        unsafe (output + 16).storeBytes(of: second, as: SIMD16<UInt8>.self)
        unsafe (output + 32).storeBytes(of: third, as: SIMD16<UInt8>.self)
        unsafe (output + 48).storeBytes(of: fourth, as: SIMD16<UInt8>.self)
        let ends = ByteMatches(first.jsonPlainEnds) | ByteMatches(second.jsonPlainEnds) | ByteMatches(third.jsonPlainEnds) | ByteMatches(fourth.jsonPlainEnds)
        return ends.any
    }

    /// Makes room for more bytes from `place` on, which is where the text ends now.
    @unsafe @inline(__always)
    mutating func room(for count: Int, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        guard unsafe unlikely(limit - place < count) else { return unsafe place }
        unsafe self.place = place
        grow(by: count)
        return unsafe self.place
    }

    /// The last bytes from `offset` on, fewer than 16 and at least one, with zeros after them.
    @inline(__always)
    private static func tail(of bytes: borrowing UncheckedRawSpan, from offset: Int) -> SIMD16<UInt8> {
        let count = bytes.byteCount, left = count &- offset
        // Unsafe: loads without checks. Safe: each is after a comparison that says there are that many. They end where the text does, and what they have of the bytes before is shifted out.
        if left >= 8 {
            let last = unsafe bytes.eightBytes(at: count &- 8)
            return unsafe bitCast(SIMD2(bytes.eightBytes(at: offset), left == 8 ? 0 : last &>> UInt64(8 &* (16 &- left))), to: SIMD16<UInt8>.self)
        }
        if count >= 8 {
            return unsafe bitCast(SIMD2(bytes.eightBytes(at: count &- 8) &>> UInt64(8 &* (8 &- left)), 0), to: SIMD16<UInt8>.self)
        }
        var word: UInt64 = 0
        if left >= 4 {
            word = unsafe UInt64(bytes.fourBytes(at: offset)) | UInt64(bytes.fourBytes(at: count &- 4)) &<< UInt64(8 &* (left &- 4))
        } else {
            word = unsafe UInt64(bytes.byte(at: offset)) | UInt64(bytes.byte(at: offset &+ left &>> 1)) &<< UInt64(8 &* (left &>> 1)) | UInt64(bytes.byte(at: count &- 1)) &<< UInt64(8 &* (left &- 1))
        }
        return bitCast(SIMD2(word, 0), to: SIMD16<UInt8>.self)
    }

    /// The rest of a string, from one of 16 bytes on that aren't all plain, and its closing quote.
    @unsafe @inline(never)
    private mutating func writeEscapes(_ text: RawSpan, from start: Int, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        var output = unsafe place, left = text.byteCount &- start
        // Unsafe from here on: loads and stores without checks. Safe: 64 bytes are escaped where another 64 follow them, and there's always room for what they can become, the 64 that are
        // written at a time, the bytes that are left, and the quote.
        // (It isn't empty: there's something to escape in it.)
        text.withUnsafeBytes { bytes in
            var source = unsafe bytes.baseAddress.unsafelyUnwrapped + start
            while left >= 128 {
                unsafe output = Self.writeEscapes(source, count: 64, at: room(for: left &+ 400, at: output))
                unsafe source += 64
                left &-= 64
            }
            // The last bytes with zeros after them.
            withUnsafeTemporaryAllocation(byteCount: 192, alignment: 16) { last in
                unsafe last.initializeMemory(as: UInt8.self, repeating: 0)
                unsafe last.baseAddress.unsafelyUnwrapped.copyMemory(from: source, byteCount: left)
                var source = unsafe UnsafeRawPointer(last.baseAddress.unsafelyUnwrapped)
                while left > 0 {
                    let count = min(left, 64)
                    unsafe output = Self.writeEscapes(source, count: count, at: room(for: left &+ 400, at: output))
                    unsafe source += count
                    left &-= count
                }
            }
        }
        unsafe output.storeBytes(of: UInt8(ascii: "\""), as: UInt8.self)
        return unsafe output + 1
    }

    /// Writes up to 64 bytes of a string, and gives the place after them. All 64 are copied, and those after each escape again: that takes no jump but the loop's, where jumps to copy just as
    /// many as there are before the next escape would be foreseen wrongly.
    ///
    /// - Precondition: Unsafe: there are 128 bytes at `source`, and there's room for 448 at `output`.
    @unsafe @inline(__always)
    private static func writeEscapes(_ source: UnsafeRawPointer, count: Int, at output: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        let block = unsafe copy64(from: source, to: output)
        var marks = block.mask { ByteMatches($0.vector.jsonPlainEnds) } & ~0 &>> UInt64(64 &- count), output = unsafe output, copied = 0
        while marks != 0 {
            let index = marks.trailingZeroBitCount, escape = unsafe escape(of: source.load(fromByteOffset: index, as: UInt8.self))
            unsafe output += index &- copied
            unsafe output.storeBytes(of: escape.littleEndian, as: UInt64.self)
            unsafe output += escape &>> 48 == 0 ? 2 : 6
            copied = index &+ 1
            unsafe _ = copy64(from: source + copied, to: output)
            marks &= marks &- 1
        }
        return unsafe output + (count &- copied)
    }

    /// Copies 64 bytes, and gives them.
    @unsafe @inline(__always)
    private static func copy64(from source: UnsafeRawPointer, to output: UnsafeMutableRawPointer) -> ByteBlock {
        let block = unsafe ByteBlock(source.loadUnaligned(as: SIMD16<UInt8>.self), source.loadUnaligned(fromByteOffset: 16, as: SIMD16<UInt8>.self),
                                     source.loadUnaligned(fromByteOffset: 32, as: SIMD16<UInt8>.self), source.loadUnaligned(fromByteOffset: 48, as: SIMD16<UInt8>.self))
        unsafe output.storeBytes(of: block.lanes0.vector, as: SIMD16<UInt8>.self)
        unsafe output.storeBytes(of: block.lanes1.vector, toByteOffset: 16, as: SIMD16<UInt8>.self)
        unsafe output.storeBytes(of: block.lanes2.vector, toByteOffset: 32, as: SIMD16<UInt8>.self)
        unsafe output.storeBytes(of: block.lanes3.vector, toByteOffset: 48, as: SIMD16<UInt8>.self)
        return block
    }

    /// The escape of a quote, a backslash, or a control character: two bytes, or six and a mark above them.
    @inline(__always)
    private static func escape(of byte: UInt8) -> UInt64 {
        // `b`, `t`, `n`, nothing, `f`, and `r` for 8 to 13; a quote and a backslash are their own.
        let place = UInt64(byte &- 8), letter = place < 6 ? 0x7266_006E_7462 as UInt64 &>> (8 &* place) & 0xFF : 0, short = byte < 0x20 ? letter : UInt64(byte)
        // `\u00` and two digits.
        let low = UInt64(byte & 0xF), digit = low &+ (low > 9 ? 0x57 : 0x30)
        return short != 0 ? short &<< 8 | 0x5C : 1 &<< 48 | digit &<< 40 | (0x30 &+ UInt64(byte &>> 4)) &<< 32 | 0x3030_755C
    }
}
