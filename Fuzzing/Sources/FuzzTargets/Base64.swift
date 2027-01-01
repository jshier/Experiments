import Bytes
import BytesBase64
import BytesTestSupport
import FuzzCore

/// Base64: text in lines decodes to what it does without its whitespace, and fails where that does; what's decoded is encoded as the same text, and bytes come back from theirs.
enum Base64Targets {
    static let targets: [FuzzTarget] = [target()]

    private static func target() -> FuzzTarget {
        var target = FuzzTarget("base64", seeds: seeds) { _ in body }
        target.maximumInputByteCount = 4 << 10
        target.dictionary = ["\r\n", "\n", " ", "\t", "=", "==", "+", "/", "-", "_", "QUJD", "QQ==", "QUI="].map { Array($0.utf8) }
        return target
    }

    @Sendable private static func seeds() -> [[UInt8]] {
        [1, 47, 57, 200, 700, 1500].flatMap { count in
            let text = Array(Base64.encodedString(SampleBytes.random(count, seed: UInt64(count)).span.bytes).utf8)
            return [60, 64, 76, 77].map { length in Array(stride(from: 0, to: text.count, by: length).map { text[$0..<min($0 + length, text.count)] }.joined(separator: "\r\n".utf8)) } + [text]
        }
    }

    private static func result(_ body: () throws(LocatedBytesError) -> [UInt8]) -> Result<[UInt8], LocatedBytesError> {
        do throws(LocatedBytesError) { return try .success(body()) } catch { return .failure(error) }
    }

    @Sendable private static func body(_ text: RawSpan) -> FuzzOutcome {
        var characters: [UInt8] = [], places: [Int] = []
        for offset in 0..<text.byteCount {
            let byte = text.byte(at: offset)
            if byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 { continue }
            characters.append(byte)
            places.append(offset)
        }
        places.append(text.byteCount)
        for alphabet in [Base64.Alphabet.standard, .urlSafe] {
            for padding in [true, false] {
                let lines = result { () throws(LocatedBytesError) in try Base64.decodedBytes(ignoringWhitespaceIn: text, alphabet: alphabet, padding: padding) }
                let whole = result { () throws(LocatedBytesError) in try Base64.decodedBytes(characters.span.bytes, alphabet: alphabet, padding: padding) }
                switch (lines, whole) {
                case let (.success(a), .success(b)):
                    if a != b { return .wrong("lines decode to other bytes") }
                    if Array(Base64.encodedString(a.span.bytes, alphabet: alphabet, padding: padding).utf8) != characters { return .wrong("what's decoded is encoded as another text") }
                case let (.failure(a), .failure(b)):
                    // (In lines, a bad character in an earlier buffer is found before the text turns out too short.)
                    if a.error == .invalidValue, b.error == .insufficientData { continue }
                    if a.error != b.error || a.byteOffset != places[b.byteOffset] { return .wrong("\(a) in lines, \(b) without them") }
                default: return .wrong("only one of both decodes")
                }
                // The input as bytes.
                let encoded = Base64.encodedString(text, alphabet: alphabet, padding: padding)
                guard let again = try? Base64.decodedBytes(encoded, alphabet: alphabet, padding: padding), again.count == text.byteCount, (0..<again.count).allSatisfy({ again[$0] == text.byte(at: $0) }) else {
                    return .wrong("bytes don't come back from their text")
                }
            }
        }
        return .fine(outputByteCount: text.byteCount)
    }
}
