public import Bytes

/// A type that reads itself from JSON, in one pass over the text and without anything in between.
///
/// `@JSONRecord` (`BytesJSONMacros`) writes the conformance for a struct or an enum. By hand, it's made of other types' and the scanner's own:
///
/// ```swift
/// struct Point: JSONReadable {
///     var x, y: Double
///
///     /// From `[1.5, 2]`.
///     static func read(from scanner: inout JSONScanner) -> Point? {
///         guard scanner.beginArray(), let x = Double.read(from: &scanner), scanner.nextElement(),
///               let y = Double.read(from: &scanner), !scanner.nextElement() else { return scanner.refuse("a point has two numbers") }
///         return Point(x: x, y: y)
///     }
/// }
///
/// let points = try [Point](json: bytes)
/// ```
///
/// There's one rule for all types. Of two members with one name the first counts. Integers may be written as `1.0` or `1e3`, and numbers have to fit. Only an optional is `null`, and an
/// optional member may be missing.
public protocol JSONReadable {
    /// Reads one value, and leaves the scanner after it.
    ///
    /// - Returns: `nil` if there's something else, which the scanner knows the reason of: whatever returned `nil` first told it. (Not thrown: that costs in every value that's right.)
    static func read(from scanner: inout JSONScanner) -> Self?

    /// The value of a member that isn't there; `nil`, as for most types, if it has to be.
    static var valueIfMissing: Self? { get }
}

public extension JSONReadable {
    @export(implementation) @inline(always)
    static var valueIfMissing: Self? { nil }

    /// Reads a text's value.
    ///
    /// All of the text is checked, what the type has no use for too.
    ///
    /// - Parameters:
    ///   - text: The JSON text: one value, and nothing after it but blanks.
    ///   - maximumDepth: How many arrays and objects may be inside each other, at most 1000. Types that contain themselves take some of the thread's stack for each: more than about 400 need one
    ///     that's larger than the 512 KB that threads other than the first have.
    @export(implementation)
    init(json text: RawSpan, maximumDepth: Int = 128) throws(JSONReadingError) {
        var state = JSONScanner.State()
        // Unsafe: a pointer to a local. Safe: the scanner is gone before it.
        let value = withUnsafeMutablePointer(to: &state) { state in
            guard var scanner = unsafe JSONScanner(reading: text, maximumDepth: maximumDepth, state: state) else { return Self?.none }
            let value = Self.read(from: &scanner)
            if scanner.isAtEnd { return value }
            if value != nil { scanner.noteEnd() }
            return nil
        }
        // (A failure that was noted all the same is one of a copy that a type tried something else with.)
        if let value {
            self = value
            return
        }
        // Something's wrong, or it's a number, a string, or a word by itself.
        if state.failure == nil, maximumDepth >= 0, let copy = JSONScanner.bracketed(text) {
            let value = withUnsafeMutablePointer(to: &state) { state in
                guard var scanner = unsafe JSONScanner(reading: copy.span.bytes, maximumDepth: 1, state: state), scanner.beginArray() else { return Self?.none }
                let value = Self.read(from: &scanner)
                return !scanner.nextElement() && scanner.isAtEnd ? value : nil
            }
            if let value {
                self = value
                return
            }
            // (Without the bracket before it.)
            state.failure?.offset -= 1
        }
        throw JSONScanner.error(in: text, maximumDepth: maximumDepth, state.failure)
    }

    /// Reads the value of a text in an array.
    @export(implementation)
    init(json text: [UInt8], maximumDepth: Int = 128) throws(JSONReadingError) { try self.init(json: text.span.bytes, maximumDepth: maximumDepth) }
}

// MARK: - Starting and failing

extension JSONScanner {
    /// A scanner at the text's first byte that isn't a blank; `nil` if the text isn't UTF-8 or doesn't end with a closing bracket.
    @unsafe @usableFromInline @_lifetime(copy text)
    init?(reading text: RawSpan, maximumDepth: Int, state: UnsafeMutablePointer<State>) {
        var count = text.byteCount
        while count > 0, text.byte(at: count &- 1).isBlank { count &-= 1 }
        guard count > 0, text.byte(at: count &- 1) | 0x20 == UInt8(ascii: "}"), let characters = UTF8Span(validating: text) else { return nil }
        unsafe self.init(readingUTF8: text, isASCII: characters.isKnownASCII, depth: max(0, min(maximumDepth, 1000)), state: state)
    }

