internal import Bytes

/// Takes the parts of a JSON text one after the other, as they're read, for what needs no values: sums, searches, conversions to something else.
///
/// ```swift
/// struct NameCounter: JSONVisitor {
///     var count = 0
///     mutating func visitName(_ name: JSONStringToken, in scanner: borrowing JSONScanner) { count += 1 }
/// }
///
/// var counter = NameCounter()
/// try counter.visit(text)
/// ```
///
/// Everything has an implementation that does nothing, so a visitor only has what it's about. All of the text is checked either way. The parts come before what's after them has been looked at:
/// when the text turns out to be wrong, its beginning has been visited.
public protocol JSONVisitor: ~Copyable {
    mutating func visitNull()
    mutating func visit(_ value: Bool)
    /// A number, which the scanner converts: ``JSONScanner/double(_:)``, ``JSONScanner/integer(_:)``.
    mutating func visit(_ number: JSONNumberToken, in scanner: borrowing JSONScanner)
    /// A string, of which the scanner makes one: ``JSONScanner/string(_:)-(JSONStringToken)``.
    mutating func visit(_ string: JSONStringToken, in scanner: borrowing JSONScanner)
    /// A member's name; its value comes next.
    mutating func visitName(_ name: JSONStringToken, in scanner: borrowing JSONScanner)
    mutating func beginArray()
    mutating func endArray()
    mutating func beginObject()
    mutating func endObject()
}

public extension JSONVisitor where Self: ~Copyable {
    @export(implementation) @inline(always) mutating func visitNull() {}
    @export(implementation) @inline(always) mutating func visit(_: Bool) {}
    @export(implementation) @inline(always) mutating func visit(_: JSONNumberToken, in _: borrowing JSONScanner) {}
    @export(implementation) @inline(always) mutating func visit(_: JSONStringToken, in _: borrowing JSONScanner) {}
    @export(implementation) @inline(always) mutating func visitName(_: JSONStringToken, in _: borrowing JSONScanner) {}
    @export(implementation) @inline(always) mutating func beginArray() {}
    @export(implementation) @inline(always) mutating func endArray() {}
    @export(implementation) @inline(always) mutating func beginObject() {}
    @export(implementation) @inline(always) mutating func endObject() {}

    /// Visits all of a text.
    ///
    /// - Parameters:
    ///   - text: The JSON text: one value, and nothing after it but blanks.
    ///   - maximumDepth: How many arrays and objects may be inside each other, at most 1000.
    @export(implementation)
    mutating func visit(_ text: RawSpan, maximumDepth: Int = 128) throws(JSONReadingError) {
        var state = JSONScanner.State()
        // Unsafe: a pointer to a local. Safe: the scanner is gone before it.
        let isWhole = withUnsafeMutablePointer(to: &state) { state in
            guard var scanner = unsafe JSONScanner(reading: text, maximumDepth: maximumDepth, state: state), scanner.visitValue(&self) else { return false }
            if !scanner.isAtEnd { scanner.noteEnd() }
            return scanner.isAtEnd
        }
        if isWhole { return }
        // Something's wrong, or it's a number, a string, or a word by itself.
        if state.failure == nil, maximumDepth >= 0, let copy = JSONScanner.bracketed(text) {
            let isWhole = withUnsafeMutablePointer(to: &state) { state in
                guard var scanner = unsafe JSONScanner(reading: copy.span.bytes, maximumDepth: 1, state: state), scanner.beginArray(), scanner.visitValue(&self) else { return false }
                return !scanner.nextElement() && scanner.isAtEnd
            }
            if isWhole { return }
            state.failure?.offset -= 1
        }
        throw JSONScanner.error(in: text, maximumDepth: maximumDepth, state.failure)
    }
}

/// A string in a text: where its bytes are.
@frozen public struct JSONStringToken {
    /// Its first byte, after the quote.
    @export(implementation) let start: Int
    /// The place of its closing quote.
    @export(implementation) let end: Int
    /// How many fewer bytes it has without its escapes.
    @export(implementation) let saved: Int

