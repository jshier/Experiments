public import Bytes

/// Reads JSON where it is: finds a text's values, and makes only the ones that are asked for.
///
/// ```swift
/// var reader = JSONReader()
/// let post = try reader.read(text)
/// if let likes = post["likes"]?.integer { … }
/// ```
///
/// The whole text is checked first (RFC 8259's grammar, and UTF-8), at 2 GB/s and more, so nothing that's read from it later can turn out to be wrong. What's kept is 8 bytes for
/// each value and name; numbers are converted and escapes replaced when they're asked for.
///
/// The memory is the reader's, and used again for the next text: a reader for many small ones allocates once. So a text's ``JSONView`` ends where the next one is read.
@safe public struct JSONReader: ~Copyable {
    /// The most arrays and objects inside each other that ``maximumDepth`` may be.
    public static var greatestDepth: Int { JSONIndexer.maximumDepth }

    /// How many arrays and objects may be inside each other.
    public let maximumDepth: Int

    private var nodes: UnsafeMutablePointer<JSONNode>?
    private var capacity = 0

    /// Creates a reader, which allocates when it's used.
    ///
    /// - Precondition: `maximumDepth` is 0 through ``greatestDepth``.
    public init(maximumDepth: Int = 128) {
        precondition((0...Self.greatestDepth).contains(maximumDepth), "A depth that JSONReader can't check")
        self.maximumDepth = maximumDepth
        unsafe nodes = nil
    }

    deinit {
        // Unsafe: frees memory behind a pointer. Safe: nothing else has it, and no view outlives the reader.
        if let nodes = unsafe nodes { unsafe JSONNodeNotes.deallocate(nodes) }
    }

    /// Checks a text and finds its values.
    ///
    /// - Returns: The value that the text is.
    /// - Throws: ``Bytes/BytesError/insufficientData`` if the text ends early, ``Bytes/BytesError/invalidValue`` for what isn't JSON, or isn't UTF-8,
    ///   ``Bytes/BytesError/limitExceeded`` past ``maximumDepth`` and for texts of 2 GiB and more, and ``Bytes/BytesError/trailingData`` for bytes after the value.
    @_lifetime(&self, copy text)
    public mutating func read(_ text: RawSpan) throws(BytesError) -> JSONView {
        guard text.byteCount <= JSONIndexer.maximumByteCount else { throw .limitExceeded }
        let nodes = unsafe room(for: JSONIndexer.capacity(forByteCount: text.byteCount, maximumDepth: maximumDepth))
        // Unsafe, here: nodes behind a pointer. Safe: there's the room the indexer asks for, and the memory stays while the view does, which this reader's next use ends.
        if JSONPasses.isFaster(for: text) {
            // Its characters are checked from the first one on that isn't ASCII.
            var asciiEnd = 0
            if unsafe JSONPasses.index(text, maximumDepth: maximumDepth, maximumNodeCount: .max, into: nodes, asciiEnd: &asciiEnd) != nil,
               asciiEnd == text.byteCount || UTF8Span(validating: text.extracting(asciiEnd...)) != nil {
                return unsafe JSONView(text: text, isASCII: asciiEnd == text.byteCount, nodes: nodes, index: 0)
            }
        } else if let characters = UTF8Span(validating: text) {
            if unsafe JSONIndexer.indexShort(text, maximumDepth: maximumDepth, maximumNodeCount: .max, into: nodes) != nil {
                return unsafe JSONView(text: text, isASCII: characters.isKnownASCII, nodes: nodes, index: 0)
            }
        }
        // What's wrong with it, if it isn't a number, a string, or a word by itself.
        unsafe try nodes.initialize(to: JSONNode(scalar: text, maximumDepth: maximumDepth))
        return unsafe JSONView(text: text, isASCII: false, nodes: nodes, index: 0)
    }

    /// Frees the memory; the next text allocates it again.
    public mutating func releaseMemory() {
        // Unsafe: as in `deinit`; no view is left, since this changes the reader.
        if let nodes = unsafe nodes { unsafe JSONNodeNotes.deallocate(nodes) }
        unsafe nodes = nil
        capacity = 0
    }

    private mutating func room(for count: Int) -> UnsafeMutablePointer<JSONNode> {
        if let nodes = unsafe nodes, capacity >= count {
            // Unsafe: as in `deinit`; what was noted is about the last text.
            unsafe JSONNodeNotes.forget(nodes)
            return unsafe nodes
        }
        releaseMemory()
        let nodes = unsafe JSONNodeNotes.allocate(capacity: count)
        unsafe self.nodes = nodes
        capacity = count
        return unsafe nodes
    }

    /// Checks that a text is JSON, and UTF-8, and keeps nothing: at 2.5 GB/s and more.
    ///
    /// - Throws: As ``read(_:)``, but texts may have any size and depth.
    public static func validate(_ text: RawSpan, maximumDepth: Int = 128) throws(BytesError) {
        if maximumDepth > 0, UTF8Span(validating: text) != nil, JSONIndexer.isValid(text, maximumDepth: min(maximumDepth, JSONIndexer.maximumDepth)) { return }
        try JSONValue.check(text, maximumDepth: maximumDepth)
    }
}

extension JSONNode {
    /// The node of a text that's a number, a string, or a word; throws what's wrong if it isn't JSON.
    init(scalar text: RawSpan, maximumDepth: Int) throws(BytesError) {
        try JSONValue.check(text, maximumDepth: maximumDepth)
        // (It's JSON, and so it isn't empty.)
        var first = 0, end = text.byteCount
        while text.byte(at: first).isBlank { first &+= 1 }
        while text.byte(at: end &- 1).isBlank { end &-= 1 }
        self.init(start: UInt32(first), end: UInt32(end))
        guard text.byte(at: first) == UInt8(ascii: "\"") else { return }
        self.end = UInt32(end &- 1) | (text.extracting(first..<end).containsByte(where: { $0.matching(UInt8(ascii: "\\")) }) ? Self.hasEscapes : 0)
    }
}