    /// The same for a text that's known to be UTF-8.
    @unsafe @export(implementation) @inline(always) @_lifetime(copy text)
    init?(readingUTF8 text: RawSpan, isASCII: Bool, depth: Int, state: UnsafeMutablePointer<State>) {
        var count = text.byteCount
        while count > 0, text.byte(at: count &- 1).isBlank { count &-= 1 }
        guard count > 0, text.byte(at: count &- 1) | 0x20 == UInt8(ascii: "}") else { return nil }
        unsafe state.pointee.isASCII = isASCII
        unsafe state.pointee.remainingDepth = depth
        unsafe state.pointee.deepAt = depth &- 32
        unsafe self.init(text.extracting(first: count), state: state)
        position = afterBlanks(0)
    }

    /// Whether nothing went wrong, and nothing's left.
    @usableFromInline var isAtEnd: Bool { position == text.byteCount }

    /// A text that isn't an array or object as the one element of an array.
    @usableFromInline static func bracketed(_ text: RawSpan) -> [UInt8]? {
        var first = 0
        while first < text.byteCount, text.byte(at: first).isBlank { first &+= 1 }
        guard first < text.byteCount, text.byte(at: first) | 0x20 != UInt8(ascii: "{") else { return nil }
        var copy: [UInt8] = []
        copy.reserveCapacity(text.byteCount &+ 2)
        copy.append(UInt8(ascii: "["))
        copy.append(copying: text)
        copy.append(UInt8(ascii: "]"))
        return copy
    }

    /// The error of a text that couldn't be read: what a type found first, or if that's only that it isn't JSON or is too deep, which rule it breaks, and where.
    @usableFromInline @inline(never)
    static func error(in text: RawSpan, maximumDepth: Int, _ failure: JSONReadingError?) -> JSONReadingError {
        var error = failure ?? JSONReadingError(reason: .text(.invalidValue), offset: 0)
        error.path.reverse()
        guard error.reason == .text(.invalidValue) || error.reason == .text(.limitExceeded) else { return error }
        do throws(JSONReadingError) {
            _ = try JSONValue(scanning: text, maximumDepth: max(0, min(maximumDepth, 1000)), keepsValues: false)
            return error
        } catch let first {
            return first
        }
    }

    /// Notes that something comes after the text's value.
    @usableFromInline @inline(never)
    func noteEnd() {
        // (In place of what a copy has noted. That it's `.trailingData`, or that what comes is no JSON either, is found out afterwards.)
        if position >= 0 { note(.text(.invalidValue), at: position) }
    }

    /// Notes why reading stops, before the position says that it has. The first reason stays; but one that's there while this scanner can still go on is a copy's, which was tried and dropped.
    @usableFromInline @inline(never)
    func note(_ reason: JSONReadingError.Reason, at offset: Int) {
        // Unsafe, here and below: the pointer to what the copies share. Safe: it stays as long as the scanner (its initializer's precondition), and nobody else looks at it meanwhile.
        if unsafe position >= 0 || state.pointee.failure == nil { unsafe state.pointee.failure = JSONReadingError(reason: reason, offset: offset) }
    }

    /// Notes that what's at `offset` isn't a value of a type: another one, or no JSON at all.
    @usableFromInline @inline(never)
    func noteMismatch(_ expected: StaticString, at offset: Int) {
        let place = max(0, min(offset, byteCount)), byte = place < byteCount ? byte(place) : 0
        // (Only by the first byte: the rest of the text is looked at once the type has given up.)
        let isValue = byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "-") || byte.isASCIIDigit || byte | 0x20 == UInt8(ascii: "{") || wordEnd(at: place) >= 0
        note(isValue ? .mismatch(expected: "\(expected)") : .text(.invalidValue), at: place)
    }

    /// Adds the name of the member that couldn't be read.
    @usableFromInline @inline(never)
    func noteName(_ name: String) { unsafe state.pointee.failure?.path.append(.name(name)) }

    @usableFromInline @inline(never)
    func noteName(_ name: StaticString) { noteName("\(name)") }

    @usableFromInline @inline(never)
    func noteMissing(_ name: StaticString, at offset: Int) { note(.missing(name: "\(name)"), at: offset) }

    @usableFromInline @inline(never)
    func noteUnknown(_ name: JSONToken) { note(.unknown(name: string(name)), at: name.start) }

    @usableFromInline @inline(never)
    func noteCase(_ token: JSONToken, of type: StaticString) {
        if position >= 0 { note(.refused("no \(type) is \"\(string(token))\""), at: token.start &- 1) }
    }

    @usableFromInline @inline(never)
    func noteText() { note(.text(.invalidValue), at: position) }

    /// Adds the index of the element that couldn't be read.
    @usableFromInline @inline(never)
    func noteIndex(_ index: Int) { unsafe state.pointee.failure?.path.append(.index(index)) }

    /// Fails: there's no value of the type at the position.
    @export(implementation) @inline(always)
    mutating func mismatch<Value>(_ expected: StaticString) -> Value? {
        noteMismatch(expected, at: position)
        position = -1
        return nil
    }

    /// Fails: it isn't JSON.
    @export(implementation) @inline(always)
    mutating func failText() {
        if position >= 0 { noteText() }
        position = -1
    }

    /// Fails: it's too deep.
    @export(implementation) @inline(always)
    mutating func failDepth() {
        note(.text(.limitExceeded), at: position)
        position = -1
    }

    /// Refuses a value that is JSON, but not what the type wants, for a reason of its own.
    ///
    /// - Returns: `nil`, for ``JSONReadable/read(from:)`` to return.
    @export(implementation)
    public mutating func refuse<Value>(_ reason: String) -> Value? {
        note(.refused(reason), at: max(position, 0))
        position = -1
        return nil
    }
}

