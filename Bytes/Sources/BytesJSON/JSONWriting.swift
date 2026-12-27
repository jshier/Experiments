internal import Bytes

public extension JSONValue {
    /// How a value is laid out.
    enum Style: Sendable {
        /// Without blanks.
        case compact
        /// A line for each member of an object, indented by tabs, with a tab after its colon; an array's elements one after the other. (cJSON's layout, which
        /// iperf3's reports have.)
        case indented
    }

    /// The value as JSON text, laid out as `style` says. (For more than one, a ``JSONTextWriter`` keeps its memory.)
    func json(_ style: Style) -> [UInt8] {
        var writer = JSONTextWriter(capacity: 256)
        writer.write(self, style: style)
        return [UInt8](copying: writer.bytes)
    }
}

public extension [UInt8] {
    /// Appends a value as JSON text.
    mutating func append(_ value: JSONValue, style: JSONValue.Style = .compact) {
        var writer = JSONTextWriter(capacity: 256)
        writer.write(value, style: style)
        append(copying: writer.bytes)
    }
}

extension JSONValue: JSONWritable {
    /// Writes the value without blanks.
    public func write(to writer: inout JSONTextWriter) {
        // Unsafe: the writer's place, on its way through all of the values in a register. Safe: it's stored again before anything else is written.
        unsafe writer.place = writer.write(self, at: writer.room(for: JSONTextWriter.valueRoom, at: writer.place))
    }
}

/// Values written with the place in a register from one to the next: each function is given it and gives it back.
///
/// Room is made for a member's name and value, or an element, and the comma at once. What doesn't fit in that makes its own, and leaves at least ``roomAfter`` for the next comma or bracket: an
/// array or object too, however many of them end one after the other.
private extension JSONTextWriter {
    /// Room for any value that isn't a long string, an array, or an object, and what follows it: 48 bytes for a number, or 18 for a short string, and a comma.
    static var valueRoom: Int { 56 }

    /// Room for a name that isn't long, quotes and a colon included.
    static var nameRoom: Int { 24 }

    /// Room that there always is after a value.
    static var roomAfter: Int { 8 }

    /// Writes a value where there's `valueRoom`.
    @unsafe @inline(__always)
    mutating func write(_ value: JSONValue, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        // Unsafe, all of the stores. Safe: the caller has made room.
        switch value {
        case .null:
            unsafe place.storeBytes(of: UInt32(0x6C6C_756E).littleEndian, as: UInt32.self)
            return unsafe place + 4
        case let .bool(isTrue):
            unsafe place.storeBytes(of: (isTrue ? 0x6575_7274 : 0x65_736C_6166 as UInt64).littleEndian, as: UInt64.self)
            return unsafe place + (isTrue ? 4 : 5)
        case let .integer(number):
            unsafe place.storeBytes(of: UInt8(ascii: "-"), as: UInt8.self)
            return unsafe JSONDigits.store(number.magnitude, at: place + (number < 0 ? 1 : 0))
        case let .double(number): return unsafe JSONDigits.store(number, at: place)
        case let .string(text): return unsafe write(text, at: place)
        case let .array(elements): return unsafe write(elements, at: place)
        case let .object(object): return unsafe write(object.members, at: place)
        }
    }

    /// Writes a string where there's room for a short one.
    @unsafe @inline(__always)
    mutating func write(_ text: String, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        #if _pointerBitWidth(_64) && _endian(little)
        // As `String.write(to:)`.
        let words = unsafe unsafeBitCast(text, to: SIMD2<UInt64>.self)
        if words.y & 0x2000_0000_0000_0000 != 0 {
            let count = Int(truncatingIfNeeded: words.y &>> 56 & 0xF), bytes = bitCast(SIMD2(words.x, words.y & 0x00FF_FFFF_FFFF_FFFF), to: SIMD16<UInt8>.self)
            if likely(bytes.jsonPlainCount == count) {
                unsafe place.storeBytes(of: UInt8(ascii: "\""), as: UInt8.self)
                unsafe (place + 1).storeBytes(of: bytes, as: SIMD16<UInt8>.self)
                unsafe (place + 1 + count).storeBytes(of: UInt8(ascii: "\""), as: UInt8.self)
                return unsafe place + (count &+ 2)
            }
        }
        #endif
        // Where the bytes are is in the string's words, which this reads here; asking for a span calls the library. Unsafe: a span of the buffer. Safe: it's used while the buffer is lent.
        let end = text.utf8.withContiguousStorageIfAvailable { unsafe write(utf8: RawSpan(_unsafeElements: $0), at: place) }
        return if let end = unsafe end { unsafe end } else { unsafe writeBridged(text, at: place) }
    }

