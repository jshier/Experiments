internal import Bytes

/// Reads JSON Lines (NDJSON) that are in memory whole: a value on each line. (``JSONStream`` reads them from pieces.)
///
/// ```swift
/// for post in try JSONLines.read(Post.self, from: bytes.span.bytes) { … }
/// ```
///
/// Blank lines are passed over, and the last one may end without a line feed. `BytesJSONAsync` has the same over several cores.
public enum JSONLines {
    /// Reads all lines.
    ///
    /// - Parameters:
    ///   - text: The lines.
    ///   - maximumDepth: How many arrays and objects may be inside each other in a line, at most 1000.
    /// - Throws: What's wrong with the first line that isn't right. Its path starts with how many values are before it, and its offset is the text's.
    @export(implementation)
    public static func read<Value: JSONReadable>(_: Value.Type = Value.self, from text: RawSpan, maximumDepth: Int = 128) throws(JSONReadingError) -> [Value] {
        var values: [Value] = []
        try forEach(Value.self, in: text, maximumDepth: maximumDepth) { values.append($0) }
        return values
    }

    /// Gives `body` the lines' values, one after the other, up to the first that isn't right.
    @export(implementation)
    public static func forEach<Value: JSONReadable>(_: Value.Type = Value.self, in text: RawSpan, maximumDepth: Int = 128, _ body: (consuming Value) -> Void) throws(JSONReadingError) {
        // (All of it at once: many lines are short. If it isn't UTF-8, each line is looked at, to find which.)
        let characters = _isUTF8(text), depth = max(0, min(maximumDepth, 1000))
        var start = 0, count = 0
        while start < text.byteCount {
            let end = _lineEnd(in: text, from: start)
            let line = text.extracting(start..<end)
            if let value = characters.isValid ? _read(Value.self, line, depth: depth, isASCII: characters.isASCII) : nil {
                body(value)
                count &+= 1
            } else if !_isBlank(line) {
                do throws(JSONReadingError) {
                    try body(Value(json: line, maximumDepth: maximumDepth))
                    count &+= 1
                } catch {
                    // (As a stream has it: a line that ends early is wrong, and only the last one may be cut short.)
                    throw _moved(JSONStream._inStream(error, isWhole: end < text.byteCount), by: start, after: count)
                }
            }
            start = end &+ 1
        }
    }

    // MARK: For the functions above, in other modules

    /// Reads a line that's an array or object, and nothing else but blanks; `nil` for what's wrong or a scalar.
    ///
    /// - Precondition: Unsafe if it weren't so: the line is UTF-8.
    @export(implementation) @inline(always)
    static func _read<Value: JSONReadable>(_: Value.Type, _ line: RawSpan, depth: Int, isASCII: Bool) -> Value? {
        var state = JSONScanner.State()
        // Unsafe: a pointer to a local. Safe: the scanner is gone before it.
        return withUnsafeMutablePointer(to: &state) { state in
            guard var scanner = unsafe JSONScanner(readingUTF8: line, isASCII: isASCII, depth: depth, state: state), let value = scanner.read(Value.self), scanner.isAtEnd else { return nil }
            return value
        }
    }

    @usableFromInline
    static func _isUTF8(_ text: RawSpan) -> (isValid: Bool, isASCII: Bool) {
        guard let characters = UTF8Span(validating: text) else { return (false, false) }
        return (true, characters.isKnownASCII)
    }

    /// The first line feed from `start` on, or the text's end.
    public static func _lineEnd(in text: RawSpan, from start: Int) -> Int { text.firstByteOffset(where: { $0.matching(UInt8(ascii: "\n")) }, from: start) ?? text.byteCount }

    @usableFromInline
    static func _isBlank(_ line: RawSpan) -> Bool {
        for index in 0..<line.byteCount where !line.byte(at: index).isJSONBlank { return false }
        return true
    }

    @usableFromInline
    static func _moved(_ error: JSONReadingError, by offset: Int, after count: Int) -> JSONReadingError {
        var error = error
        error.offset += offset
        error.path.insert(.index(count), at: 0)
        return error
    }
}

/// Any value, which is checked and not kept: for texts that only have to be right, or a member whose value doesn't matter.
@frozen public struct JSONChecked: JSONReadable, Sendable {
    @export(implementation) @inline(always)
    public init() {}

    @export(implementation) @inline(always)
    public static func read(from scanner: inout JSONScanner) -> JSONChecked? { scanner.skipValue() ? JSONChecked() : nil }
}