// MARK: - Arrays and objects

public extension JSONScanner {
    /// Goes into an array.
    ///
    /// - Returns: Whether there's an element; `false` as well if it isn't an array, which ``hasFailed`` tells.
    @export(implementation) @inline(always)
    mutating func beginArray() -> Bool { begin(UInt8(ascii: "["), "array") }

    /// Goes to the array's next element.
    ///
    /// - Returns: `false` if there's none, and then the scanner is after the array; `false` as well if something's wrong.
    @export(implementation) @inline(always)
    mutating func nextElement() -> Bool { advance(UInt8(ascii: "]")) }

    /// Goes into an object, to its first member's name.
    ///
    /// - Returns: Whether there's a member; `false` as well if it isn't an object, which ``hasFailed`` tells.
    @export(implementation) @inline(always)
    mutating func beginObject() -> Bool { begin(UInt8(ascii: "{"), "object") }

    /// Goes to the object's next member.
    ///
    /// - Returns: `false` if there's none, and then the scanner is after the object; `false` as well if something's wrong.
    @export(implementation) @inline(always)
    mutating func nextMember() -> Bool { advance(UInt8(ascii: "}")) }

    /// Reads a value: the type's own `read(from:)`, and nothing more.
    ///
    /// Better than calling that where more is read afterwards. A scanner whose address is given to a function that isn't inlined stays in memory for as long as its function runs; this gives away a
    /// copy's, so that this one's parts can stay in registers.
    @export(implementation) @inline(always)
    mutating func read<Value: JSONReadable>(_: Value.Type = Value.self) -> Value? {
        var copy = self
        let value = Value.read(from: &copy)
        position = copy.position
        return value
    }

    /// Reads a value if it's one of this type, and otherwise stays where it is, for another to be tried.
    ///
    /// ```swift
    /// static func read(from scanner: inout JSONScanner) -> Identifier? {
    ///     if let number = scanner.readIfPossible(Int.self) { return .number(number) }
    ///     return scanner.read(String.self).map(Identifier.text)
    /// }
    /// ```
    ///
    /// (Not the same as reading from a copy of the scanner: what's left of the depth is shared by all copies, and one that's dropped in the middle of a value keeps what it has used.)
    @export(implementation)
    mutating func readIfPossible<Value: JSONReadable>(_: Value.Type = Value.self) -> Value? {
        let start = self, depth = remainingDepth
        if let value = read(Value.self) { return value }
        if start.position >= 0 {
            self = start
            remainingDepth = depth
        }
        return nil
    }

    /// Looks at what comes next, and stays where it is: at a member that tells which type to read, for example.
    ///
    /// - Parameter body: Is given a scanner that's only for looking; it may stop anywhere.
    @export(implementation)
    func lookAhead<Result>(_ body: (inout JSONScanner) -> Result) -> Result {
        let depth = remainingDepth
        var copy = self
        let result = body(&copy)
        remainingDepth = depth
        return result
    }

    /// Goes past a value of any kind, which is checked.
    ///
    /// - Returns: Whether it was one.
    @export(implementation) @inline(always)
    mutating func skipValue() -> Bool {
        let first = next, end: Int
        if first == UInt8(ascii: "\"") {
            let quote = string(at: position).end
            end = quote < 0 ? -1 : quote &+ 1
        } else if first == 0 {
            end = -1
        } else if first < UInt8(ascii: ":") {
            end = number(at: position).end
        } else if first | 0x20 == UInt8(ascii: "{") {
            end = containerEnd(at: position)
        } else {
            end = wordEnd(at: position)
        }
        guard end >= 0 else {
            if end == Self.isTooDeep { failDepth() } else { failText() }
            return false
        }
        position = end
        return true
    }
}