    @export(implementation) @inline(always)
    init(start: Int, end: Int, saved: Int) {
        self.start = start
        self.end = end
        self.saved = saved
    }

    /// How many bytes of UTF-8 the string has.
    @export(implementation)
    public var utf8Count: Int { @inline(always) get { end &- start &- saved } }
}

/// A number in a text.
@frozen public struct JSONNumberToken {
    @export(implementation) let number: JSONScanner.Number
    @export(implementation) let start: Int

    @export(implementation) @inline(always)
    init(_ number: JSONScanner.Number, start: Int) {
        self.number = number
        self.start = start
    }

    /// Whether it's written without a fraction and an exponent.
    @export(implementation)
    public var isInteger: Bool { @inline(always) get { number.isInteger } }
}

public extension JSONScanner {
    /// A string that a visitor has been given. (An empty one, or another, if it wasn't by this scanner.)
    @export(implementation) @inline(always)
    func string(_ token: JSONStringToken) -> String {
        guard token.start > 0, token.start <= token.end, token.end < byteCount, isQuoted(from: token.start, to: token.end) else { return "" }
        return makeString(from: token.start, to: token.end, hasEscapes: token.saved != 0)
    }

    /// A number that a visitor has been given; infinite if a `Double` can't hold it.
    @export(implementation) @inline(always)
    func double(_ token: JSONNumberToken) -> Double {
        let number = token.number
        let magnitude = number.isLong ? longMagnitude(token) : JSONNumber.magnitude(of: number.digits, exponent: number.exponent)
        return number.isNegative ? -magnitude : magnitude
    }

    /// The same as an integer; `nil` if it isn't written as one, or `Int64` can't hold it.
    @export(implementation) @inline(always)
    func integer(_ token: JSONNumberToken) -> Int64? {
        let number = token.number
        guard number.isInteger else { return nil }
        guard !number.isLong, number.digits <= UInt64(Int64.max) else { return integer(Int64.self, from: token.start, to: min(number.end, byteCount)) }
        return number.isNegative ? 0 &- Int64(truncatingIfNeeded: number.digits) : Int64(truncatingIfNeeded: number.digits)
    }

    @usableFromInline @inline(never)
    internal func longMagnitude(_ token: JSONNumberToken) -> Double {
        guard token.start >= 0, token.start <= token.number.end, token.number.end <= byteCount else { return 0 }
        return JSONNumber.double(in: text, from: token.start, to: token.number.end).magnitude
    }

    /// Goes past a value, and gives a visitor its parts.
    ///
    /// - Returns: Whether it was one.
    @export(implementation) @inline(always)
    mutating func visitValue(_ visitor: inout some JSONVisitor & ~Copyable) -> Bool {
        let end = next == 0 ? -1 : visit(at: position, &visitor)
        guard end >= 0 else {
            if end == Self.isTooDeep { failDepth() } else { failText() }
            return false
        }
        position = end
        return true
    }
}

