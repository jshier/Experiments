import Bytes

/// A connection ID: 0 to 20 bytes (RFC 9000, 5.1).
package struct QUICConnectionID: Equatable, Sendable {
    package static var maximumByteCount: Int { 20 }

    private var storage = InlineArray<20, UInt8>(repeating: 0)
    package private(set) var count: Int

    package static var empty: Self { Self(RawSpan()) }

    /// - Precondition: At most 20 bytes.
    package init(_ bytes: RawSpan) {
        precondition(bytes.byteCount <= Self.maximumByteCount, "A connection ID is at most 20 bytes")
        count = bytes.byteCount
        var span = storage.mutableSpan
        span.copyBytes(from: bytes, toByteOffset: 0)
    }

    package init(random count: Int, using generator: inout some RandomNumberGenerator) {
        self.count = count
        for index in 0..<count {
            storage[index] = UInt8(truncatingIfNeeded: generator.next())
        }
    }

    package var bytes: RawSpan {
        @_lifetime(borrow self) get { storage.span.bytes.extracting(first: count) }
    }

    package static func ==(a: Self, b: Self) -> Bool { a.matches(b.bytes) }

    package func matches(_ other: RawSpan) -> Bool {
        guard other.byteCount == count else { return false }
        for index in 0..<count where storage[index] != other.byte(at: index) {
            return false
        }
        return true
    }
}