extension JSONScanner {
    @export(implementation) @inline(always)
    mutating func begin(_ opening: UInt8, _ expected: StaticString) -> Bool {
        guard next == opening, position &+ 1 < byteCount else {
            let _: Never? = mismatch(expected)
            return false
        }
        guard remainingDepth > 0 else {
            failDepth()
            return false
        }
        let first = afterBlanks(position &+ 1)
        // (`[` 0x5B and `]` 0x5D, `{` 0x7B and `}` 0x7D.)
        guard byte(first) != opening &+ 2 else {
            position = first &+ 1
            return false
        }
        remainingDepth &-= 1
        position = first
        return true
    }

    @export(implementation) @inline(always)
    mutating func advance(_ closing: UInt8) -> Bool {
        var next = next
        if next <= 0x20, next != 0 {
            position = afterBlanks(position)
            next = byte(position)
        }
        if next == UInt8(ascii: ",") {
            position = afterBlanks(position &+ 1)
            return true
        }
        if next == closing {
            position &+= 1
            remainingDepth &+= 1
        } else {
            failText()
        }
        return false
    }
}

// MARK: - Names

/// A member's name, or another string that's one of a few, as it's written.
@frozen public struct JSONToken {
    /// Its first byte, after the quote.
    @export(implementation) let start: Int
    /// How many bytes it has; negative if it has escapes or is near the text's end, so that only the function for those can compare it.
    @export(implementation) let count: Int
    /// The place of its closing quote.
    @export(implementation) let end: Int

    @export(implementation) @inline(always)
    init(start: Int, count: Int, end: Int) {
        self.start = start
        self.count = count
        self.end = end
    }
}

public extension JSONScanner {
    /// Reads a member's name and its colon; the scanner is then at the member's value.
    @export(implementation) @inline(always)
    mutating func memberName() -> JSONToken { memberName(isForeseen: true) }

    /// - Parameter isForeseen: Whether its length is likely that of the names that came at this place before.
    @export(implementation) @inline(always)
    internal mutating func memberName(isForeseen: Bool) -> JSONToken {
        guard next == UInt8(ascii: "\"") else {
            failText()
            return JSONToken(start: 0, count: -1, end: 0)
        }
        let start = position &+ 1, string = string(at: position, isName: isForeseen), value = string.end < 0 ? -1 : afterColon(string.end &+ 1)
        guard value >= 0 else {
            failText()
            return JSONToken(start: 0, count: -1, end: 0)
        }
        position = value
        // (Eight bytes from any place in the name on can then be loaded.)
        return JSONToken(start: start, count: string.saved == 0 && has(8, at: string.end) ? string.end &- start : -1, end: string.end)
    }

    /// For generated code: a string that's one of a few, such as an enum's raw value; goes past it.
    @export(implementation) @inline(always)
    mutating func _string() -> JSONToken {
        guard next == UInt8(ascii: "\"") else {
            let _: Never? = mismatch("string")
            return JSONToken(start: 0, count: -1, end: 0)
        }
        let start = position &+ 1, string = string(at: position)
        guard string.end >= 0 else {
            failText()
            return JSONToken(start: 0, count: -1, end: 0)
        }
        position = string.end &+ 1
        return JSONToken(start: start, count: string.saved == 0 && has(8, at: string.end) ? string.end &- start : -1, end: string.end)
    }

    /// For generated code: notes a raw value that a type doesn't have.
    @export(implementation) @inline(always)
    mutating func _failCase(_ token: JSONToken, of type: StaticString) {
        noteCase(token, of: type)
        position = -1
    }

    /// A member's name as a string.
    @export(implementation)
    func string(_ name: JSONToken) -> String {
        // (The quotes too: a token of another text could begin or end in the middle of a character here.)
        guard name.start > 0, name.start <= name.end, name.end < byteCount, isQuoted(from: name.start, to: name.end) else { return "" }
        return makeString(from: name.start, to: name.end, hasEscapes: name.count < 0)
    }

    @export(implementation) @inline(always)
    internal func isQuoted(from start: Int, to end: Int) -> Bool { byte(start &- 1) == UInt8(ascii: "\"") && byte(end) == UInt8(ascii: "\"") }

    /// For generated code: a number below 2^`bits` for the name or string here, by which each of a few names has one of its own (the macro looks for a `multiplier` for that); -1 if there's none
    /// here, or it's near the text's end.
    ///
    /// The number is what the code jumps by, once, to where the name is compared with the only one it can be; from there on its length is known, and nothing waits for the text's. That costs one jump
    /// that's foreseen wrongly where members come in an order that can't be, and none where it can.
    @export(implementation) @inline(always)
    func _slot(_ multiplier: UInt64, bits: Int) -> Int {
        let start = position &+ 1
        guard next == UInt8(ascii: "\""), has(Self.slotRoom, at: start) else { return -1 }
        return Int(truncatingIfNeeded: (beginning(start) &* multiplier) &>> UInt64(64 &- bits))
    }

