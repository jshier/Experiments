package import Bytes

public extension JSONValue {
    /// What a reader makes of a string that isn't UTF-8.
    enum InvalidText: Sendable {
        /// The text is refused.
        case rejected
        /// U+FFFD takes the place of what can't be read.
        case repaired
    }

    /// Reads a text's value.
    ///
    /// RFC 8259's grammar and no more: no comments, no trailing commas, no leading zeros, no control characters in strings, surrogates only in pairs. A
    /// name that comes twice is kept twice.
    ///
    /// To look at a few values of a large text, or at one after another, ``JSONReader`` makes none that aren't asked for.
    ///
    /// - Parameters:
    ///   - text: The JSON text.
    ///   - maximumDepth: How many arrays and objects may be inside each other, at most 1000.
    ///   - maximumValueCount: How many values the text may have: each array and object is one, and so is everything in them. A value takes 24 bytes and
    ///     more, one or two of text, so a limit is for text from strangers.
    ///   - invalidText: What becomes of strings that aren't UTF-8.
    /// - Throws: A ``JSONReadingError/Reason/text(_:)`` and its place: ``Bytes/BytesError/insufficientData`` if the text ends early, ``Bytes/BytesError/invalidValue`` for what isn't
    ///   JSON, ``Bytes/BytesError/limitExceeded`` past `maximumDepth` or `maximumValueCount`, and ``Bytes/BytesError/trailingData`` for bytes after the value.
    init(json text: RawSpan, maximumDepth: Int = 128, maximumValueCount: Int = .max, invalidText: InvalidText = .rejected) throws(JSONReadingError) {
        // (Deeper ones couldn't be freed on every thread's stack.)
        let maximumDepth = min(maximumDepth, 1000)
        if let value = JSONValue(visiting: text, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText) {
            self = value
        } else {
            // Something's wrong with the text, or it's a number or a string by itself. What's wrong first, and so which error it is, only a reader that goes byte by byte
            // knows.
            self = try JSONValue(scanning: text, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        }
    }

    /// Reads the value of a text in an array.
    init(json text: [UInt8], maximumDepth: Int = 128, maximumValueCount: Int = .max, invalidText: InvalidText = .rejected) throws(JSONReadingError) {
        try self.init(json: text.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
    }
}

package extension JSONValue {
    /// Reads an array or an object in one pass (`JSONScanner`); `nil` for any other text, right or wrong, and past a limit.
    init?(visiting text: RawSpan, maximumDepth: Int, maximumValueCount: Int, invalidText: InvalidText) {
        if case .repaired = invalidText, UTF8Span(validating: text) == nil {
            // A repaired copy, all at once. Every string comes out as it would by itself: the quotes and backslashes around what's wrong are ASCII, which ends it.
            var repaired = String(decoding: text, as: UTF8.self)
            repaired.makeContiguousUTF8()
            self.init(visiting: repaired.utf8Span.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: .rejected)
            return
        }
        var state = JSONScanner.State()
        // Unsafe: a pointer to a local. Safe: the scanner is gone before it.
        let value = withUnsafeMutablePointer(to: &state) { state -> JSONValue? in
            guard var scanner = unsafe JSONScanner(reading: text, maximumDepth: maximumDepth, state: state) else { return nil }
            // A value has a byte at least, and another between it and the next. If there can be more than are allowed they're counted first: none is made that's too many.
            if maximumValueCount <= text.byteCount / 2 {
                var counter = JSONValueCounter(), copy = scanner
                guard copy.visitValue(&counter), counter.count <= maximumValueCount else { return nil }
            }
            guard let value = scanner.read(JSONValue.self), scanner.isAtEnd else { return nil }
            return value
        }
        guard let value else { return nil }
        self = value
    }
}

// (Public for the benchmarks.)
public extension JSONValue {
    /// Reads a value byte by byte (`JSONScalarReader`), and throws the first thing that's wrong with its place.
    ///
    /// - Parameter keepsValues: Whether what's in an array or object is wanted, and not only whether it's right.
    init(scanning text: RawSpan, maximumDepth: Int, maximumValueCount: Int = .max, invalidText: InvalidText = .rejected, keepsValues: Bool = true) throws(JSONReadingError) {
        var reader = JSONScalarReader(text: text, maximumValueCount: maximumValueCount, invalidText: invalidText, keepsValues: keepsValues)
        do throws(BytesError) {
            self = try reader.value(depth: maximumDepth)
            reader.skipBlanks()
            guard reader.offset == text.byteCount else { throw .trailingData }
        } catch {
            // (A string is only checked once its end is found, and so something in it, or that it has no end, can be found before.)
            if case .rejected = invalidText, let offset = Self.brokenCharacter(in: text.extracting(first: reader.offset), isWhole: reader.offset < text.byteCount) {
                throw JSONReadingError(reason: .text(.invalidValue), offset: offset, path: reader.path)
            }
            throw JSONReadingError(reason: .text(error), offset: reader.offset, path: reader.path)
        }
    }
}

package extension JSONValue {
    /// Where the first character is that isn't UTF-8. One that's cut short by the end of the text could go on (`isWhole`: the text does).
    private static func brokenCharacter(in text: RawSpan, isWhole: Bool) -> Int? {
        let bytes = [UInt8](copying: text)
        do throws(UTF8.ValidationError) {
            _ = try UTF8Span(validating: bytes.span)
            return nil
        } catch {
            return !isWhole && error.kind == .truncatedScalar && error.byteOffsets.upperBound == bytes.count ? nil : error.byteOffsets.lowerBound
        }
    }

    /// Throws the first thing that's wrong with a text, if anything is, for what says no place.
    static func check(_ text: RawSpan, maximumDepth: Int) throws(BytesError) {
        do throws(JSONReadingError) {
            _ = try JSONValue(scanning: text, maximumDepth: maximumDepth, keepsValues: false)
        } catch {
            guard case let .text(reason) = error.reason else { throw .invalidValue }
            throw reason
        }
    }
}