extension JSONScanner {
    /// Goes past a value and all that's in it, checked: the whole grammar in one loop, whose state stays in registers.
    ///
    /// - Returns: The place after it; negative if something's wrong.
    /// - Precondition: `start` is in the text.
    @export(implementation) @inline(always)
    func visit(at start: Int, _ visitor: inout some JSONVisitor & ~Copyable) -> Int {
        // A bit for each open one, 1 for an object, the innermost lowest, below a 1 that marks the stack's end.
        var place = start, stack: UInt64 = 1, savedStacks = InlineArray<17, UInt64>(repeating: 0), savedCount = 0, depth = 0
        let maximumDepth = min(remainingDepth, 1000)
        while true {
            // A value.
            let first = byte(place)
            if first == UInt8(ascii: "\"") {
                let string = string(at: place)
                guard string.end >= 0 else { return -1 }
                visitor.visit(JSONStringToken(start: place &+ 1, end: string.end, saved: string.saved), in: self)
                place = string.end &+ 1
            } else if first < UInt8(ascii: ":") {
                let number = number(at: place)
                guard number.end >= 0 else { return -1 }
                visitor.visit(JSONNumberToken(number, start: place), in: self)
                place = number.end
            } else if first | 0x20 == UInt8(ascii: "{") {
                guard depth < maximumDepth else { return JSONScanner.isTooDeep }
                let isObject = first == UInt8(ascii: "{")
                guard place &+ 1 < byteCount else { return -1 }
                if isObject { visitor.beginObject() } else { visitor.beginArray() }
                place = afterBlanks(place &+ 1)
                if byte(place) != first &+ 2 {
                    if stack &>> 63 != 0 {
                        savedStacks[savedCount] = stack
                        savedCount &+= 1
                        stack = 1
                    }
                    stack = stack &<< 1 | (isObject ? 1 : 0)
                    depth &+= 1
                    if isObject {
                        place = visitName(at: place, &visitor)
                        guard place >= 0 else { return -1 }
                    }
                    continue
                }
                if isObject { visitor.endObject() } else { visitor.endArray() }
                place &+= 1
            } else {
                place = wordEnd(at: place)
                guard place >= 0 else { return -1 }
                if first == UInt8(ascii: "n") { visitor.visitNull() } else { visitor.visit(first == UInt8(ascii: "t")) }
            }
            // What's after it.
            while true {
                if depth == 0 { return place }
                guard place < byteCount else { return -1 }
                place = afterBlanks(place)
                let next = byte(place)
                if next == UInt8(ascii: ",") {
                    place = afterBlanks(place &+ 1)
                    if stack & 1 != 0 {
                        place = visitName(at: place, &visitor)
                        guard place >= 0 else { return -1 }
                    }
                    break
                }
                if stack & 1 != 0 {
                    guard next == UInt8(ascii: "}") else { return -1 }
                    visitor.endObject()
                } else {
                    guard next == UInt8(ascii: "]") else { return -1 }
                    visitor.endArray()
                }
                place &+= 1
                depth &-= 1
                stack &>>= 1
                if stack == 1, savedCount > 0 {
                    savedCount &-= 1
                    stack = savedStacks[savedCount]
                }
            }
        }
    }

    /// The place of a member's value, from its name's; negative if there's no name or colon.
    @export(implementation) @inline(always)
    func visitName(at start: Int, _ visitor: inout some JSONVisitor & ~Copyable) -> Int {
        guard byte(start) == UInt8(ascii: "\"") else { return -1 }
        let string = string(at: start, isName: true)
        guard string.end >= 0 else { return -1 }
        visitor.visitName(JSONStringToken(start: start &+ 1, end: string.end, saved: string.saved), in: self)
        return afterColon(string.end &+ 1)
    }

    /// What ``visit(at:_:)`` returns past the greatest depth.
    @inlinable static var isTooDeep: Int { -2 }

    /// Goes past an array or object and all that's in it, checked.
    @export(implementation) @inline(always)
    func containerEnd(at start: Int) -> Int {
        // (Empty ones are many. The closing bracket is 2 more than the opening one.)
        if remainingDepth > 0, has(2, at: start), byte(start &+ 1) == byte(start) &+ 2 { return start &+ 2 }
        return fullContainerEnd(at: start)
    }

    @usableFromInline @inline(never)
    func fullContainerEnd(at start: Int) -> Int {
        // 64 bytes at a time: what's in it needn't be known, and is like nothing that could be foreseen.
        if let count = JSONIndexer.containerEnd(text.extracting(start...), maximumDepth: remainingDepth) { return start &+ count }
        // Wrong, or too deep.
        var nothing = JSONNothing()
        return visit(at: start, &nothing)
    }
}

/// Takes nothing.
struct JSONNothing: JSONVisitor {}
