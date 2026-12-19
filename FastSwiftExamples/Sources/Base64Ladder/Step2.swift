struct InvalidBase64: Error {}

// Step 2, allocate once: the output's size is known from the input's (3 bytes per 4 characters, less the padding), so
// the array is allocated once at that size and filled in place through an `OutputSpan`. Padding is counted first,
// so the loop sees only data.
@inline(never)
public func decodeStep2(_ string: String) -> [UInt8]? {
    let count = string.utf8.count
    var padding = 0
    for byte in string.utf8.reversed().prefix(2) where byte == UInt8(ascii: "=") { padding += 1 }
    guard count % 4 == 0 else { return nil }
    let characterCount = count - padding
    return try? [UInt8](capacity: characterCount * 6 / 8) { (output: inout OutputSpan<UInt8>) throws(InvalidBase64) in
        var bits: UInt32 = 0
        var bitCount = 0
        for byte in string.utf8.prefix(characterCount) {
            let value = byteValues[Int(byte)]
            guard value != 0xFF else { throw InvalidBase64() }
            bits = bits << 6 | UInt32(value)
            bitCount += 6
            if bitCount >= 8 {
                bitCount -= 8
                output.append(UInt8(truncatingIfNeeded: bits >> UInt32(bitCount)))
            }
        }
        guard bits & ((1 << UInt32(bitCount)) - 1) == 0 else { throw InvalidBase64() }
    }
}
