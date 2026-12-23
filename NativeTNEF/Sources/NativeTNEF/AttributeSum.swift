import Bytes

/// An attribute's checksum: the sum of its data's bytes, modulo 65,536 (Bytes' `byteSum`, UDOT).
struct AttributeSum: RunningChecksum {
    typealias Value = UInt16

    static var initialValue: UInt16 { 0 }
    private(set) var value: UInt16

    init(continuing value: UInt16) {
        self.value = value
    }

    mutating func update(_ bytes: RawSpan) {
        value = Self.checksum(bytes, continuing: value)
    }

    static func checksum(_ bytes: RawSpan, continuing value: UInt16) -> UInt16 {
        value &+ UInt16(truncatingIfNeeded: bytes.byteSum())
    }
}