    /// The same by the first bytes and how many there are, up to 32: for names that begin alike.
    @export(implementation) @inline(always)
    func _slot(countedBy multiplier: UInt64, bits: Int) -> Int {
        let start = position &+ 1
        guard next == UInt8(ascii: "\""), has(Self.slotRoom, at: start) else { return -1 }
        let quote = SIMD16(repeating: UInt8(ascii: "\"")), first = (lanes(start) .== quote).firstLane, second = (lanes(start &+ 16) .== quote).firstLane
        let count = first < 16 ? first : 16 &+ second
        return Int(truncatingIfNeeded: ((beginning(start) ^ UInt64(truncatingIfNeeded: count) &<< 32) &* multiplier) &>> UInt64(64 &- bits))
    }

    /// How many bytes there are after a quote for `_slot` to give a number.
    @export(implementation)
    internal static var slotRoom: Int { @inline(always) get { 33 } }

    /// The eight bytes at `start`, those after the first quote 0.
    @export(implementation) @inline(always)
    internal func beginning(_ start: Int) -> UInt64 {
        let word = word(start), others = word ^ 0x2222_2222_2222_2222, quotes = (others &- 0x0101_0101_0101_0101) & ~others & 0x8080_8080_8080_8080
        return word & (quotes ^ (quotes &- 1))
    }

    /// For generated code: whether the name here is `name`, which ends with the closing quote and has no escapes; if so, goes on to the member's value.
    @export(implementation) @inline(always)
    mutating func _takeName(_ name: StaticString) -> Bool {
        let start = position &+ 1
        // (A quote isn't the text's last byte, but a caller could be wrong about its name.)
        guard matches(name, at: start), has(name.utf8CodeUnitCount &+ 1, at: start) else { return false }
        position = afterColon(start &+ name.utf8CodeUnitCount)
        if position < 0 { failText() }
        return true
    }

    /// For generated code: whether the string here is `string`, which ends with the closing quote and has no escapes; if so, goes past it.
    @export(implementation) @inline(always)
    mutating func _takeString(_ string: StaticString) -> Bool {
        let start = position &+ 1
        guard matches(string, at: start) else { return false }
        position = start &+ string.utf8CodeUnitCount
        return true
    }

    @export(implementation) @inline(always)
    internal func matches(_ literal: StaticString, at start: Int) -> Bool {
        let count = literal.utf8CodeUnitCount, bytes = unsafe UnsafeRawPointer(literal.utf8Start)
        guard start > 0, has(count, at: start), count > 0 else { return false }
        // Unsafe, all of them: loads of the literal's bytes. Safe: they're within its count. (It's known where this is inlined, and so is which of these is used.)
        if count >= 16 {
            var difference = unsafe lanes(start &+ count &- 16) ^ bytes.loadUnaligned(fromByteOffset: count &- 16, as: SIMD16<UInt8>.self), offset = 0
            while offset &+ 16 < count {
                unsafe difference |= lanes(start &+ offset) ^ bytes.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
                offset &+= 16
            }
            let words = bitCast(difference, to: SIMD2<UInt64>.self)
            return words.x | words.y == 0
        }
        if count >= 8 {
            let first = unsafe bytes.loadUnaligned(as: UInt64.self), last = unsafe bytes.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self)
            return (word(start) ^ first.littleEndian) | (word(start &+ count &- 8) ^ last.littleEndian) == 0
        }
        if count >= 4 {
            let first = unsafe bytes.loadUnaligned(as: UInt32.self), last = unsafe bytes.loadUnaligned(fromByteOffset: count &- 4, as: UInt32.self)
            return unsafe (self.bytes.fourBytes(at: start) ^ first.littleEndian) | (self.bytes.fourBytes(at: start &+ count &- 4) ^ last.littleEndian) == 0
        }
        return unsafe (byte(start) ^ bytes.load(as: UInt8.self)) | (byte(start &+ count &>> 1) ^ bytes.load(fromByteOffset: count &>> 1, as: UInt8.self)) | (byte(start &+ count &- 1) ^ bytes.load(fromByteOffset: count &- 1, as: UInt8.self)) == 0
    }

    /// For generated code: goes past the name and the colon of a member that no `_takeName` took.
    ///
    /// - Parameter names: All names, separated by NULs.
    /// - Returns: Which of them it is, if it has escapes or is near the text's end; negative if none, which is noted if it's `refused`.
    @export(implementation) @inline(always)
    mutating func _otherName(in names: StaticString, isRefused: Bool = false) -> Int {
        let name = memberName(isForeseen: false), isOther = name.count >= 0 && has(Self.slotRoom, at: name.start), index = likely(isOther) ? -1 : _index(of: name, in: names)
        if isRefused, index < 0 { _failUnknown(name) }
        return index
    }

    /// For generated code: which of `names`, separated by NULs, a name is; negative if none.
    @inline(never)
    func _index(of name: JSONToken, in names: StaticString) -> Int {
        guard !hasFailed, name.start > 0, name.start <= name.end, name.end < byteCount else { return -1 }
        return JSONEscapes.withUnescaped(text, from: name.start, to: name.end) { bytes in
            var index = 0, start = 0
            let all = names.bytes
            while start <= all.byteCount {
                var end = start
                while end < all.byteCount, all.byte(at: end) != 0 { end &+= 1 }
                if bytes.bytesEqual(all.extracting(start..<end)) { return index }
                index &+= 1
                start = end &+ 1
            }
            return -1
        }
    }

    /// For generated code: notes that a member couldn't be read.
    @export(implementation) @inline(always)
    mutating func _fail(in name: StaticString) {
        noteName(name)
        position = -1
    }

    /// For generated code: notes that a member of the object at `offset` is missing.
    @export(implementation) @inline(always)
    mutating func _failMissing(_ name: StaticString, at offset: Int) {
        noteMissing(name, at: offset)
        position = -1
    }

    /// For generated code: notes a member that isn't allowed.
    @export(implementation) @inline(always)
    mutating func _failUnknown(_ name: JSONToken) {
        noteUnknown(name)
        position = -1
    }

    /// For generated code: where the scanner is.
    @export(implementation) @inline(always)
    var _offset: Int { position }

    /// For generated code: goes on from where a copy of this scanner is.
    @export(implementation) @inline(always)
    mutating func _resume(at offset: Int) {
        // (No copy can be past the end. A caller could be wrong, and gets a failure.)
        position = offset <= byteCount ? offset : -1
    }
}