    @unsafe @inline(never)
    mutating func writeBridged(_ text: String, at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer { unsafe write(utf8: text.utf8.span.bytes, at: place) }

    @unsafe @inline(never)
    mutating func write(_ elements: [JSONValue], at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        var place = unsafe room(for: 2 &+ Self.roomAfter, at: place)
        unsafe place.storeBytes(of: UInt8(ascii: "["), as: UInt8.self)
        guard !elements.isEmpty else {
            unsafe (place + 1).storeBytes(of: UInt8(ascii: "]"), as: UInt8.self)
            return unsafe place + 2
        }
        for element in elements {
            // (The bracket's or the comma's byte, which is stored already, and what follows.)
            unsafe place = write(element, at: room(for: Self.valueRoom, at: place + 1))
            unsafe place.storeBytes(of: UInt8(ascii: ","), as: UInt8.self)
        }
        // The last comma is the bracket's place.
        unsafe place.storeBytes(of: UInt8(ascii: "]"), as: UInt8.self)
        return unsafe room(for: Self.roomAfter, at: place + 1)
    }

    @unsafe @inline(never)
    mutating func write(_ members: [JSONObject.Member], at place: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        var place = unsafe room(for: 2 &+ Self.roomAfter, at: place)
        unsafe place.storeBytes(of: UInt8(ascii: "{"), as: UInt8.self)
        guard !members.isEmpty else {
            unsafe (place + 1).storeBytes(of: UInt8(ascii: "}"), as: UInt8.self)
            return unsafe place + 2
        }
        for member in members {
            unsafe place = write(member.name, at: room(for: Self.nameRoom, at: place + 1))
            unsafe place.storeBytes(of: UInt8(ascii: ":"), as: UInt8.self)
            unsafe place = write(member.value, at: room(for: Self.valueRoom, at: place + 1))
            unsafe place.storeBytes(of: UInt8(ascii: ","), as: UInt8.self)
        }
        unsafe place.storeBytes(of: UInt8(ascii: "}"), as: UInt8.self)
        return unsafe room(for: Self.roomAfter, at: place + 1)
    }
}

public extension JSONTextWriter {
    /// Writes a value, laid out one way or the other.
    mutating func write(_ value: JSONValue, style: JSONValue.Style) {
        switch style {
        case .compact: value.write(to: &self)
        case .indented: writeIndented(value, depth: 0)
        }
    }
}

private extension JSONTextWriter {
    mutating func startLine(_ depth: Int) {
        append(UInt8(ascii: "\n"))
        for _ in 0..<depth { append(UInt8(ascii: "\t")) }
    }

    mutating func writeIndented(_ value: JSONValue, depth: Int) {
        switch value {
        case .null, .bool, .integer, .double, .string: value.write(to: &self)
        case let .array(elements):
            beginArray()
            for (index, element) in elements.enumerated() {
                if index > 0 { _write(literal: ", ") }
                writeIndented(element, depth: depth &+ 1)
            }
            endArray()
        case let .object(object):
            beginObject()
            for (index, member) in object.members.enumerated() {
                if index > 0 { append(UInt8(ascii: ",")) }
                startLine(depth &+ 1)
                member.name.write(to: &self)
                _write(literal: ":\t")
                writeIndented(member.value, depth: depth &+ 1)
            }
            startLine(depth)
            endObject()
        }
    }
}
