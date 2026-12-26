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
    /// The text is checked 64 bytes at a time, and the values made from where that found them. To look at a few values of a large text, or at one after another,
    /// ``JSONReader`` makes none that aren't asked for.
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
        if let value = JSONValue(indexing: text, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText) {
            self = value
        } else {
            // Something's wrong with the text, or it's a number or a string by itself. What's wrong first, and so which error it is, only a reader that goes byte by byte
            // knows.
            self = try JSONValue(scanning: text, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        }
    }
}

package extension JSONValue {
    /// Reads an array or an object from the text's nodes (`JSONIndexer`); `nil` for any other text, right or wrong, and past a limit.
    init?(indexing text: RawSpan, maximumDepth: Int, maximumValueCount: Int, invalidText: InvalidText) {
        guard text.byteCount <= JSONIndexer.maximumByteCount, maximumDepth > 0, maximumValueCount > 0 else { return nil }
        // The whole text at once, blanks and all: outside strings only ASCII is JSON.
        guard let characters = UTF8Span(validating: text) else {
            guard case .repaired = invalidText else { return nil }
            // A repaired copy, all at once too. Every string comes out as it would by itself: the quotes and backslashes around what's wrong are ASCII, which ends it.
            var repaired = String(decoding: text, as: UTF8.self)
            repaired.makeContiguousUTF8()
            self.init(indexing: repaired.utf8Span.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: .rejected)
            return
        }
        let isASCII = characters.isKnownASCII
        // Each value may have a name.
        let maximumNodeCount = maximumValueCount > Int.max / 2 ? .max : maximumValueCount &* 2, depth = min(maximumDepth, JSONIndexer.maximumDepth)
        let capacity = JSONIndexer.capacity(forByteCount: text.byteCount, maximumDepth: depth, maximumNodeCount: maximumNodeCount)
        let value = withUnsafeTemporaryAllocation(of: JSONNode.self, capacity: capacity) { nodes -> JSONValue? in
            // Unsafe: nodes behind a pointer. Safe: there's the room the indexer asks for, it writes as many as it says, and the reader is gone before them.
            let pointer = unsafe nodes.baseAddress.unsafelyUnwrapped
            guard let count = unsafe JSONIndexer.index(text, maximumDepth: depth, maximumNodeCount: maximumNodeCount, into: pointer) else { return nil }
            var reader = unsafe JSONNodeReader(text: text, isASCII: isASCII, nodes: pointer)
            guard count <= maximumValueCount || reader.valueCount(nodeCount: count) <= maximumValueCount else { return nil }
            return reader.value(at: 0)
        }
        guard let value else { return nil }
        self = value
    }

    /// Reads a value byte by byte (`JSONScalarReader`).
    init(scanning text: RawSpan, maximumDepth: Int, maximumValueCount: Int, invalidText: InvalidText) throws(BytesError) {
        var reader = JSONScalarReader(text: text, maximumValueCount: maximumValueCount, invalidText: invalidText)
        self = try reader.value(depth: maximumDepth)
        reader.skipBlanks()
        guard reader.offset == text.byteCount else { throw .trailingData }
    }
}