// MARK: - Strings

extension JSONScanner {
    /// The string between two places that are its bytes' start and closing quote.
    @export(implementation) @inline(always)
    func makeString(from start: Int, to end: Int, hasEscapes: Bool) -> String {
        if !hasEscapes, let string = text.smallString(at: start, count: end &- start) { return string }
        return makeLongString(from: start, to: end, hasEscapes: hasEscapes)
    }

    @usableFromInline @inline(never)
    func makeLongString(from start: Int, to end: Int, hasEscapes: Bool) -> String {
        guard hasEscapes else { return text.extracting(start..<end).string(isASCII: isASCII) }
        let capacity = end &- start &+ JSONEscapes.slack
        guard capacity <= 1024 else {
            // Unsafe: writes through a pointer. Safe: into the room that `unescape` asks for, and it says how much it wrote.
            return String(unsafeUninitializedCapacity: capacity) { room in
                unsafe JSONEscapes.unescape(text, from: start, to: end, into: UnsafeMutableRawPointer(room.baseAddress.unsafelyUnwrapped))
            }
        }
        return withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 16) { room in
            // Unsafe: as above, and a span over what was written. Safe: it has the room, and nothing keeps the span.
            let place = unsafe room.baseAddress.unsafelyUnwrapped, count = unsafe JSONEscapes.unescape(text, from: start, to: end, into: place)
            return unsafe RawSpan(_unsafeStart: UnsafeRawPointer(place), byteCount: count).string(isASCII: false)
        }
    }
}

extension String: JSONReadable {
    @export(implementation) @inline(always)
    public static func read(from scanner: inout JSONScanner) -> String? {
        guard scanner.next == UInt8(ascii: "\"") else { return scanner.mismatch("string") }
        let start = scanner.position &+ 1, string = scanner.string(at: scanner.position)
        guard string.end >= 0 else {
            scanner.failText()
            return nil
        }
        scanner.position = string.end &+ 1
        return scanner.makeString(from: start, to: string.end, hasEscapes: string.saved != 0)
    }
}

// MARK: - Words

extension Bool: JSONReadable {
    @export(implementation) @inline(always)
    public static func read(from scanner: inout JSONScanner) -> Bool? {
        let first = scanner.next
        guard first == UInt8(ascii: "t") || first == UInt8(ascii: "f") else { return scanner.mismatch("boolean") }
        let end = scanner.wordEnd(at: scanner.position)
        guard end >= 0 else {
            scanner.failText()
            return nil
        }
        scanner.position = end
        return first == UInt8(ascii: "t")
    }
}

