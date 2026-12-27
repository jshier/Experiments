public import Bytes

/// Reads JSON values that come one after the other from bytes that come in pieces: JSON Lines, or the elements of one array, however long it is.
///
/// ```swift
/// var stream = JSONStream(.lines)
/// for try await piece in download {
///     try stream.append(piece.span.bytes)
///     while let post = try stream.next() { … }
/// }
/// stream.finish()
/// while let post = try stream.next() { … }
/// ```
///
/// Pieces may end anywhere, also inside a character. What's kept is what `next()` hasn't returned yet, so for one that's called until it returns `nil`, the start of one value;
/// the memory for that and for its index is used again for the next.
///
/// Each value is checked as ``JSONReader`` checks a text, before it's returned.
@safe public struct JSONStream: ~Copyable {
    /// How the values are written one after the other.
    public enum Layout: Sendable {
        /// Each on a line of its own (JSON Lines, NDJSON). Blank lines are passed over, and the last one may end without a line feed.
        case lines
        /// As the elements of an array, which is all of the text.
        case elements
    }

    private enum State {
        /// Before the array's opening bracket.
        case start
        /// At the first element, or the closing bracket.
        case first
        /// At a line, or an element after a comma.
        case value
        /// After the closing bracket.
        case end
        /// After an error that nothing can be read after.
        case failed
    }

    public let layout: Layout

    /// The longest that a value may be, with the blanks around it: what limits the memory that a text can make this use.
    public let maximumValueByteCount: Int

    private var reader: JSONReader
    private var buffer: [UInt8] = []

    /// Where the next value starts in `buffer`, and how far its end has been looked for.
    private var position = 0
    private var scan = ElementScan(offset: 0)
    private var state: State
    private var isFinished = false

    /// - Precondition: `maximumDepth` is 0 through ``JSONReader/greatestDepth``, and `maximumValueByteCount` is 1 through 2^31 - 1.
    public init(_ layout: Layout, maximumDepth: Int = 128, maximumValueByteCount: Int = 64 << 20) {
        precondition(maximumValueByteCount > 0 && maximumValueByteCount <= JSONIndexer.maximumByteCount, "A length that JSONReader can't check")
        self.layout = layout
        self.maximumValueByteCount = maximumValueByteCount
        reader = JSONReader(maximumDepth: maximumDepth)
        state = layout == .lines ? .value : .start
    }

    /// Adds the text's next bytes, which are copied. After an error that ended the stream they're ignored.
    ///
    /// - Precondition: ``finish()`` hasn't been called.
    public mutating func append(_ bytes: RawSpan) {
        precondition(!isFinished, "More of a text that has been finished")
        guard state != .failed else { return }
        // (Not each time: what's left may be long, and the piece short.)
        if position > 0, position >= buffer.count &- position {
            buffer.removeSubrange(..<position)
            scan.offset &-= position
            position = 0
        }
        buffer.append(copying: bytes)
    }

    /// Says that the text ends here.
    public mutating func finish() { isFinished = true }

    /// The next value; `nil` if more bytes are needed for it, or, after ``finish()``, if there are no more.
    ///
    /// The value ends where the stream is used again.
    ///
    /// - Throws: Each error once, so a loop that goes on after them ends.
    ///
    ///   A value that isn't JSON (``Bytes/BytesError/invalidValue``), or is deeper than the reader's limit (``Bytes/BytesError/limitExceeded``), has been passed over: the next call
    ///   goes on with the one after it.
    ///
    ///   After the others there's nothing more, and the next call returns `nil`: ``Bytes/BytesError/limitExceeded`` for a value longer than ``maximumValueByteCount``,
    ///   ``Bytes/BytesError/invalidValue`` for a text that isn't an array, ``Bytes/BytesError/trailingData`` for bytes after the array, and, after ``finish()``,
    ///   ``Bytes/BytesError/insufficientData`` for a text that ends early.
    @_lifetime(&self)
    public mutating func next() throws(BytesError) -> JSONView? {
        guard state != .failed, let place = try layout == .lines ? nextLine() : nextElement() else { return nil }
        // Unsafe: a span that doesn't say it borrows the buffer. Safe: the view that comes of it depends on this stream, whose next change ends it, and only then does the buffer change.
        let text = unsafe _overrideLifetime(buffer.span.bytes.extracting(place.start..<place.end), copying: ())
        do throws(BytesError) {
            return try reader.read(text)
        } catch {
            throw Self.inStream(error, isWhole: place.isWhole)
        }
    }

