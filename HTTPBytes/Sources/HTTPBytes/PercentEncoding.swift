import Bytes

// Encoding with a set of bytes to keep, and decoding, into arrays. (URLs' own forms are beside ``HTTPPercentEncoding``.)

public extension HTTPPercentEncoding {
    /// A set of bytes: those an encoder leaves as they are.
    struct ByteSet: Sendable, Hashable {
        /// A bit for each byte, 64 to a word.
        private var words: SIMD4<UInt64>

        private init(words: SIMD4<UInt64>) { self.words = words }

        /// The bytes of `characters` (ASCII).
        public init(_ characters: StaticString) {
            words = .zero
            let bytes = characters.bytes
            for offset in 0..<bytes.byteCount {
                insert(bytes.byte(at: offset))
            }
        }

        /// The bytes in `range`.
        public init(_ range: ClosedRange<UInt8>) {
            words = .zero
            for byte in range {
                insert(byte)
            }
        }

        private mutating func insert(_ byte: UInt8) { words[Int(byte &>> 6)] |= 1 &<< UInt64(byte & 63) }

        /// RFC 3986's unreserved characters: letters, digits, and `-._~`.
        public static let unreserved = Self(0x61...0x7A).union(Self(0x41...0x5A)).union(Self(0x30...0x39)).union(Self("-._~"))

        public func union(_ other: Self) -> Self { Self(words: words | other.words) }

        /// Every byte not in the set.
        public var inverted: Self { Self(words: ~words) }

        @inline(__always)
        public func contains(_ byte: UInt8) -> Bool { words[Int(byte &>> 6)] &>> UInt64(byte & 63) & 1 != 0 }
    }

    /// Appends `bytes` with each one not in `kept` as `%XX`, with capital digits (RFC 3986 §2.1). Runs of kept bytes are
    /// copied whole.
    ///
    /// - Parameters:
    ///   - spacesAsPlus: Whether a space becomes `+`, as in form data, whether or not it's in `kept`.
    static func append(_ bytes: RawSpan, keeping kept: ByteSet = .unreserved, spacesAsPlus: Bool = false, to output: inout [UInt8]) {
        let count = bytes.byteCount
        var encodedCount = count
        for offset in 0..<count {
            let byte = bytes.byte(at: offset)
            encodedCount &+= kept.contains(byte) || spacesAsPlus && byte == 0x20 ? 0 : 2
        }
        // Can't throw: exactly the room it needs.
        try! output.append(alignedByteCapacity: encodedCount) { writer throws(BytesError) in
            var position = 0
            while position < count {
                let start = position
                while position < count, case let byte = bytes.byte(at: position), kept.contains(byte), !(spacesAsPlus && byte == 0x20) {
                    position &+= 1
                }
                if position > start { try writer.write(bytes.extracting(start..<position)) }
                guard position < count else { break }
                let byte = bytes.byte(at: position)
                position &+= 1
                if spacesAsPlus, byte == 0x20 {
                    try writer.write(0x2B as UInt8)
                } else {
                    try writer.write(0x25 as UInt8)
                    try writer.write(byte, asciiHexDigits: 2, uppercase: true)
                }
            }
        }
    }

    /// `bytes` with each well-formed `%XX` decoded and any other `%` left as it is: ``decodeLeniently(_:to:)``, into an
    /// array.
    static func decodedLeniently(_ bytes: RawSpan) -> [UInt8] {
        // Can't throw: the text is never longer than what it decodes.
        try! [UInt8](alignedByteCapacity: bytes.byteCount) { writer throws(BytesError) in try decodeLeniently(bytes, to: &writer) }
    }

    /// Whether `%` and two hexadecimal digits are at `offset`.
    static func hasEscape(_ bytes: RawSpan, at offset: Int) -> Bool {
        offset < bytes.byteCount && bytes.byte(at: offset) == 0x25 && escapedByte(bytes, at: offset) != nil
    }
}
