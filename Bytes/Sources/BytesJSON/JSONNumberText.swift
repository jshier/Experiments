internal import Bytes

/// A number as it's written in JSON: for more digits than a `Double` has, or types of numbers that this module doesn't know.
public struct JSONNumberText: JSONReadable, JSONWritable, Hashable, Sendable {
    public let text: String

    /// - Returns: `nil` if the text isn't a number as JSON has them.
    public init?(_ text: String) {
        guard let number = try? JSONNumberText(json: text.utf8.span.bytes), number.text.utf8.count == text.utf8.count else { return nil }
        self.text = text
    }

    private init(checked text: String) { self.text = text }

    public static func read(from scanner: inout JSONScanner) -> JSONNumberText? {
        let start = scanner.position, number = scanner.readNumber()
        guard number.end >= 0 else { return nil }
        return JSONNumberText(checked: scanner.text.extracting(start..<number.end).string(isASCII: true))
    }

    public func write(to writer: inout JSONTextWriter) { writer.write(digits: text) }
}
