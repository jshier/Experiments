internal import Bytes

/// For `BytesJSONAsync`: an array's text in chunks that are looked at apart from each other.
///
/// Whether a chunk starts in a string, and how deep, only the ones before it tell. So each is counted for both cases, and when all are, one after the other says which it was. Then a chunk's first
/// comma between two of the array's elements is a place to read from. Nothing depends on these places being right: each part has to end exactly where the next begins, so that all of them together
/// have been read as one text would be.
public enum _JSONParts {
    /// What a chunk changes for those after it.
    @frozen public struct Summary: Sendable {
        /// Whether a string that's open before it isn't after it, and the other way round.
        public var flipsString: Bool
        /// How much deeper it's after the chunk if it starts outside of a string, or in one.
        public var depthOutside: Int, depthInside: Int
        public var isASCII: Bool

        public init(flipsString: Bool = false, depthOutside: Int = 0, depthInside: Int = 0, isASCII: Bool = true) {
            self.flipsString = flipsString
            self.depthOutside = depthOutside
            self.depthInside = depthInside
            self.isASCII = isASCII
        }
    }

    /// Looks at a chunk; `nil` if it isn't UTF-8.
    public static func summary(of text: RawSpan, in range: Range<Int>) -> Summary? {
        // A character belongs to the chunk it starts in.
        let start = characterStart(in: text, from: range.lowerBound), end = characterStart(in: text, from: range.upperBound)
        guard let characters = UTF8Span(validating: text.extracting(start..<max(start, end))) else { return nil }
        var summary = Summary(isASCII: characters.isKnownASCII), scan = ElementScan(offset: range.lowerBound, depth: 0, isInString: false, isEscaped: isEscaped(range.lowerBound, in: text))
        let chunk = text.extracting(..<range.upperBound)
        while scan.offset < range.upperBound {
            let marks = scan.marks(in: chunk)
            summary.depthOutside &+= (marks.openings & ~marks.strings).nonzeroBitCount &- (marks.closings & ~marks.strings).nonzeroBitCount
            summary.depthInside &+= (marks.openings & marks.strings).nonzeroBitCount &- (marks.closings & marks.strings).nonzeroBitCount
        }
        summary.flipsString = scan.isInString != 0
        return summary
    }

    /// The first comma of a chunk that's between two of the array's own elements.
    ///
    /// - Parameter depth: How deep the chunk starts: 1 between the elements.
    public static func firstComma(in text: RawSpan, _ range: Range<Int>, isInString: Bool, depth: Int) -> Int? {
        guard depth > 0 else { return nil }
        var scan = ElementScan(offset: range.lowerBound, depth: depth &- 1, isInString: isInString, isEscaped: isEscaped(range.lowerBound, in: text))
        guard let place = scan.end(in: text.extracting(..<range.upperBound)), text.byte(at: place) == UInt8(ascii: ",") else { return nil }
        return place
    }

    /// Reads the elements between two places: `start` is the array's bracket or a comma, and `end` a comma, or `nil` for all up to the array's end, which has to be the text's.
    ///
    /// - Returns: Whether they were there, and nothing else.
    /// - Precondition: Unsafe: the text is UTF-8.
    @unsafe @export(implementation) @inline(never)
    public static func read<Element: JSONReadable>(_ text: RawSpan, after start: Int, to end: Int?, isASCII: Bool, maximumDepth: Int, into elements: inout _JSONStack<Element>) -> Bool {
        var state = JSONScanner.State()
        // Unsafe: a pointer to a local. Safe: the scanner is gone before it.
        return withUnsafeMutablePointer(to: &state) { state in
            // (In the array already.)
            guard maximumDepth > 0, start >= 0, var scanner = unsafe JSONScanner(readingUTF8: text, isASCII: isASCII, depth: min(maximumDepth, 1000) &- 1, state: state),
                  start < scanner.byteCount &- 1 else { return false }
            scanner.position = scanner.afterBlanks(start &+ 1)
            while true {
                guard let element = scanner.read(Element.self) else { return false }
                elements.push(element)
                // (`nextElement` goes past the comma, so where that is has to be known before.)
                if let end {
                    guard scanner.next != 0 else { return false }
                    scanner.position = scanner.afterBlanks(scanner.position)
                    if scanner.position >= end { return scanner.position == end }
                }
                guard scanner.nextElement() else { return end == nil && scanner.isAtEnd }
            }
        }
    }

    private static func characterStart(in text: RawSpan, from offset: Int) -> Int {
        var offset = offset
        while offset < text.byteCount, text.byte(at: offset) & 0xC0 == 0x80 { offset &+= 1 }
        return offset
    }

    /// Whether the byte at `offset` comes after an odd number of backslashes.
    private static func isEscaped(_ offset: Int, in text: RawSpan) -> Bool {
        var start = offset
        // (By words first: a string can be nothing but backslashes, and this is asked for every chunk.) Unsafe: a load of any type. Safe: every eight bytes are an integer, and the place is checked.
        while start >= 8, unsafe text.unsafeLoadUnaligned(fromByteOffset: start &- 8, as: UInt64.self) == 0x5C5C_5C5C_5C5C_5C5C { start &-= 8 }
        while start > 0, text.byte(at: start &- 1) == UInt8(ascii: "\\") { start &-= 1 }
        return (offset &- start) & 1 != 0
    }
}