    /// The next value read as a type, in one pass; `nil` as for ``next()``.
    ///
    /// ```swift
    /// while let post = try stream.next(Post.self) { … }
    /// ```
    ///
    /// - Throws: As ``next()``, with why the type can't be read from a value that is JSON. The offset is one in the value; for what's wrong between the values, 0.
    @export(implementation)
    public mutating func next<Value: JSONReadable>(_: Value.Type) throws(JSONReadingError) -> Value? {
        guard let (place, isWhole) = try _nextPlace() else { return nil }
        do throws(JSONReadingError) {
            return try Value(json: _bytes(at: place), maximumDepth: _maximumDepth)
        } catch {
            throw Self._inStream(error, isWhole: isWhole)
        }
    }

    /// For the function above: where the next value is, and whether it ends there for certain.
    public mutating func _nextPlace() throws(JSONReadingError) -> (place: Range<Int>, isWhole: Bool)? {
        do throws(BytesError) {
            guard state != .failed, let place = try layout == .lines ? nextLine() : nextElement() else { return nil }
            return (place.start..<place.end, place.isWhole)
        } catch { throw JSONReadingError(reason: .text(error), offset: 0) }
    }

    /// For the same: a value's error as the stream's.
    public static func _inStream(_ error: JSONReadingError, isWhole: Bool) -> JSONReadingError {
        guard case let .text(reason) = error.reason else { return error }
        var error = error
        error.reason = .text(inStream(reason, isWhole: isWhole))
        return error
    }

    private static func inStream(_ error: BytesError, isWhole: Bool) -> BytesError {
        // (Cut short, but by what comes after it. And two values where one belongs aren't bytes after the text.)
        error == .trailingData || isWhole && error == .insufficientData ? .invalidValue : error
    }

    @_lifetime(borrow self)
    public func _bytes(at place: Range<Int>) -> RawSpan { buffer.span.bytes.extracting(place) }

    public var _maximumDepth: Int { reader.maximumDepth }

    /// Where a value is in `buffer`, and whether it ends there for certain, and not only because the text does.
    private struct Place {
        var start: Int, end: Int, isWhole = true
    }

    /// The error that ends the stream.
    private mutating func ending(_ error: BytesError) -> BytesError {
        (state, buffer, position) = (.failed, [], 0)
        return error
    }

    private mutating func nextLine() throws(BytesError) -> Place? {
        while position < buffer.count {
            let lineFeed = buffer.span.bytes.firstByteOffset(where: { $0.matching(UInt8(ascii: "\n")) }, from: scan.offset)
            guard let end = lineFeed ?? (isFinished ? buffer.count : nil) else {
                scan.offset = buffer.count
                guard buffer.count &- position <= maximumValueByteCount else { throw ending(.limitExceeded) }
                return nil
            }
            guard end &- position <= maximumValueByteCount else { throw ending(.limitExceeded) }
            let start = position
            position = min(end &+ 1, buffer.count)
            scan.offset = position
            if isBlank(from: start, to: end) { continue }
            return Place(start: start, end: end, isWhole: lineFeed != nil)
        }
        return nil
    }

    private mutating func nextElement() throws(BytesError) -> Place? {
        if state == .start {
            while position < buffer.count, buffer[position].isJSONBlank { position &+= 1 }
            guard position < buffer.count else {
                if isFinished { throw ending(.insufficientData) }
                return nil
            }
            guard buffer[position] == UInt8(ascii: "[") else { throw ending(.invalidValue) }
            position &+= 1
            (state, scan) = (.first, ElementScan(offset: position))
        }
        if state == .end {
            guard isBlank(from: position, to: buffer.count) else { throw ending(.trailingData) }
            position = buffer.count
            return nil
        }
        var next = scan.end(in: buffer.span.bytes)
        while let brace = next, buffer[brace] == UInt8(ascii: "}") {
            // It belongs to nothing, so the element isn't JSON: the reader says so, once the end of it is found.
            scan = ElementScan(offset: brace &+ 1)
            next = scan.end(in: buffer.span.bytes)
        }
        guard let end = next else {
            guard buffer.count &- position <= maximumValueByteCount else { throw ending(.limitExceeded) }
            if isFinished { throw ending(.insufficientData) }
            return nil
        }
        let start = position, last = buffer[end], isFirst = state == .first
        guard end &- start <= maximumValueByteCount else { throw ending(.limitExceeded) }
        position = end &+ 1
        (state, scan) = (last == UInt8(ascii: "]") ? .end : .value, ElementScan(offset: position))
        if isBlank(from: start, to: end) {
            guard isFirst, state == .end else { throw .invalidValue }
            return try nextElement()
        }
        return Place(start: start, end: end)
    }