extension Optional: JSONReadable where Wrapped: JSONReadable {
    @export(implementation) @inline(always)
    public static func read(from scanner: inout JSONScanner) -> Wrapped?? {
        guard scanner.next == UInt8(ascii: "n") else {
            guard let value = scanner.read(Wrapped.self) else { return nil }
            return .some(value)
        }
        let end = scanner.wordEnd(at: scanner.position)
        guard end >= 0 else {
            scanner.failText()
            return nil
        }
        scanner.position = end
        return .some(nil)
    }

    @export(implementation) @inline(always)
    public static var valueIfMissing: Wrapped?? { .some(nil) }
}

// MARK: - Numbers

extension JSONScanner {
    /// The number at the position, and goes past it; one whose end is negative if there's none.
    @export(implementation) @inline(always)
    mutating func readNumber() -> Number {
        let first = next
        // (`:` is after `9`, and what else is below it no number begins with.)
        guard first != 0, first < UInt8(ascii: ":"), first != UInt8(ascii: "\"") else {
            let _: Never? = mismatch("number")
            return Number(end: -1)
        }
        let number = number(at: position)
        if number.end < 0 { failText() } else { position = number.end }
        return number
    }

    /// A number's `Double`, if that isn't infinite.
    @usableFromInline @inline(never)
    func double(_ number: Number, from start: Int) -> Double? {
        let magnitude = number.isLong ? JSONNumber.double(in: text, from: start, to: number.end).magnitude
            : number.exponent == 0 ? Double(number.digits) : JSONNumber.scaled(number.digits, exponent: number.exponent)
        guard magnitude.isFinite else {
            note(.outOfRange(type: "Double"), at: start)
            return nil
        }
        return number.isNegative ? -magnitude : magnitude
    }

    /// Notes that a number doesn't fit.
    @usableFromInline @inline(never)
    func noteRange(_ type: any Any.Type, at start: Int) { note(.outOfRange(type: "\(type)"), at: start) }

    /// An integer written with a point, an exponent, or 20 digits and more.
    @usableFromInline @inline(never)
    func integer<Integer: FixedWidthInteger>(_ type: Integer.Type, from start: Int, to end: Int) -> Integer? {
        JSONNumber.integer(type, in: text, from: start, to: end)
    }
}

public extension JSONReadable where Self: FixedWidthInteger {
    @export(implementation) @inline(always)
    static func read(from scanner: inout JSONScanner) -> Self? {
        let start = scanner.position, number = scanner.readNumber()
        guard number.end >= 0 else { return nil }
        if number.isInteger, !number.isLong, number.digits <= UInt64(Int64.max) {
            let value = number.isNegative ? 0 &- Int64(truncatingIfNeeded: number.digits) : Int64(truncatingIfNeeded: number.digits)
            if let value = Self(exactly: value) { return value }
        }
        if let value = scanner.integer(Self.self, from: start, to: number.end) { return value }
        scanner.noteRange(Self.self, at: start)
        scanner.position = -1
        return nil
    }
}

extension Int: JSONReadable {}
extension Int64: JSONReadable {}
extension Int32: JSONReadable {}
extension Int16: JSONReadable {}
extension Int8: JSONReadable {}
extension UInt: JSONReadable {}
extension UInt64: JSONReadable {}
extension UInt32: JSONReadable {}
extension UInt16: JSONReadable {}
extension UInt8: JSONReadable {}
extension Int128: JSONReadable {}
extension UInt128: JSONReadable {}

extension Double: JSONReadable {
    @export(implementation) @inline(always)
    public static func read(from scanner: inout JSONScanner) -> Double? {
        let start = scanner.position, number = scanner.readNumber()
        guard number.end >= 0 else { return nil }
        if !number.isLong {
            // (A call with what it needs in registers.)
            let magnitude = number.exponent == 0 ? Double(number.digits) : JSONNumber.magnitude(of: number.digits, exponent: number.exponent)
            if magnitude < .infinity { return number.isNegative ? -magnitude : magnitude }
        }
        guard let value = scanner.double(number, from: start) else {
            scanner.position = -1
            return nil
        }
        return value
    }
}

extension Float: JSONReadable {
    @export(implementation)
    public static func read(from scanner: inout JSONScanner) -> Float? {
        let start = scanner.position, number = scanner.readNumber()
        guard number.end >= 0 else { return nil }
        let value = JSONNumber.float(in: scanner.text, from: start, to: number.end)
        guard value.isFinite else {
            scanner.noteRange(Float.self, at: start)
            scanner.position = -1
            return nil
        }
        return value
    }
}

// MARK: - Collections

