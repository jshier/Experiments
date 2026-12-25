public import Bytes

public extension JSONValue {
    /// What a reader makes of a string that isn't UTF-8.
    enum InvalidText: Sendable {
        /// The text is refused.
        case rejected
        /// U+FFFD takes the place of what can't be read.
        case repaired
    }

    /// Reads one value, and nothing after it but blanks.
    ///
    /// RFC 8259's grammar and no more: no comments, no trailing commas, no leading zeros, no control characters in strings, surrogates only in pairs. A
    /// name that comes twice is kept twice.
    ///
    /// The text is read as simdjson reads it: checked as UTF-8 once, its tokens found 64 bytes at a time, and the values built from those.
    ///
    /// - Parameters:
    ///   - text: The JSON text.
    ///   - maximumDepth: How many arrays and objects may be inside each other.
    ///   - maximumValueCount: How many values the text may have: each array and object is one, and so is everything in them. A value takes 24 bytes and
    ///     more, one or two of text, so a limit is for text from strangers.
    ///   - invalidText: What becomes of strings that aren't UTF-8.
    /// - Throws: ``Bytes/BytesError/insufficientData`` if the text ends early, ``Bytes/BytesError/invalidValue`` for what isn't JSON,
    ///   ``Bytes/BytesError/limitExceeded`` past `maximumDepth` or `maximumValueCount`, and ``Bytes/BytesError/trailingData`` for bytes after the value.
    init(parsing text: RawSpan, maximumDepth: Int = 128, maximumValueCount: Int = .max, invalidText: InvalidText = .rejected) throws(BytesError) {
        do throws(BytesError) {
            self = try JSONValue(indexing: text, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        } catch .limitExceeded {
            throw .limitExceeded
        } catch {
            // Something's wrong with the text. What comes first, and so which error it is, only a reader that goes byte by byte knows.
            self = try JSONValue(scanning: text, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        }
    }
}

package extension JSONValue {
    /// Reads a value from the text's index (`JSONIndexer`).
    ///
    /// - Throws: ``Bytes/BytesError/limitExceeded`` past a limit with nothing wrong before it; any other error says only that the text is wrong somewhere.
    init(indexing text: RawSpan, maximumDepth: Int, maximumValueCount: Int, invalidText: InvalidText) throws(BytesError) {
        // The whole text at once, blanks and all: outside strings only ASCII is JSON.
        let encoding: JSONIndexReader.Encoding
        if let characters = UTF8Span(validating: text) {
            encoding = characters.isKnownASCII ? .ascii : .utf8
        } else if case .repaired = invalidText {
            encoding = .unknown
        } else {
            throw .invalidValue
        }
        // 1 KB: on the stack.
        let result = withUnsafeTemporaryAllocation(of: UInt16.self, capacity: JSONIndexer.capacity) { entries -> Result<JSONValue, BytesError> in
            // Unsafe: a reader over a pointer. Safe: the allocation has the capacity the indexer asks for, outlives the reader, and isn't used otherwise.
            var reader = unsafe JSONIndexReader(text: text, encoding: encoding, maximumValueCount: maximumValueCount, entries: entries.baseAddress!)
            do throws(BytesError) {
                let value = try reader.value(depth: maximumDepth)
                return try reader.isAtEnd() ? .success(value) : .failure(.trailingData)
            } catch {
                return .failure(error)
            }
        }
        self = try result.get()
    }

    /// Reads a value byte by byte (`JSONScalarReader`).
    init(scanning text: RawSpan, maximumDepth: Int, maximumValueCount: Int, invalidText: InvalidText) throws(BytesError) {
        var reader = JSONScalarReader(text: text, maximumValueCount: maximumValueCount, invalidText: invalidText)
        self = try reader.value(depth: maximumDepth)
        reader.skipBlanks()
        guard reader.offset == text.byteCount else { throw .trailingData }
    }
}