    private func isBlank(from start: Int, to end: Int) -> Bool {
        var index = start
        while index < end, buffer[index].isJSONBlank { index &+= 1 }
        return index == end
    }
}

/// Looks for the end of an array's element: a comma or a bracket that's in none of its strings, arrays, and objects. (That it is one value, the reader finds out.)
struct ElementScan {
    /// How far it has looked.
    var offset: Int
    /// How many arrays and objects are open there, the array itself not counted.
    private var depth = 0
    /// All ones in a string.
    private(set) var isInString: UInt64 = 0
    /// 1 if the byte there is escaped.
    private var isEscaped: UInt64 = 0

    init(offset: Int) { self.offset = offset }

    init(offset: Int, depth: Int, isInString: Bool, isEscaped: Bool) {
        self.offset = offset
        self.depth = depth
        self.isInString = isInString ? ~0 : 0
        self.isEscaped = isEscaped ? 1 : 0
    }

    /// The brackets of the next 64 bytes, or of those that are left, and which bytes are in strings; goes past them.
    @inline(__always)
    mutating func marks(in text: RawSpan) -> (openings: UInt64, closings: UInt64, strings: UInt64) {
        defer { offset = min(offset &+ 64, text.byteCount) }
        // (After the text, zeros, which are nothing.)
        return marks(in: text.byteBlock(at: offset, padding: 0))
    }

    /// The offset of the comma or bracket; `nil` if it isn't in the text yet.
    @inline(__always)
    mutating func end(in text: RawSpan) -> Int? {
        while text.byteCount &- offset >= 64 {
            if let place = end(in: text.byteBlock(at: offset)) { return offset &+ place }
            offset &+= 64
        }
        guard offset < text.byteCount else { return nil }
        // More bytes may come: it's looked at again then.
        var last = self
        return last.end(in: text.byteBlock(at: offset, padding: 0)).map { offset &+ $0 }
    }

    @inline(__always)
    private mutating func marks(in block: ByteBlock) -> (openings: UInt64, closings: UInt64, strings: UInt64) {
        let backslashes = block.mask { $0.matching(UInt8(ascii: "\\")) }
        var escaped: UInt64 = 0
        if backslashes | isEscaped != 0 {
            // (As in `JSONIndexer`.)
            let odd: UInt64 = 0xAAAA_AAAA_AAAA_AAAA, candidates = backslashes & ~isEscaped, codes = ((candidates &<< 1 | odd) &- candidates) ^ odd
            escaped = codes ^ (backslashes | isEscaped)
            isEscaped = (codes & backslashes) &>> 63
        }
        let quotes = block.mask { $0.matching(UInt8(ascii: "\"")) } & ~escaped, strings = quotes.prefixXOR ^ isInString
        isInString = UInt64(bitPattern: Int64(bitPattern: strings) &>> 63)
        // (`[` and `{`, `]` and `}` are 0x20 apart.)
        let openings = block.mask { ByteMatches(($0.vector | SIMD16(repeating: 0x20)) .== SIMD16(repeating: UInt8(ascii: "{"))) }
        let closings = block.mask { ByteMatches(($0.vector | SIMD16(repeating: 0x20)) .== SIMD16(repeating: UInt8(ascii: "}"))) }
        return (openings, closings, strings)
    }

    @inline(__always)
    private mutating func end(in block: ByteBlock) -> Int? {
        let (allOpenings, allClosings, strings) = marks(in: block), openings = allOpenings & ~strings, closings = allClosings & ~strings
        // Too deep to come out of it here.
        if depth > closings.nonzeroBitCount {
            depth &+= openings.nonzeroBitCount &- closings.nonzeroBitCount
            return nil
        }
        var marks = openings | closings | block.mask { $0.matching(UInt8(ascii: ",")) } & ~strings
        while marks != 0 {
            let mark = marks & (0 &- marks)
            if openings & mark != 0 {
                depth &+= 1
            } else if depth == 0 {
                return mark.trailingZeroBitCount
            } else if closings & mark != 0 {
                depth &-= 1
            }
            marks ^= mark
        }
        return nil
    }
}