extension Array: JSONReadable where Element: JSONReadable {
    @export(implementation)
    public static func read(from source: inout JSONScanner) -> [Element]? {
        // (A copy, whose parts can be in registers.)
        var scanner = source
        guard scanner.beginArray() else {
            source.position = scanner.position
            return scanner.hasFailed ? nil : []
        }
        // (Arrays inside each other have a stack frame each, and a thread may have a stack of 512 KB: that's enough for 400 of them this way.)
        if unlikely(scanner.isDeep) {
            let elements = readDeep(from: &scanner)
            source.position = scanner.position
            return elements
        }
        // First into memory on the stack: a short array is then allocated once, in its own size.
        let stride = MemoryLayout<Element>.stride, capacity = stride > 0 ? Swift.max(1024 / stride, 1) : 64
        let (array, position) = withUnsafeTemporaryAllocation(of: Element.self, capacity: capacity) { room -> ([Element]?, Int) in
            var scanner = scanner
            // Unsafe, all of this: elements in memory that's initialized one by one. Safe: `count` of them are, below `capacity`; they're moved out once, or destroyed.
            let place = unsafe room.baseAddress.unsafelyUnwrapped
            var count = 0
            repeat {
                if count == capacity { return unsafe readMore(from: scanner, after: place, count: count) }
                guard let element = scanner.read(Element.self) else {
                    scanner.noteIndex(count)
                    unsafe place.deinitialize(count: count)
                    return (nil, -1)
                }
                unsafe (place + count).initialize(to: element)
                count &+= 1
            } while scanner.nextElement()
            guard !scanner.hasFailed else {
                unsafe place.deinitialize(count: count)
                return (nil, -1)
            }
            return ([Element](exactCount: count) { unsafe (place + $0).move() }, scanner.position)
        }
        source.position = position
        return array
    }

    /// The elements of an array that's inside many others: none of them on the stack.
    @export(implementation) @inline(never)
    static func readDeep(from scanner: inout JSONScanner) -> [Element]? {
        var elements: [Element] = []
        repeat {
            guard let element = Element.read(from: &scanner) else {
                scanner.noteIndex(elements.count)
                return nil
            }
            elements.append(element)
        } while scanner.nextElement()
        return scanner.hasFailed ? nil : elements
    }

    /// The rest of an array that has more elements than there's room for on the stack: they're moved from there to an array that grows to twice its size.
    ///
    /// (Apart, so that short ones have no array to look after before they have their own.)
    @unsafe @export(implementation) @inline(never)
    static func readMore(from scanner: borrowing JSONScanner, after place: UnsafeMutablePointer<Element>, count capacity: Int) -> ([Element]?, Int) {
        var scanner = copy scanner, elements: [Element] = [], count = capacity
        repeat {
            if count == capacity {
                unsafe elements.append(moving: place, count: count)
                count = 0
            }
            guard let element = scanner.read(Element.self) else {
                scanner.noteIndex(elements.count &+ count)
                unsafe place.deinitialize(count: count)
                return (nil, -1)
            }
            unsafe (place + count).initialize(to: element)
            count &+= 1
        } while scanner.nextElement()
        guard !scanner.hasFailed else {
            unsafe place.deinitialize(count: count)
            return (nil, -1)
        }
        unsafe elements.append(moving: place, count: count)
        return (elements, scanner.position)
    }
}

extension Array {
    /// Appends elements that are moved out of where they are. Memory that's full becomes at least twice as large, and four times what's added.
    @unsafe @export(implementation) @inline(never)
    mutating func append(moving elements: UnsafeMutablePointer<Element>, count: Int) {
        if capacity &- self.count < count { reserveCapacity(Swift.max(capacity &* 2, self.count &+ count, count &* 4)) }
        // (Not `append(contentsOf:)` of a buffer, which copies: a retain for each, and their owner's release.)
        for index in 0..<count { unsafe append((elements + index).move()) }
    }
}

extension Dictionary: JSONReadable where Key == String, Value: JSONReadable {
    @export(implementation)
    public static func read(from source: inout JSONScanner) -> [String: Value]? {
        var scanner = source
        var members: [String: Value] = [:]
        if scanner.beginObject() {
            repeat {
                let name = scanner.memberName()
                guard !scanner.hasFailed else { break }
                let key = scanner.string(name)
                guard members.index(forKey: key) == nil else {
                    // The first of two counts.
                    guard scanner.skipValue() else { break }
                    continue
                }
                guard let value = scanner.read(Value.self) else {
                    scanner.noteName(key)
                    scanner.position = -1
                    break
                }
                members[key] = value
            } while scanner.nextMember()
        }
        source.position = scanner.position
        return scanner.hasFailed ? nil : members
    }
}
